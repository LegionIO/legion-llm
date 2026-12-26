# frozen_string_literal: true

require 'digest/sha2'
require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/native/tool_handoff'
require 'legion/llm/api/response_delivery'
require 'legion/llm/api/stream_assembler'
require 'legion/llm/inference/steps/human_turn'
require 'legion/llm/inference/request'
require 'legion/llm/inference/executor'

module Legion
  module LLM
    module API
      module Native
        module Inference
          extend Legion::Logging::Helper

          def self.registered(app) # rubocop:disable Metrics/MethodLength,Metrics/AbcSize,Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
            log.debug('[llm][api][inference] registering POST /api/llm/inference')
            app.helpers Legion::LLM::API::Native::ToolHandoff

            app.post '/api/llm/inference' do # rubocop:disable Metrics/BlockLength
              require_llm!
              body = parse_request_body
              validate_required!(body, :messages)

              messages        = body[:messages]
              raw_tools       = body[:tools]
              requested_tools = body[:requested_tools] || []
              model           = body[:model]
              provider        = body[:provider]
              tier            = body[:tier]
              caller_context  = body[:caller]
              conversation_id = body[:conversation_id]
              request_id      = body[:request_id] || SecureRandom.uuid
              include_thinking = body[:include_thinking] == true
              client_tool_passthrough = body[:client_tool_passthrough] if [true, false].include?(body[:client_tool_passthrough])

              unless messages.is_a?(Array)
                halt 400, { 'Content-Type' => 'application/json' },
                     Legion::JSON.dump({ error: { code: 'invalid_messages', message: 'messages must be an array' } })
              end

              messages = native_history(messages: messages)
              validate_messages!(messages.reject do |message|
                message.is_a?(Hash) && message[:role].to_s == 'assistant' && message[:tool_calls].is_a?(Array) && message[:tool_calls].any?
              end)

              unless raw_tools.nil? || raw_tools.is_a?(Array)
                halt 400, { 'Content-Type' => 'application/json' },
                     Legion::JSON.dump({ error: { code: 'invalid_tools', message: 'tools must be an array' } })
              end

              tools = raw_tools || []
              validate_tools!(tools) unless tools.empty?
              raw_tool_count = raw_tools.is_a?(Array) ? raw_tools.size : 0
              log.debug(
                "[llm][api][tools] action=request_tools_received request_id=#{request_id} " \
                "has_tools=#{body.key?(:tools)} raw_tools_class=#{raw_tools&.class} raw_tools_count=#{raw_tool_count}"
              )

              effective_caller = build_server_caller(source: 'api', path: request.path, env: env,
                                                     caller_context: caller_context)
              require_current_history!(conversation_id: conversation_id, requested_by: effective_caller[:requested_by], input: body[:messages], dialect: :native)
              route_t0 = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              tool_declarations = tools.filter_map do |tool|
                ts = tool.respond_to?(:transform_keys) ? tool.transform_keys(&:to_sym) : tool
                build_client_tool_class(ts[:name].to_s, ts[:description].to_s, ts[:parameters] || ts[:input_schema])
              end

              client_tool_names = tool_declarations.map(&:name)
              name_limit = Legion::Settings[:llm][:tools][:name_log_limit]
              client_tool_summary = client_tool_names.empty? ? 'none' : client_tool_names.first(name_limit).join(',')
              client_tool_summary = "#{client_tool_summary},+#{client_tool_names.size - name_limit}more" if client_tool_names.size > name_limit
              log.info(
                "[llm][api][tools] action=client_tools_built request_id=#{request_id} " \
                "conversation_id=#{conversation_id || 'none'} count=#{tool_declarations.size} names=#{client_tool_summary}"
              )

              streaming = body[:stream] == true && request.preferred_type.to_s.include?('text/event-stream')
              caller_summary = [effective_caller[:source], effective_caller[:path]].compact.join(':')
              log.info(
                "[llm][api][inference] action=accepted request_id=#{request_id} " \
                "conversation_id=#{conversation_id || 'none'} caller=#{caller_summary} " \
                "messages=#{messages.size} client_tools=#{tools.size} requested_tools=#{Array(requested_tools).size} " \
                "requested_tier=#{tier || 'auto'} requested_provider=#{provider || 'auto'} " \
                "requested_model=#{model || 'auto'} stream=#{streaming}"
              )

              extra = {}
              extra[:tier] = Legion::LLM::API::ClientTranslators::SharedExtractors.tier_hint(value: tier) unless tier.nil?
              metadata = { requested_tools: requested_tools }
              metadata.merge!(Legion::LLM::Inference::Steps::HumanTurn.native_origin(body: body, env: env))
              metadata[:client_tool_passthrough] = client_tool_passthrough unless client_tool_passthrough.nil?
              metadata[:client_tool_request_count] = tools.size if tools.any?

              pipeline_request = Legion::LLM::Inference::Request.build(
                id:              request_id,
                messages:        messages,
                system:          body[:system],
                routing:         { provider: provider, model: model, instance: body[:instance] }.compact,
                tools:           tool_declarations,
                thinking:        Legion::LLM::API::ClientTranslators::SharedExtractors.native_thinking(body: body),
                caller:          effective_caller,
                conversation_id: conversation_id,
                history_mode:    body.fetch(:history_mode, :delta),
                metadata:        metadata,
                stream:          streaming,
                cache:           { strategy: :default, cacheable: true },
                extra:           extra,
                **Legion::LLM::API::ClientTranslators::SharedExtractors.inference_controls(body: body, env: env, provider: provider, instance: body[:instance], model: model)
              )

              setup_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - route_t0) * 1000).round
              log.debug("[llm][api][inference] action=pipeline_setup duration_ms=#{setup_ms} request_id=#{request_id}")

              executor = Legion::LLM::Inference::Executor.new(pipeline_request)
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
                  terminal = nil
                  stream_failed = false

                  executor.tool_event_handler = lambda { |event|
                    log.info("[llm][api][inference] action=tool_event type=#{event[:type]} tool=#{event[:tool_name]} id=#{event[:tool_call_id]}")
                    case event[:type]
                    when :tool_call
                      emit_sse_event(out, 'tool-call', {
                                       toolCallId: event[:tool_call_id],
                                       toolName:   event[:tool_name],
                                       args:       event[:arguments],
                                       timestamp:  Time.now.utc.iso8601
                                     })
                    when :tool_result
                      event_name = event[:status].to_s == 'error' ? 'tool-error' : 'tool-result'
                      emit_sse_event(out, event_name, {
                                       toolCallId: event[:tool_call_id],
                                       toolName:   event[:tool_name],
                                       result:     event[:result],
                                       status:     event[:status],
                                       timestamp:  Time.now.utc.iso8601
                                     })
                    when :tool_error
                      emit_sse_event(out, 'tool-error', {
                                       toolCallId: event[:tool_call_id],
                                       toolName:   event[:tool_name],
                                       result:     event[:error],
                                       status:     'error',
                                       timestamp:  Time.now.utc.iso8601
                                     })
                    end
                  }

                  pipeline_response = executor.call_stream do |chunk|
                    if chunk.is_a?(Legion::Extensions::Llm::Canonical::Chunk)
                      text = chunk.text_delta? ? extract_text_content(chunk.delta) : ''
                      case chunk.type
                      when :done
                        terminal = chunk.stop_reason.to_s
                      when :error
                        stream_failed = true
                      when :thinking_delta
                        thinking = extract_text_content(chunk.delta)
                        emit_sse_event(out, 'thinking-delta', { delta: thinking }) if include_thinking && !thinking.empty?
                      end
                    else
                      thinking = chunk.respond_to?(:thinking) ? extract_text_content(chunk.thinking) : nil
                      emit_sse_event(out, 'thinking-delta', { delta: thinking }) if include_thinking && !thinking.to_s.empty?

                      text = extract_text_content(chunk.respond_to?(:content) ? chunk.content : chunk)
                    end
                    evidence.record!(chunk: chunk, text: text)
                    next if text.empty?

                    full_text << text
                    emit_sse_event(out, 'text-delta', { delta: text })
                  end

                  emit_response_tool_call_events(out, pipeline_response)
                  emit_timeline_tool_events(out, pipeline_response, skip_tool_results: !executor.tool_event_handler.nil?)

                  enrichments = pipeline_response.enrichments
                  emit_sse_event(out, 'enrichment', enrichments) if enrichments.is_a?(Hash) && !enrichments.empty?

                  routing = pipeline_response.routing || {}
                  tokens = pipeline_response.tokens || {}
                  tool_calls = Legion::LLM::API::Translators::OpenAIResponse.build_tool_calls(pipeline_response, native: true)
                  stop_reason = Legion::LLM::API::Translators::OpenAIResponse.native_stop_reason(response: pipeline_response, tool_calls: tool_calls)
                  done_payload = {
                    request_id:           request_id,
                    response_id:          pipeline_response.id,
                    content:              full_text,
                    model:                (routing[:model] || routing['model']).to_s,
                    provider:             (routing[:provider] || routing['provider'])&.to_s,
                    instance:             (routing[:instance] || routing['instance'])&.to_s,
                    tier:                 (routing[:tier] || routing['tier'])&.to_s,
                    input_tokens:         token_value(tokens, :input),
                    output_tokens:        token_value(tokens, :output),
                    tool_calls:           tool_calls,
                    stop_reason:          stop_reason,
                    requires_tool_result: stop_reason == 'tool_use' && tool_calls.any?,
                    conversation_id:      pipeline_response.conversation_id,
                    metrics:              build_response_metrics(pipeline_response)
                  }.compact
                  done_payload[:thinking] = pipeline_response.thinking if include_thinking && pipeline_response.thinking
                  log_native_inference_response(
                    request_id:      request_id,
                    conversation_id: pipeline_response.conversation_id || conversation_id,
                    stream:          true,
                    kind:            'sse_done',
                    payload:         done_payload
                  )
                  emit_sse_event(out, 'done', {
                                   **done_payload
                                 })

                  log.info(
                    "[llm][api][inference] action=completed request_id=#{request_id} " \
                    "conversation_id=#{pipeline_response.conversation_id || conversation_id || 'none'} " \
                    "provider=#{routing[:provider] || routing['provider'] || 'unknown'} " \
                    "model=#{routing[:model] || routing['model'] || 'unknown'} " \
                    "input_tokens=#{token_value(tokens, :input) || 0} output_tokens=#{token_value(tokens, :output) || 0} " \
                    "tool_calls=#{extract_tool_calls(pipeline_response).size} " \
                    "tool_executions=#{Array(pipeline_response.timeline).count { |event| event[:key].to_s.start_with?('tool:execute:') }} " \
                    "stop_reason=#{pipeline_response.stop&.dig(:reason) || 'unknown'} stream=true"
                  )
                  if !stream_failed && terminal == stop_reason && %w[end_turn stop_sequence stop].include?(stop_reason) &&
                     tool_calls.empty? && evidence.reply_rendered?(response: pipeline_response, emitted: full_text)
                    Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: done_payload[:response_id]) { full_text }
                  end
                rescue IOError, Errno::EPIPE, Errno::ECONNRESET, Errno::ECONNABORTED => e
                  handle_exception(e, level: :warn, handled: true, operation: 'llm.api.inference.disconnect', request_id: request_id)
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false, operation: 'llm.api.inference.stream', request_id: request_id)
                  emit_sse_event(out, 'error', { code: 'stream_error', message: e.message })
                end
                Legion::LLM::API::ResponseDelivery.wrap(env: env, body: rendered)
              else
                exec_t0 = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                pipeline_response = executor.call
                exec_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - exec_t0) * 1000).round
                log.debug("[llm][api][inference] action=executor_call duration_ms=#{exec_ms} request_id=#{request_id}")
                raw_msg = pipeline_response.message
                answer = extract_text_content(raw_msg.is_a?(Hash) ? (raw_msg[:content] || raw_msg['content']) : raw_msg)
                routing = pipeline_response.routing || {}
                tokens = pipeline_response.tokens || {}
                tool_calls = Legion::LLM::API::Translators::OpenAIResponse.build_tool_calls(pipeline_response, native: true)
                stop_reason = Legion::LLM::API::Translators::OpenAIResponse.native_stop_reason(response: pipeline_response, tool_calls: tool_calls)
                content = Legion::LLM::API::Translators::OpenAIResponse.with_server_transcript(response: pipeline_response, content: answer)

                log.info(
                  "[llm][api][inference] action=completed request_id=#{request_id} " \
                  "conversation_id=#{pipeline_response.conversation_id || conversation_id || 'none'} " \
                  "provider=#{routing[:provider] || routing['provider'] || 'unknown'} " \
                  "model=#{routing[:model] || routing['model'] || 'unknown'} " \
                  "input_tokens=#{token_value(tokens, :input) || 0} output_tokens=#{token_value(tokens, :output) || 0} " \
                  "tool_calls=#{tool_calls.size} " \
                  "tool_executions=#{Array(pipeline_response.timeline).count { |event| event[:key].to_s.start_with?('tool:execute:') }} " \
                  "stop_reason=#{pipeline_response.stop&.dig(:reason) || 'unknown'} stream=false"
                )

                payload = {
                  request_id:           request_id,
                  response_id:          pipeline_response.id,
                  content:              content,
                  tool_calls:           tool_calls,
                  stop_reason:          stop_reason,
                  requires_tool_result: stop_reason == 'tool_use' && tool_calls.any?,
                  model:                (routing[:model] || routing['model']).to_s,
                  provider:             (routing[:provider] || routing['provider'])&.to_s,
                  instance:             (routing[:instance] || routing['instance'])&.to_s,
                  tier:                 (routing[:tier] || routing['tier'])&.to_s,
                  input_tokens:         token_value(tokens, :input),
                  output_tokens:        token_value(tokens, :output),
                  conversation_id:      pipeline_response.conversation_id,
                  metrics:              build_response_metrics(pipeline_response)
                }
                payload[:thinking] = pipeline_response.thinking if include_thinking && pipeline_response.thinking
                payload.compact!
                log_native_inference_response(
                  request_id:      request_id,
                  conversation_id: pipeline_response.conversation_id || conversation_id,
                  stream:          false,
                  kind:            'json_response',
                  payload:         { data: payload }
                )
                json = json_response(payload, status_code: 200)
                if %w[end_turn stop_sequence stop].include?(stop_reason) && tool_calls.empty? && !content.strip.empty?
                  Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: payload[:response_id]) { answer }
                  Legion::LLM::API::ResponseDelivery.rendered_transcript!(env: env, executor: executor) { Digest::SHA256.hexdigest(content) }
                end
                Legion::LLM::API::ResponseDelivery.wrap(env: env, body: json)
              end
            rescue Legion::LLM::Errors::InvalidRequest => e
              translate_invalid_request(e, dialect: :native, operation: 'llm.api.native.inference.invalid_request')
            rescue Legion::LLM::Errors::InvalidHeader => e
              translate_invalid_header(e, operation: 'llm.api.native.inference.invalid_header')
            rescue Legion::LLM::Errors::NoLaneAvailable => e
              translate_no_lane_available(e, operation: 'llm.api.native.inference.no_lane_available')
            rescue Legion::LLM::Errors::EscalationExhausted => e
              translate_escalation_exhausted(e, operation: 'llm.api.native.inference.escalation_exhausted')
            rescue Legion::LLM::Errors::RoutingRejected => e
              translate_routing_rejected(e, dialect: :native, operation: 'llm.api.native.inference.routing_rejected')
            rescue Legion::LLM::AuthError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.inference.auth', request_id: request_id)
              json_error('auth_error', e.message, status_code: 401)
            rescue Legion::LLM::RateLimitError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.inference.rate_limit', request_id: request_id)
              json_error('rate_limit', e.message, status_code: 429)
            rescue Legion::LLM::TokenBudgetExceeded => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.inference.budget', request_id: request_id)
              json_error('token_budget_exceeded', e.message, status_code: 413)
            rescue Legion::LLM::ProviderDown, Legion::LLM::ProviderError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.inference.provider', request_id: request_id)
              json_error('provider_error', e.message, status_code: 502)
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: 'llm.api.inference', request_id: request_id)
              json_error('inference_error', e.message, status_code: 500)
            end

            log.debug('[llm][api][inference] POST /api/llm/inference registered')
          end
        end
      end
    end
  end
end
