# frozen_string_literal: true

require 'securerandom'
require 'time'
require 'legion/logging/helper'
require 'legion/extensions/llm'
require 'legion/llm/types'
require 'legion/llm/inference/request'
require 'legion/llm/api/client_translators/shared_extractors'
require 'legion/llm/api/client_translators/server_tool_transcript'

module Legion
  module LLM
    module API
      module ClientTranslators
        # OpenAI /v1/chat/completions client translator.
        #
        # Per Phase 5: parse_request → Canonical::Request, format_response →
        # chat.completion shape, format_error, events emitter for the chat
        # completion SSE format (data: chunk\n\n + data: [DONE]).
        class OpenAIChat
          extend Legion::Logging::Helper
          include Legion::Logging::Helper
          include SharedExtractors
          include ServerToolTranscript

          Canonical = Legion::Extensions::Llm::Canonical

          # M7/N8: a provider :error stop is an error state, not a clean
          # completion — it renders as 'error', never 'stop'. An absent or
          # unmapped stop state surfaces the same way (see on_done /
          # map_finish_reason): the client must be able to tell a
          # provider-declared stop from a stop the daemon did not observe.
          FINISH_REASON_MAP = {
            end_turn:       'stop',
            tool_use:       'tool_calls',
            max_tokens:     'length',
            stop_sequence:  'stop',
            content_filter: 'content_filter',
            error:          'error',
            pause_turn:     'tool_calls'
          }.freeze

          # G24 — declares which execution-proxy contract shape this translator
          # surfaces. Consumed by the lex-llm conformance shared examples.
          def g24_format
            :openai_chat
          end

          def parse_request(body, env = {})
            log.debug('[llm][client_translator][openai_chat] action=parse_request')
            body = symbolize(body)

            messages, system = extract_messages_and_system(body[:messages] || [])
            tools = build_tools(body[:tools])
            params = extract_params(body)
            tool_choice = extract_tool_choice(body[:tool_choice])
            external = external_refs(body, env)

            Canonical::Request.build(
              id:              body[:request_id] || env['HTTP_X_CLIENT_REQUEST_ID'] || SecureRandom.uuid,
              messages:        messages,
              system:          system,
              tools:           tools,
              tool_choice:     tool_choice,
              params:          params,
              thinking:        extract_reasoning_effort(body[:reasoning_effort]),
              stream:          body[:stream] == true,
              conversation_id: env['HTTP_X_LEGION_CONVERSATION_ID'] || body[:conversation_id],
              routing:         legion_routing_from_env(env),
              metadata:        {
                client_model:            body[:model],
                history_mode:            :replay,
                tier:                    env['HTTP_X_LEGION_TIER'] || body[:tier],
                routing_explicit:        legion_routing_explicit_from_env(env),
                cwd:                     env['HTTP_X_LEGION_CWD'] || body[:cwd],
                requested_tools:         body[:requested_tools] || [],
                client_tool_passthrough: extract_client_tool_passthrough(body, env),
                caller_context:          body[:caller],
                include_reasoning:       body[:include_reasoning] != false && body[:include_thinking] != false,
                external_refs:           external
              }.compact
            )
          end

          def build_inference_request(canonical_request, request_id:, server_caller:, modality: nil)
            tool_defs = build_tool_definitions(canonical_request.tools)

            extra = {}
            tier = canonical_request.metadata[:tier]
            cwd = canonical_request.metadata[:cwd]
            extra[:tier] = tier.to_sym if tier
            extra[:cwd] = cwd if cwd
            routing_explicit = canonical_request.metadata[:routing_explicit]
            extra[:routing_explicit] = routing_explicit if routing_explicit

            metadata = { requested_tools: canonical_request.metadata[:requested_tools] || [] }
            metadata[:client_tool_passthrough] = canonical_request.metadata[:client_tool_passthrough] unless canonical_request.metadata[:client_tool_passthrough].nil?
            metadata[:client_tool_request_count] = canonical_request.tools&.size if canonical_request.tools&.any?

            # N x N law: the executor receives canonical messages end-to-end.
            messages = canonical_request.messages
            request_kwargs = {
              id:              request_id,
              messages:        messages,
              system:          canonical_request.system,
              routing:         canonical_request.routing,
              # Body-model routing hint (SSOT v3 D19): the sole input to
              # BodyModelHintPolicy. The trusted X-Legion-Model pin in
              # `routing` supersedes it — RequestRequirements keeps that order.
              client_model:    canonical_request.metadata[:client_model],
              tools:           tool_defs,
              tool_choice:     canonical_request.tool_choice,
              thinking:        canonical_request.thinking,
              caller:          server_caller,
              conversation_id: canonical_request.conversation_id,
              metadata:        metadata.compact,
              stream:          canonical_request.stream == true,
              modality:        modality,
              cache:           { strategy: :default, cacheable: true },
              extra:           extra.empty? ? {} : extra
            }

            apply_canonical_params_to_inference(request_kwargs, canonical_request.params,
                                                canonical_metadata: canonical_request.metadata)

            Legion::LLM::Inference::Request.build(**request_kwargs)
          end

          # OpenAI chat-completions tool_choice shapes:
          #   "auto" / "none" / "required"                       → sym
          #   {type: 'function', function: {name: 'X'}}          → {type: 'function', name: 'X'}
          #   {type: 'function', name: 'X'} (lenient passthrough)→ {type: 'function', name: 'X'}
          def extract_tool_choice(raw)
            return nil if raw.nil?

            case raw
            when Hash
              symbolized = raw.transform_keys(&:to_sym)
              type = symbolized[:type].to_s
              if type == 'function'
                fn = symbolized[:function].is_a?(Hash) ? symbolized[:function].transform_keys(&:to_sym) : nil
                name = symbolized[:name] || fn&.[](:name)
                return { type: :function, name: name.to_s } if name

                symbolized
              else
                %w[auto none required].include?(type) ? type.to_sym : symbolized
              end
            when String, Symbol
              raw.to_sym
            end
          end

          def format_response(pipeline_response, model:, request_id:, include_reasoning: false)
            request_id ||= SecureRandom.uuid
            routing = pipeline_response.respond_to?(:routing) ? pipeline_response.routing || {} : {}
            tokens = pipeline_response.respond_to?(:tokens) ? pipeline_response.tokens || {} : {}
            raw_msg = pipeline_response.respond_to?(:message) ? pipeline_response.message : nil
            content = extract_content_text(raw_msg)
            stop_reason = pipeline_response.respond_to?(:stop) ? pipeline_response.stop&.dig(:reason)&.to_s : nil

            actionable_tool_calls = build_tool_calls(pipeline_response)
            resolved_model = (routing[:model] || routing['model'] || model).to_s

            # Server-owned calls remain visible as transcript content. Only
            # client-owned calls are rendered into executable tool_calls.
            finish_reason = actionable_tool_calls.empty? ? map_finish_reason(stop_reason) : 'tool_calls'

            content = nil if actionable_tool_calls.any? && content_looks_like_tool_json?(content)
            server_text = server_tool_results_text(pipeline_response)
            content = server_text + content.to_s unless server_text.empty?

            message_body = { role: 'assistant', content: content }
            message_body[:tool_calls] = actionable_tool_calls unless actionable_tool_calls.empty?

            if include_reasoning && pipeline_response.respond_to?(:thinking) && pipeline_response.thinking
              text = extract_thinking_text(pipeline_response.thinking)
              message_body[:reasoning_content] = text unless text.empty?
            end

            input = token_value(tokens, :input, :input_tokens).to_i
            output = token_value(tokens, :output, :output_tokens).to_i

            {
              id:      "chatcmpl-#{request_id.delete('-')}",
              object:  'chat.completion',
              created: Time.now.to_i,
              model:   resolved_model,
              choices: [{ index: 0, message: message_body, finish_reason: finish_reason }],
              usage:   { prompt_tokens: input, completion_tokens: output, total_tokens: input + output }
            }
          end

          def format_error(error, status_code: 500, type: 'server_error', code: nil)
            body = { error: { message: error.respond_to?(:message) ? error.message : error.to_s, type: type } }
            body[:error][:code] = code if code
            [status_code, body]
          end

          def events_emitter(out, request_id:, model:, conv_id: nil, include_reasoning: true)
            Events.new(out: out, request_id: request_id, model: model.to_s, conv_id: conv_id, include_reasoning: include_reasoning)
          end

          def format_chunk(canonical_chunk)
            return nil if canonical_chunk.nil?

            case canonical_chunk.type
            when :text_delta, :tool_progress
              chunk_envelope({ content: canonical_chunk.delta.to_s })
            when :thinking_delta
              chunk_envelope({ reasoning_content: canonical_chunk.delta.to_s })
            when :tool_call_delta
              tc = canonical_chunk.tool_call
              args = tool_fragment_field(tc, :arguments) || {}
              source = tool_fragment_field(tc, :source)
              if %i[special registry extension mcp].include?(source&.to_sym)
                text = server_tool_call_text(id: tool_fragment_field(tc, :id), name: tool_fragment_field(tc, :name), arguments: args)
                result = tool_fragment_field(tc, :result)
                text += server_tool_result_text(id: tool_fragment_field(tc, :id), result: result) unless result.nil?
                return chunk_envelope({ content: text })
              end

              chunk_envelope({
                               tool_calls: [{
                                 index:    canonical_chunk.block_index || 0,
                                 id:       tool_fragment_field(tc, :id),
                                 type:     'function',
                                 function: {
                                   name:      tool_fragment_field(tc, :name).to_s,
                                   arguments: args_as_json_string(args)
                                 }
                               }]
                             })
            when :done
              # M7/N8: the done chunk carries the provider's stop_reason —
              # map it with the same policy as the streaming/sync edges
              # (absent/unmapped → 'error', never a fabricated 'stop').
              finish_reason = FINISH_REASON_MAP[canonical_chunk.stop_reason] || 'error'
              { object: 'chat.completion.chunk', choices: [{ index: 0, delta: {}, finish_reason: finish_reason }] }
            end
          end

          # Events emitter for /v1/chat/completions streaming. Emits
          # `data: <chunk>\n\n` lines with a final `data: [DONE]\n\n`.
          class Events
            include Legion::Logging::Helper
            include ServerToolTranscript

            def initialize(out:, request_id:, model:, conv_id: nil, include_reasoning: true)
              @out = out
              @request_id = request_id
              @model = model
              @conv_id = conv_id
              @include_reasoning = include_reasoning
              @done_emitted = false
              @server_tool_calls = {}
              @client_tool_indices = {}
            end

            def on_start(model:, request_id:, input_tokens:)
              _ = model
              _ = request_id
              _ = input_tokens
              # Chat completions stream has no equivalent of "message_start";
              # initial role marker piggybacks on the first text delta.
            end

            def on_text_open(block_index:)
              _ = block_index
              # No explicit open in chat.completion.chunk format.
            end

            def on_text_delta(block_index:, text:)
              _ = block_index
              emit_chunk(delta_envelope({ content: text }))
            end

            def on_text_close(block_index:)
              _ = block_index
            end

            def on_thinking_open(block_index:)
              _ = block_index
            end

            def on_thinking_delta(block_index:, text:, signature:)
              _ = block_index
              _ = signature
              return unless @include_reasoning
              return if text.to_s.empty?

              emit_chunk(delta_envelope({ reasoning_content: text }))
            end

            def on_thinking_close(block_index:, signature:)
              _ = block_index
              _ = signature
            end

            def on_tool_call_open(block_index:, tool_call:, server_tool:)
              if server_tool
                @server_tool_calls[block_index] = { id: tool_call[:id], name: tool_call[:name], arguments: +'' }
                return
              end

              # Only client calls occupy positions in delta.tool_calls.
              @client_tool_indices[block_index] = @client_tool_indices.size
              emit_chunk(delta_envelope({
                                          tool_calls: [{
                                            index:    @client_tool_indices.fetch(block_index),
                                            id:       tool_call[:id],
                                            type:     'function',
                                            function: {
                                              name:      tool_call[:name].to_s,
                                              arguments: ''
                                            }
                                          }]
                                        }))
            end

            def on_tool_call_delta(block_index:, partial_arguments_json:)
              return if partial_arguments_json.to_s.empty?

              if (state = @server_tool_calls[block_index])
                state[:arguments] << partial_arguments_json
                return
              end

              emit_chunk(delta_envelope({
                                          tool_calls: [{
                                            index:    @client_tool_indices.fetch(block_index),
                                            function: { arguments: partial_arguments_json }
                                          }]
                                        }))
            end

            def on_tool_call_close(block_index:)
              state = @server_tool_calls[block_index]
              return unless state

              on_text_delta(block_index: block_index, text: server_tool_call_text(**state))
            end

            def on_tool_call_abort(**)
              nil
            end

            def on_tool_progress(block_index:, chunk:, **)
              on_text_delta(block_index: block_index, text: chunk.delta)
            end

            def on_server_tool_result(block_index:, tool_call_id:, result_text:, **)
              on_text_delta(block_index: block_index, text: server_tool_result_text(id: tool_call_id, result: result_text))
            end

            def on_keep_alive
              @out << ": keep-alive\n\n"
            end

            def on_message_delta(stop_reason:, output_tokens:)
              _ = stop_reason
              _ = output_tokens
              # Trailing fields fold into on_done.
            end

            def on_done(stop_reason:, usage:, model:)
              return if @done_emitted

              # M7/N8: an absent or unmapped stop state renders as 'error',
              # never a fabricated 'stop'.
              finish_reason = FINISH_REASON_MAP[stop_reason] || 'error'
              done_chunk = {
                id:      "chatcmpl-#{@request_id.to_s.delete('-')}",
                object:  'chat.completion.chunk',
                created: Time.now.to_i,
                model:   model.to_s,
                choices: [{ index: 0, delta: {}, finish_reason: finish_reason }],
                usage:   {
                  prompt_tokens:     usage[:input_tokens].to_i,
                  completion_tokens: usage[:output_tokens].to_i,
                  total_tokens:      usage[:input_tokens].to_i + usage[:output_tokens].to_i
                }
              }
              emit_chunk(done_chunk)
              @out << "data: [DONE]\n\n"
              @done_emitted = true
            end

            def on_error(message:, type:, status_code:)
              _ = status_code
              emit_chunk({ error: { message: message, type: type } })
              @out << "data: [DONE]\n\n" unless @done_emitted
              @done_emitted = true
            end

            private

            def emit_chunk(chunk)
              @out << "data: #{Legion::JSON.dump(chunk)}\n\n"
            end

            def delta_envelope(delta, finish_reason: nil)
              {
                id:      "chatcmpl-#{@request_id.to_s.delete('-')}",
                object:  'chat.completion.chunk',
                created: Time.now.to_i,
                model:   @model,
                choices: [{ index: 0, delta: delta, finish_reason: finish_reason }]
              }
            end
          end

          private

          def extract_reasoning_effort(effort)
            return nil if effort.nil?

            Legion::Extensions::Llm::Canonical::Thinking::Config.build(effort: effort)
          rescue ArgumentError => e
            raise Legion::LLM::Errors::InvalidRequest, e.message, cause: e
          end

          def chunk_envelope(delta, finish_reason: nil)
            {
              id:      "chatcmpl-#{SecureRandom.uuid.delete('-')}",
              object:  'chat.completion.chunk',
              created: Time.now.to_i,
              choices: [{ index: 0, delta: delta, finish_reason: finish_reason }]
            }
          end

          def symbolize(body)
            return {} if body.nil?
            return body.transform_keys(&:to_sym) if body.respond_to?(:transform_keys)

            body
          end

          def extract_messages_and_system(raw)
            system_content = nil
            messages = []
            raw.each do |msg|
              m = symbolize(msg)
              role = m[:role].to_sym
              case role
              when :system
                system_content = extract_system_text(m[:content])
              when :assistant
                entry = { role: role, content: canonicalize_content_parts(m[:content]) }
                entry[:tool_calls] = normalize_assistant_tool_calls(m[:tool_calls]) if m[:tool_calls]
                messages << entry
              when :tool
                messages << { role: role, content: canonicalize_content_parts(m[:content]), tool_call_id: m[:tool_call_id] }.compact
              else
                messages << { role: role, content: canonicalize_content_parts(m[:content]) }
              end
            end
            [messages, system_content]
          end

          def normalize_assistant_tool_calls(tool_calls)
            return nil unless tool_calls.is_a?(Array) && tool_calls.any?

            tool_calls.filter_map do |tc|
              tc = symbolize(tc)
              fn = symbolize(tc[:function])
              next unless fn.is_a?(Hash)

              {
                id:        tc[:id] || "call_#{fn[:name]}_#{SecureRandom.hex(8)}",
                name:      fn[:name].to_s,
                arguments: fn[:arguments].is_a?(String) ? safe_parse_args(fn[:arguments]) : (fn[:arguments] || {})
              }
            rescue StandardError => e
              handle_exception(e, level: :warn, handled: true,
                                  operation: 'llm.client_translator.openai_chat.normalize_tool_call')
              nil
            end
          end

          def build_tools(raw)
            return nil unless raw.is_a?(Array) && !raw.empty?

            # M5/H1: a client-declared tool carries NO source — source is
            # explicit-or-absent, never fabricated. The dispatch-side source
            # (:client) is stamped by build_tool_definitions (the OUTBOUND
            # tool-definition builder), not on the canonical request tools.
            raw.filter_map do |tool|
              t = symbolize(tool)
              if t[:type].to_s == 'function'
                fn = symbolize(t[:function])
                next unless fn.is_a?(Hash) && fn[:name].to_s.length.positive?

                { name: fn[:name].to_s, description: fn[:description].to_s, parameters: fn[:parameters] || {} }
              elsif t[:name].to_s.length.positive?
                { name: t[:name].to_s, description: t[:description].to_s, parameters: t[:parameters] || {} }
              end
            end
          end

          def extract_params(body)
            params = {
              # Canonical member keys only — client spellings (max_output_tokens,
              # num_predict, max_completion_tokens, stop) are translated at this
              # edge (03 O03a).
              max_tokens:        param_spelling(body, :max_tokens),
              temperature:       body[:temperature],
              top_p:             body[:top_p],
              top_k:             body[:top_k],
              stop_sequences:    param_spelling(body, :stop_sequences),
              frequency_penalty: body[:frequency_penalty],
              presence_penalty:  body[:presence_penalty],
              response_format:   body[:response_format],
              seed:              body[:seed]
            }.compact
            params.empty? ? nil : params
          end

          def extract_client_tool_passthrough(body, env)
            if env.key?('HTTP_X_LEGION_CLIENT_TOOL_PASSTHROUGH')
              env['HTTP_X_LEGION_CLIENT_TOOL_PASSTHROUGH'] == 'true'
            elsif [true, false].include?(body[:client_tool_passthrough])
              body[:client_tool_passthrough]
            end
          end

          def external_refs(body, env)
            refs = {
              http_thread_id:    env['HTTP_THREAD_ID'],
              client_request_id: env['HTTP_X_CLIENT_REQUEST_ID'],
              user_provided_id:  body[:request_id]
            }.compact
            refs.empty? ? nil : refs
          end

          def build_tool_definitions(canonical_tools)
            return [] if canonical_tools.nil? || canonical_tools.empty?

            canonical_tools.values.filter_map do |t|
              hash = t.respond_to?(:to_h) ? t.to_h : t
              next if hash[:name].to_s.empty?

              Legion::LLM::Types::ToolDefinition.build(
                name:        hash[:name].to_s,
                description: hash[:description].to_s,
                parameters:  hash[:parameters] || {},
                source:      { type: :client, executable: true }
              )
            rescue StandardError => e
              handle_exception(e, level: :warn, handled: true,
                                  operation: 'llm.client_translator.openai_chat.build_tool', tool_name: hash[:name])
              nil
            end
          end

          # Actionable tool_calls only — server-executed (resolved) LegionIO
          # tools are filtered out per G24. The server-side exchange landed
          # in the conversation history via the executor's tool loop; the
          # chat.completions surface only carries client-callable tools.
          def build_tool_calls(pipeline_response)
            tools = pipeline_response.respond_to?(:tools) ? pipeline_response.tools : nil
            return [] unless tools.respond_to?(:any?) && tools.any?

            tools.each_with_index.filter_map do |tc, idx|
              # G3: the envelope carries Array<Canonical::ToolCall> — member
              # reads only (the former respond_to?/Hash dual shape was the
              # split-world seam).
              name = tc.name
              args = tc.arguments
              next if name.nil?
              next if server_tool_resolved?(tc)

              {
                id:       tc.id,
                type:     'function',
                index:    idx,
                function: {
                  name:      name.to_s,
                  arguments: args_as_json_string(args)
                }
              }
            end
          end

          # The canonical ToolCall.source is the closed dispatch-type enum —
          # a server-executed (G24) tool is registry/special/extension/mcp
          # with a populated result.
          def server_tool_resolved?(tool_call)
            source = tool_call.source
            return false if source.nil?
            return false unless %i[special registry extension mcp].include?(source.to_sym)

            !tool_call.result.nil?
          end

          def server_tool_results_text(pipeline_response)
            tools = pipeline_response.respond_to?(:tools) ? pipeline_response.tools : nil
            return '' unless tools.respond_to?(:any?) && tools.any?

            tools.filter_map do |tool_call|
              next unless server_tool_resolved?(tool_call)

              server_tool_exchange_text(tool_call: tool_call)
            end.join
          end

          # M7/N8: one finish-reason policy. A provider-declared stop maps
          # to its dialect spelling; an absent or unmapped stop state
          # surfaces as 'error' — never a fabricated 'stop' (the client must
          # be able to tell a provider-declared stop from a stop the daemon
          # did not observe). The canonical stop vocabulary is the enum; the
          # legacy 'stop'/'length' spellings are retained so a value that
          # already arrived in dialect form still maps cleanly.
          def map_finish_reason(stop_reason)
            return 'error' if stop_reason.nil? || stop_reason.to_s.empty?

            mapping = { 'end_turn' => 'stop', 'stop' => 'stop', 'length' => 'length',
                        'max_tokens' => 'length', 'tool_use' => 'tool_calls',
                        'tool_calls' => 'tool_calls', 'content_filter' => 'content_filter',
                        'stop_sequence' => 'stop', 'error' => 'error' }
            mapping.fetch(stop_reason.to_s, 'error')
          end

          def content_looks_like_tool_json?(content)
            stripped = content.to_s.strip
            return false unless stripped.start_with?('{"') && stripped.end_with?('}')

            parsed = Legion::JSON.parse(stripped, symbolize_names: false)
            parsed.is_a?(Hash) && parsed.keys.any?
          rescue Legion::JSON::ParseError, StandardError
            false
          end

          def safe_parse_args(str)
            Legion::JSON.parse(str, symbolize_names: false)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.client_translator.openai_chat.safe_parse_args')
            str
          end
        end
      end
    end
  end
end
