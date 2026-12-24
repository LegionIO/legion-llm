# frozen_string_literal: true

require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/debug_formats'
require 'legion/llm/api/openai/reply'
require 'legion/llm/api/stream_assembler'
require 'legion/llm/inference/steps/human_turn'
require 'legion/llm/types'

module Legion
  module LLM
    module API
      module OpenAI
        module ChatCompletions
          extend Legion::Logging::Helper

          def self.registered(app)
            log.debug('[llm][api][openai][chat_completions] registering POST /v1/chat/completions + /api/llm/inference/v1/chat/completions')

            handler = build_handler

            app.post('/v1/chat/completions') { instance_exec(&handler) }
            app.post('/api/llm/inference/v1/chat/completions') { instance_exec(&handler) }

            log.debug('[llm][api][openai][chat_completions] routes registered')
          end

          def self.build_handler # rubocop:disable Metrics/AbcSize
            proc do
              require_llm!
              body = parse_request_body

              unless body[:messages].is_a?(Array) && !body[:messages].empty?
                halt 400, { 'Content-Type' => 'application/json' },
                     Legion::JSON.dump({ error: { message: 'messages is required and must be a non-empty array',
                                                  type: 'invalid_request_error', param: 'messages', code: nil } })
              end

              request_id = body[:request_id] || SecureRandom.uuid
              normalized = Legion::LLM::API::Translators::OpenAIRequest.normalize(body)
              model = normalized[:model] || Legion::Settings[:llm][:default_model] || 'default'
              streaming = normalized[:stream] == true
              include_reasoning = body[:include_reasoning] == true || body[:include_thinking] == true

              # ── Extended fields + pipeline request (parity with native) ─────────
              ext = Legion::LLM::API::OpenAI::ChatCompletions.extract_extended_fields(body, env)

              log.info('[llm][api][openai][chat_completions] action=accepted ' \
                       "request_id=#{request_id} model=#{model} stream=#{streaming} " \
                       "conversation_id=#{ext[:conversation_id] || 'none'} tier=#{ext[:tier] || 'auto'}")

              tool_declarations = Legion::LLM::API::OpenAI::ChatCompletions.build_openai_tool_classes(normalized[:tools])

              effective_caller = build_server_caller(
                source: 'openai_compat', path: request.path, env: env,
                caller_context: ext[:caller_context]
              )
              require_current_history!(conversation_id: ext[:conversation_id], requested_by: effective_caller[:requested_by], input: body[:messages])

              current = body[:messages].last unless Legion::LLM::API::DebugFormats.canonical_format?(env) || Legion::LLM::API::DebugFormats.echo_request?(env)
              origin = Legion::LLM::Inference::Steps::HumanTurn.origin(
                body: body, env: env, current: current, conversation: ext[:conversation_id],
                block_separator: Legion::LLM::API::Translators::OpenAIRequest::TEXT_BLOCK_SEPARATOR
              )
              reply = Legion::LLM::API::OpenAI::Reply.new(request_id: request_id, caller: effective_caller, origin: origin, client_id: body[:request_id])
              inference_request = Legion::LLM::API::OpenAI::ChatCompletions.build_inference_request(
                request_id: request_id, normalized: normalized, model: model,
                tool_declarations: tool_declarations, caller: effective_caller,
                streaming: streaming, ext: ext,
                origin: origin,
                controls: Legion::LLM::API::ClientTranslators::SharedExtractors.inference_controls(body: body, env: env, provider: ext[:provider], instance: ext[:instance]),
                history_mode: body.fetch(:history_mode, :replay)
              )

              executor = Legion::LLM::Inference::Executor.new(inference_request)
              executor.client_closed = env['puma.connection_closed?'] if env['puma.connection_closed?']

              if streaming
                preflight = executor.stream_preflight!
                content_type 'text/event-stream'
                headers 'Cache-Control'     => 'no-cache',
                        'Connection'        => 'keep-alive',
                        'X-Accel-Buffering' => 'no'

                rendered = stream do |out|
                  full_text = +''
                  evidence = Legion::LLM::API::StreamAssembler::DeliveryEvidence.new { executor.submitted_attempts if preflight }
                  text_delta_lines = [] # buffer until we know if tool calls exist

                  pipeline_response = executor.call_stream do |chunk|
                    active_model = preflight ? executor.submitted_model : model
                    Legion::LLM::API::OpenAI::ChatCompletions.emit_reasoning_delta(
                      out, chunk, active_model, reply.wire_id(executor: executor), include_reasoning
                    )
                    text = evidence.text_delta(chunk: chunk)
                    next if text.empty?

                    full_text << text
                    chunk_obj = Legion::LLM::API::Translators::OpenAIResponse.format_stream_chunk(
                      text, model: active_model, request_id: reply.wire_id(executor: executor)
                    )
                    text_delta_lines << "data: #{Legion::JSON.dump(chunk_obj)}\n\n"
                  end

                  # If tool calls are present and the text is just JSON arguments
                  # (e.g. vLLM/qwen with a forced tool choice), suppress the
                  # in-stream text deltas so the client only sees structured
                  # tool_calls — not raw JSON text deltas.
                  tool_calls = Legion::LLM::API::Translators::OpenAIResponse.build_tool_calls(pipeline_response)
                  if tool_calls.any? &&
                     Legion::LLM::API::Translators::AnthropicResponse.text_looks_like_tool_json?(full_text)
                    text_delta_lines.clear
                  end

                  transcript = Legion::LLM::API::OpenAI::ChatCompletions.emit_server_transcript(
                    out: out, tools: pipeline_response.tools, model: model, executor: preflight ? executor : nil,
                    request_id: reply.wire_id(executor: executor)
                  )
                  text_delta_lines.each { |line| out << line }

                  routing = pipeline_response.routing || {}
                  final_model = (routing[:model] || routing['model'] || model).to_s
                  tool_calls.each_with_index do |tool_call, index|
                    tc_chunk = Legion::LLM::API::Translators::OpenAIResponse.format_stream_tool_call_chunk(
                      tool_call, model: final_model, request_id: reply.wire_id(executor: executor), index: index
                    )
                    out << "data: #{Legion::JSON.dump(tc_chunk)}\n\n"
                  end
                  done_chunk = Legion::LLM::API::Translators::OpenAIResponse.format_stream_chunk(
                    nil,
                    model:         final_model,
                    request_id:    reply.wire_id(executor: executor),
                    finish_reason: tool_calls.empty? ? Legion::LLM::API::Translators::OpenAIResponse.map_finish_reason(pipeline_response.stop&.dig(:reason)) : 'tool_calls',
                    usage:         {
                      prompt_tokens:     Legion::LLM::API::Translators::OpenAIResponse.extract_token_count(pipeline_response.tokens, :input),
                      completion_tokens: Legion::LLM::API::Translators::OpenAIResponse.extract_token_count(pipeline_response.tokens, :output),
                      total_tokens:      Legion::LLM::API::Translators::OpenAIResponse.extract_token_count(pipeline_response.tokens, :input).to_i +
                                         Legion::LLM::API::Translators::OpenAIResponse.extract_token_count(pipeline_response.tokens, :output).to_i
                    }
                  )
                  Legion::LLM::API::OpenAI::ChatCompletions.append_usage_stats(
                    done_chunk, pipeline_response, include_reasoning
                  )
                  out << "data: #{Legion::JSON.dump(done_chunk)}\n\n"
                  out << "data: [DONE]\n\n"
                  log.info('[llm][api][openai][chat_completions] action=stream_complete ' \
                           "request_id=#{request_id} model=#{final_model}")
                  if tool_calls.empty?
                    reply.legacy_stream_finished!(evidence: evidence, response: pipeline_response, executor: executor,
                                                  response_id: done_chunk[:id], env: env, transcript: transcript) { full_text }
                  end
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false,
                                   operation: 'llm.api.openai.chat_completions.stream',
                                   request_id: request_id)
                  out << "data: #{Legion::JSON.dump({ error: { message: e.message, type: 'server_error' } })}\n\n"
                  out << "data: [DONE]\n\n"
                end
                Legion::LLM::API::ResponseDelivery.wrap(env: env, body: rendered)
              else
                pipeline_response = executor.call
                response_body = Legion::LLM::API::Translators::OpenAIResponse.format_chat_completion(
                  pipeline_response, model: model, request_id: reply.wire_id(executor: executor),
                  include_reasoning: include_reasoning
                )

                log.info("[llm][api][openai][chat_completions] action=complete request_id=#{request_id} model=#{response_body[:model]}")
                content_type :json
                status 200
                reply.serialize(body: response_body, response: pipeline_response, executor: executor, env: env)
              end
            rescue Legion::LLM::Errors::InvalidRequest => e
              translate_invalid_request(e, dialect: :openai, operation: 'llm.api.openai.chat_completions.invalid_request')
            rescue Legion::LLM::Errors::InvalidHeader => e
              translate_invalid_header(e, operation: 'llm.api.openai.chat_completions.invalid_header')
            rescue Legion::LLM::Errors::NoLaneAvailable => e
              translate_no_lane_available(e, operation: 'llm.api.openai.chat_completions.no_lane_available')
            rescue Legion::LLM::Errors::EscalationExhausted => e
              translate_escalation_exhausted(e, operation: 'llm.api.openai.chat_completions.escalation_exhausted')
            rescue Legion::LLM::Errors::RoutingRejected => e
              translate_routing_rejected(e, dialect: :openai, operation: 'llm.api.openai.chat_completions.routing_rejected')
            rescue Legion::LLM::AuthError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.openai.chat_completions.auth')
              halt 401, { 'Content-Type' => 'application/json' },
                   Legion::JSON.dump({ error: { message: e.message, type: 'authentication_error' } })
            rescue Legion::LLM::RateLimitError => e
              handle_exception(e, level: :warn, handled: true, operation: 'llm.api.openai.chat_completions.rate_limit')
              halt 429, { 'Content-Type' => 'application/json' },
                   Legion::JSON.dump({ error: { message: e.message, type: 'requests', code: 'rate_limit_exceeded' } })
            rescue Legion::LLM::ProviderDown, Legion::LLM::ProviderError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.openai.chat_completions.provider')
              halt 502, { 'Content-Type' => 'application/json' },
                   Legion::JSON.dump({ error: { message: e.message, type: 'server_error' } })
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.chat_completions')
              halt 500, { 'Content-Type' => 'application/json' },
                   Legion::JSON.dump({ error: { message: e.message, type: 'server_error' } })
            end
          end

          # Completed calls can belong to different provider submissions.
          # Return the transcript in wire order for exact replay matching.
          def self.emit_server_transcript(out:, tools:, model:, executor:, request_id:, **)
            transcript = +''
            groups = Array(tools).chunk { |receipt| executor ? executor.submitted_model(tool_call: receipt) : model }
            groups.each do |source_model, receipts|
              section = Legion::LLM::API::Translators::OpenAIResponse.completed_server_transcript(tools: receipts)
              next if section.empty?

              transcript << section
              exchange = Legion::LLM::API::Translators::OpenAIResponse.format_stream_chunk(section, model: source_model, request_id: request_id)
              out << "data: #{Legion::JSON.dump(exchange)}\n\n"
            end
            transcript
          end

          # Extract extended pipeline fields from body + X-Legion-* headers.
          # Headers take precedence for scalar values; body for complex objects.
          def self.extract_extended_fields(body, env)
            ctp = if env.key?('HTTP_X_LEGION_CLIENT_TOOL_PASSTHROUGH')
                    env['HTTP_X_LEGION_CLIENT_TOOL_PASSTHROUGH'] == 'true'
                  elsif [true, false].include?(body[:client_tool_passthrough])
                    body[:client_tool_passthrough]
                  end

            {
              conversation_id:         env['HTTP_X_LEGION_CONVERSATION_ID'] || body[:conversation_id],
              provider:                env['HTTP_X_LEGION_PROVIDER'] || body[:provider],
              tier:                    env['HTTP_X_LEGION_TIER'] || body[:tier],
              instance:                env['HTTP_X_LEGION_INSTANCE'] || body[:instance],
              cwd:                     env['HTTP_X_LEGION_CWD'] || body[:cwd],
              requested_tools:         body[:requested_tools] || [],
              client_tool_passthrough: ctp,
              caller_context:          body[:caller]
            }
          end

          # Build the Inference::Request with full pipeline field set.
          def self.build_inference_request(request_id:, normalized:, model:, tool_declarations:, caller:, streaming:, ext:,
                                           history_mode: :replay, origin: {}, controls: {}, **)
            extra = {}
            extra[:tier] = Legion::LLM::API::ClientTranslators::SharedExtractors.tier_hint(value: ext[:tier]) unless ext[:tier].nil?
            extra[:cwd] = ext[:cwd] if ext[:cwd]

            metadata = origin.merge(requested_tools: ext[:requested_tools])
            metadata[:client_tool_passthrough] = ext[:client_tool_passthrough] unless ext[:client_tool_passthrough].nil?
            metadata[:client_tool_request_count] = normalized[:tools]&.size if normalized[:tools]&.any?

            Legion::LLM::Inference::Request.build(
              history_mode:    history_mode,
              id:              request_id,
              messages:        normalized[:messages],
              system:          normalized[:system],
              routing:         { provider: ext[:provider], model: model, instance: ext[:instance] }.compact,
              tools:           tool_declarations,
              caller:          caller,
              conversation_id: ext[:conversation_id],
              metadata:        metadata.compact,
              stream:          streaming,
              cache:           { strategy: :default, cacheable: true },
              extra:           extra.empty? ? {} : extra,
              **controls
            )
          end

          def self.build_openai_tool_classes(tools)
            return [] if tools.nil? || !tools.is_a?(Array) || tools.empty?

            tools.filter_map do |tool|
              t = nil
              t = tool.respond_to?(:transform_keys) ? tool.transform_keys(&:to_sym) : tool
              next unless t[:name].to_s.length.positive?

              Legion::LLM::Types::ToolDefinition.build(
                name:        t[:name].to_s,
                description: t[:description].to_s,
                parameters:  t[:parameters] || {},
                source:      { type: :client, executable: true }
              )
            rescue StandardError => e
              tool_name = t.is_a?(Hash) ? t[:name] : nil
              handle_exception(e, level: :warn, handled: true, operation: "llm.api.openai.build_tool.#{tool_name || 'unknown'}")
              nil
            end
          end

          # Extract text content from a thinking chunk value.
          # Handles the various shapes the chunk.thinking field can take:
          #   - Hash with :content or :text key
          #   - Object with .content or .text method
          #   - Raw string
          def self.extract_chunk_text(value)
            return '' if value.nil?
            return value.to_s if value.is_a?(String)

            if value.is_a?(Hash)
              text = value[:content] || value['content'] || value[:text] || value['text']
              return text.to_s if text
            end

            return value.content.to_s if value.respond_to?(:content) && value.content
            return value.text.to_s if value.respond_to?(:text) && value.text

            value.to_s
          end

          # Emit a reasoning_content delta chunk if the streaming chunk contains thinking.
          def self.emit_reasoning_delta(out, chunk, model, request_id, include_reasoning)
            return unless include_reasoning

            thinking_text = if chunk.is_a?(Legion::Extensions::Llm::Canonical::Chunk)
                              return unless chunk.thinking_delta?

                              Legion::LLM::API::StreamAssembler::ChunkAdapter.delta_text(chunk.delta)
                            elsif chunk.respond_to?(:thinking)
                              extract_chunk_text(chunk.thinking)
                            else
                              return
                            end
            return if thinking_text.empty?

            reasoning_chunk = Legion::LLM::API::Translators::OpenAIResponse.format_stream_delta_chunk(
              { reasoning_content: thinking_text },
              model: model, request_id: request_id
            )
            out << "data: #{Legion::JSON.dump(reasoning_chunk)}\n\n"
          end

          # Append usage stats to the done chunk when reasoning is enabled.
          def self.append_usage_stats(done_chunk, pipeline_response, include_reasoning)
            return unless include_reasoning

            tokens = pipeline_response.tokens || {}
            oai = Legion::LLM::API::Translators::OpenAIResponse
            input_count = oai.extract_token_count(tokens, :input).to_i
            output_count = oai.extract_token_count(tokens, :output).to_i
            done_chunk[:usage] = {
              prompt_tokens:     input_count,
              completion_tokens: output_count,
              total_tokens:      input_count + output_count
            }
          end
        end
      end
    end
  end
end
