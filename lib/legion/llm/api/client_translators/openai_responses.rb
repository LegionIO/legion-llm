# frozen_string_literal: true

require 'securerandom'
require 'time'
require 'legion/logging/helper'
require 'legion/extensions/llm'
require 'legion/llm/types'
require 'legion/llm/inference/request'
require 'legion/llm/api/client_translators/shared_extractors'
require 'legion/llm/api/client_translators/server_tool_transcript'
require 'legion/llm/api/client_translators/mcp_items'

module Legion
  module LLM
    module API
      module ClientTranslators
        # OpenAI /v1/responses (Responses API) client translator.
        #
        # Per Phase 5:
        #   - parse_request(body, env) -> Canonical::Request (handles
        #     input/instructions/reasoning/tools shapes specific to /v1/responses)
        #   - format_response(canonical_or_pipeline_response) -> Hash with output[]
        #     containing {thinking, function_call, message} items
        #   - format_error(error, status_code:, type:)
        #   - events_emitter(out, ...) -> Events emitter conforming to the
        #     StreamAssembler contract.
        class OpenAIResponses
          extend Legion::Logging::Helper
          include Legion::Logging::Helper
          include SharedExtractors
          include ServerToolTranscript
          include MCPItems

          Canonical = Legion::Extensions::Llm::Canonical

          # JSON Unicode escapes keep raw SSE byte buffers safe to serialize as
          # JSON again, even when an HTTP client labels them ASCII-8BIT. Escape
          # only at the wire boundary; canonical values and decoded strings stay
          # intact. UTF-16 code units preserve non-BMP characters (RFC 8259 §7).
          def self.format_sse_event(event:, payload:, **)
            json = Legion::JSON.dump(payload).encode(Encoding::US_ASCII, fallback: lambda { |character|
              character.encode(Encoding::UTF_16BE).unpack('n*').map { |unit| format('\\u%04x', unit) }.join
            })
            "event: #{event}\ndata: #{json}\n\n"
          end

          # One usage projection for synchronous responses and stream trailers.
          module UsageRendering
            include SharedExtractors

            private

            def format_usage(tokens)
              i = token_value(tokens, :input_tokens, :input).to_i
              o = token_value(tokens, :output_tokens, :output).to_i
              result = { input_tokens: i, output_tokens: o, total_tokens: i + o }
              details = tokens.is_a?(Hash) ? (tokens[:output_tokens_details] || tokens['output_tokens_details']) : nil
              details = details.is_a?(Hash) ? details.transform_keys(&:to_sym) : {}
              thinking = tokens.is_a?(Hash) ? (tokens[:thinking_tokens] || tokens['thinking_tokens']) : nil
              details[:reasoning_tokens] = thinking.to_i unless thinking.nil?
              result[:output_tokens_details] = details unless details.empty?
              result
            end
          end

          include UsageRendering

          # Synchronous envelopes and SSE terminals render the same canonical
          # stop state. Token exhaustion and filtering are incomplete responses.
          module TerminalRendering
            private

            def response_terminal_state(reason)
              case reason&.to_sym
              when :max_tokens
                { status: 'incomplete', incomplete_details: { reason: 'max_output_tokens' } }
              when :content_filter
                { status: 'incomplete', incomplete_details: { reason: 'content_filter' } }
              when :end_turn, :stop_sequence, :tool_use, :pause_turn
                { status: 'completed', incomplete_details: nil }
              else
                { status: 'failed', incomplete_details: nil }
              end
            end
          end

          include TerminalRendering

          # G24 — declares which execution-proxy contract shape this translator
          # surfaces. Consumed by the lex-llm conformance shared examples.
          def g24_format
            :openai_responses
          end

          def self.conversation_id(body:, env:, **)
            reference = env['HTTP_X_LEGION_CONVERSATION_ID'] || env['HTTP_THREAD_ID'] || body[:conversation]
            return if reference.nil?

            id = reference.is_a?(Hash) ? (reference[:id] || reference['id']) : reference
            raise Legion::LLM::Errors::InvalidRequest, 'conversation requires a nonempty string ID' unless id.is_a?(String) && !id.strip.empty?

            id
          end

          def parse_request(body, env = {})
            log.debug('[llm][client_translator][openai_responses] action=parse_request')
            body = symbolize(body)

            system, messages = build_system_and_messages(input: body[:input], instructions: body[:instructions])
            tools = build_tools(body[:tools])
            params = build_params(body)
            thinking = build_thinking(body[:reasoning])
            tool_choice = build_tool_choice(body[:tool_choice])

            Canonical::Request.build(
              id:              env['HTTP_X_CLIENT_REQUEST_ID'] || "resp_#{SecureRandom.hex(16)}",
              system:          system,
              messages:        messages,
              tools:           tools,
              tool_choice:     tool_choice,
              params:          params,
              thinking:        thinking,
              stream:          body[:stream] == true,
              conversation_id: Legion::LLM::API::ClientTranslators::OpenAIResponses.conversation_id(body: body, env: env),
              routing:         legion_routing_from_env(env),
              metadata:        {
                client_model:     body[:model],
                routing_headers:  Legion::LLM::API::ClientTranslators::SharedExtractors.routing_headers(env: env),
                # previous_response_id is an external continuation reference,
                # not a local restoration. Both it and an explicit body
                # conversation identify incremental delivery; header-only
                # identifiers remain replay semantics.
                history_mode:     body[:conversation] || body[:previous_response_id] ? :delta : :replay,
                tier:             env['HTTP_X_LEGION_TIER'],
                routing_explicit: legion_routing_explicit_from_env(env),
                external_refs:    external_refs(body, env)
              }.compact
            )
          end

          # When the caller asks for reasoning (`reasoning.effort` set) but
          # didn't pin a summary mode, default to `summary: 'auto'`. OpenAI's
          # /v1/responses lane omits reasoning summary content unless the
          # request opts in — without this, codex→openai cells return only
          # the message item (no reasoning), and the e2e validator
          # reports "reasoning never produced" (P5-final-cells.md B3).
          def ensure_reasoning_summary(body)
            reasoning = body[:reasoning]
            return body unless reasoning.is_a?(Hash)

            normalized = reasoning.transform_keys { |k| k.respond_to?(:to_sym) ? k.to_sym : k }
            return body.merge(reasoning: normalized) if normalized.key?(:summary)
            return body unless normalized[:effort]

            body.merge(reasoning: normalized.merge(summary: 'auto'))
          end

          def build_inference_request(canonical_request, request_id:, server_caller:, modality: nil, origin: {}, **)
            tool_defs = build_tool_definitions(canonical_request.tools)

            extra = {}
            tier = canonical_request.metadata[:tier]
            extra[:tier] = Legion::LLM::API::ClientTranslators::SharedExtractors.tier_hint(value: tier) unless tier.nil?
            routing_explicit = canonical_request.metadata[:routing_explicit]
            extra[:routing_explicit] = routing_explicit if routing_explicit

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
              caller:          server_caller,
              conversation_id: canonical_request.conversation_id,
              stream:          canonical_request.stream == true,
              modality:        modality,
              # N2: shared execution carries the canonical Thinking::Config
              # (or nil) — the client dialect is re-shaped by the PROVIDER
              # translator at the provider edge, never in the pipeline.
              thinking:        canonical_request.thinking,
              cache:           { strategy: :default, cacheable: true },
              extra:           extra,
              metadata:        canonical_request.metadata.except(:routing_headers).merge(origin)
            }

            apply_canonical_params_to_inference(request_kwargs, canonical_request.params,
                                                canonical_metadata: canonical_request.metadata)

            Legion::LLM::Inference::Request.build(**request_kwargs)
          end

          alias build_tool_choice extract_tool_choice

          def output_tool_items(response:, **)
            build_output_server_tool_items(response) + build_output_tool_calls(response)
          end

          def format_response(pipeline_response, model:, request_id:)
            routing = pipeline_response.respond_to?(:routing) ? pipeline_response.routing || {} : {}
            tokens = pipeline_response.respond_to?(:tokens) ? pipeline_response.tokens || {} : {}
            raw_msg = pipeline_response.respond_to?(:message) ? pipeline_response.message : nil
            content = extract_content_text(raw_msg)
            resolved_model = (routing[:model] || routing['model'] || model).to_s
            stop = pipeline_response.respond_to?(:stop) ? pipeline_response.stop : nil
            reason = stop.is_a?(Hash) ? (stop[:reason] || stop['reason']) : nil
            terminal_state = response_terminal_state(reason)

            tool_items = output_tool_items(response: pipeline_response)
            reasoning = build_output_reasoning(pipeline_response)

            output = [*reasoning, *tool_items]
            unless content.to_s.strip.empty? && tool_items.any?
              output << {
                type:    'message',
                id:      "msg_#{SecureRandom.hex(12)}",
                role:    'assistant',
                content: [{ type: 'output_text', text: content }],
                status:  terminal_state[:status] == 'completed' ? 'completed' : 'incomplete'
              }
            end

            # M7: the response status is the stop state's dialect rendering —
            # a provider-declared completion stop is 'completed', an explicit
            # truncation (max_tokens) is 'incomplete', and an :error or an
            # absent/unmapped stop state is 'failed'. Never a hardcoded
            # 'completed': the client must be able to tell a clean turn from
            # a turn the daemon could not confirm completed. (Output items
            # that did complete keep their own 'completed' item status — the
            # response-level status is the turn's state.) Client-callable
            # calls and LegionIO-run results ride in output[]; requires_action
            # / action_required are Assistants API concepts that real
            # Responses clients (Codex) reject.
            {
              id:         request_id,
              object:     'response',
              created_at: Time.now.to_i,
              model:      resolved_model,
              output:     output,
              usage:      format_usage(tokens),
              **terminal_state
            }
          end

          def format_error(error, status_code: 500, type: 'server_error')
            [status_code, { error: { message: error.respond_to?(:message) ? error.message : error.to_s, type: type } }]
          end

          def events_emitter(out, request_id:, model:, conv_id: nil)
            Events.new(out: out, request_id: request_id, model: model.to_s, conv_id: conv_id)
          end

          # Format a single Canonical::Chunk to a /v1/responses SSE event hash.
          def format_chunk(canonical_chunk)
            return nil if canonical_chunk.nil?

            case canonical_chunk.type
            when :text_delta, :tool_progress
              { type: 'response.output_text.delta', delta: extract_content_text(canonical_chunk.delta),
                output_index: canonical_chunk.block_index || 0 }
            when :thinking_delta
              { type: 'response.thinking.delta', delta: canonical_chunk.delta.to_s,
                output_index: canonical_chunk.block_index || 0 }
            when :tool_call_delta
              format_tool_call_delta_chunk(canonical_chunk)
            when :done
              { type: "response.#{response_terminal_state(canonical_chunk.stop_reason)[:status]}" }
            end
          end

          # Server-owned calls are visible transcript content, never executable
          # function calls. Client-owned argument deltas keep their wire shape.
          def format_tool_call_delta_chunk(canonical_chunk)
            tc = canonical_chunk.tool_call
            args = tool_fragment_field(tc, :arguments) || {}
            output_index = canonical_chunk.block_index || 0

            if server_tool_chunk?(tc)
              label = tool_fragment_field(tc, :metadata)&.[](:mcp_server_label)
              if label
                result = tool_fragment_field(tc, :result)
                item = mcp_item(id: tool_fragment_field(tc, :id), name: tool_fragment_field(tc, :name), arguments: args,
                                server_label: label, result: result, error: tool_fragment_field(tc, :error),
                                status: result.nil? ? 'in_progress' : nil)
                return { type: result.nil? ? 'response.output_item.added' : 'response.output_item.done', output_index: output_index, item: item }
              end
              text = server_tool_call_text(id: tool_fragment_field(tc, :id), name: tool_fragment_field(tc, :name), arguments: args)
              result = tool_fragment_field(tc, :result)
              text += server_tool_result_text(id: tool_fragment_field(tc, :id), result: result) unless result.nil?
              { type: 'response.output_text.delta', output_index: output_index, delta: text }
            else
              { type:         'response.function_call_arguments.delta',
                output_index: output_index,
                delta:        args_as_json_string(args) }
            end
          end

          def server_tool_chunk?(tool_call)
            # The chunk fragment's source is the closed dispatch-type enum
            # (R4 fragment contract) — server-executed tools are the
            # registry/special/extension/mcp set (G24).
            source = tool_fragment_field(tool_call, :source)
            return false if source.nil?

            %i[special registry extension mcp].include?(source.to_sym)
          end

          # SSE Events emitter for /v1/responses. Emits sequence_number'd events
          # following the OpenAI Responses API spec.
          class Events
            include Legion::Logging::Helper
            include UsageRendering
            include TerminalRendering
            include ServerToolTranscript
            include MCPItems

            attr_reader :completed_response_id

            # Item IDs distinguish equal progress lines, and their positions
            # bind them to the actual sequence of server calls in this reply.
            def completed_progress
              return unless @completed_response_id

              calls = 0
              rows = @output_items.filter_map do |item|
                calls += 1 if item[:type] == 'mcp_call'
                next unless item[:phase] == 'commentary'

                [calls, item[:id], item.dig(:content, 0, :text)]
              end
              rows if calls.positive? && rows.any?
            end

            def initialize(out:, request_id:, model:, conv_id: nil)
              @out = out
              @request_id = request_id
              @model = model
              @conv_id = conv_id
              @seq = 0
              @output_items = []
              @msg_opened = false
              @full_reasoning = +''
              @thinking_state = nil
              @pending_tool_calls = {} # block_index => { id, name, arguments_str, output_index }
              @created_at = Time.now.to_i
            end

            def on_start(model:, request_id:, input_tokens:)
              _ = input_tokens
              base = { id: request_id, object: 'response', created_at: @created_at,
                       status: 'in_progress', model: model.to_s, output: [], usage: nil }
              emit('response.created',     { type: 'response.created',     sequence_number: next_seq, response: base })
              emit('response.in_progress', { type: 'response.in_progress', sequence_number: next_seq, response: base })
            end

            def on_text_open(block_index:)
              _ = block_index
              open_message
            end

            def on_text_delta(block_index:, text:)
              _ = block_index
              close_thinking_item
              open_message
              @full_text << text
              emit('response.output_text.delta', {
                     type: 'response.output_text.delta', sequence_number: next_seq,
                     output_index: @msg_index, content_index: 0, item_id: @msg_id, delta: text
                   })
            end

            def on_text_close(block_index:)
              _ = block_index
              # Closure happens at on_done.
            end

            def on_thinking_open(block_index:)
              _ = block_index
              return if @thinking_state

              state = {
                type:     'thinking',
                id:       "thnk_#{SecureRandom.hex(12)}",
                thinking: +'',
                status:   'in_progress'
              }
              @output_items << state
              @thinking_state = state
              output_index = @output_items.length - 1
              emit('response.output_item.added', {
                     type: 'response.output_item.added', sequence_number: next_seq,
                     output_index: output_index, item: state
                   })
              emit('response.thinking_part.added', {
                     type: 'response.thinking_part.added', sequence_number: next_seq,
                     output_index: output_index, item_id: state[:id],
                     part: { type: 'thinking', thinking: '' }
                   })
            end

            def on_thinking_delta(block_index:, text:, signature:)
              _ = block_index
              _ = signature
              return if text.to_s.empty? || @thinking_state.nil?

              @full_reasoning << text
              @thinking_state[:thinking] << text
              output_index = @output_items.index(@thinking_state)
              emit('response.thinking.delta', {
                     type: 'response.thinking.delta', sequence_number: next_seq,
                     output_index: output_index, item_id: @thinking_state[:id], delta: text
                   })
            end

            def on_thinking_close(block_index:, signature:)
              _ = block_index
              _ = signature
              close_thinking_item
            end

            def on_tool_call_open(block_index:, tool_call:, server_tool:)
              tc_id = tool_call[:id] || "call_#{SecureRandom.hex(12)}"
              if server_tool
                @pending_tool_calls[block_index] = {
                  id: tc_id, name: tool_call[:name].to_s, arguments_str: +'', server_tool: true,
                  server_label: tool_call.dig(:metadata, :mcp_server_label)
                }
                open_mcp_call(@pending_tool_calls[block_index]) if @pending_tool_calls[block_index][:server_label]
                return
              end

              idx = @output_items.length
              item = { id: tc_id, type: 'function_call', name: tool_call[:name].to_s,
                       call_id: tc_id, arguments: '', status: 'in_progress' }
              @output_items << item
              @pending_tool_calls[block_index] = {
                id:            tc_id,
                name:          tool_call[:name].to_s,
                arguments_str: +'',
                output_index:  idx
              }
              emit('response.output_item.added', {
                     type: 'response.output_item.added', sequence_number: next_seq,
                     output_index: idx, item: item
                   })
            end

            def on_tool_call_delta(block_index:, partial_arguments_json:)
              state = @pending_tool_calls[block_index]
              return if state.nil?

              return if partial_arguments_json.empty?

              state[:arguments_str] << partial_arguments_json
              if state[:server_label]
                emit_mcp_event('response.mcp_call_arguments.delta', state, delta: partial_arguments_json)
                return
              end
              return if state[:server_tool]

              emit('response.function_call_arguments.delta', {
                     type: 'response.function_call_arguments.delta', sequence_number: next_seq,
                     output_index: state[:output_index], item_id: state[:id], delta: partial_arguments_json
                   })
            end

            def on_tool_call_close(block_index:)
              state = @pending_tool_calls[block_index]
              return if state.nil?

              if state[:server_label]
                emit_mcp_event('response.mcp_call_arguments.done', state, arguments: state[:arguments_str])
                @output_items[state[:output_index]][:arguments] = state[:arguments_str].dup
                @output_items[state[:output_index]][:status] = 'calling'
                return
              end
              if state[:server_tool]
                text = server_tool_call_text(id: state[:id], name: state[:name], arguments: state[:arguments_str])
                on_text_delta(block_index: block_index, text: text)
                return
              end

              emit('response.function_call_arguments.done', {
                     type: 'response.function_call_arguments.done', sequence_number: next_seq,
                     output_index: state[:output_index], item_id: state[:id],
                     arguments: state[:arguments_str]
                   })
              completed = { id: state[:id], type: 'function_call', name: state[:name],
                            call_id: state[:id], arguments: state[:arguments_str], status: 'completed' }
              emit('response.output_item.done', {
                     type: 'response.output_item.done', sequence_number: next_seq,
                     output_index: state[:output_index], item: completed
                   })
              @output_items[state[:output_index]] = completed
            end

            def on_tool_call_abort(**)
              nil
            end

            # Keep status in its own commentary item. The MCP item remains
            # open and the next model text starts a separate message.
            def on_tool_progress(block_index:, chunk:, **)
              # A preamble now closes separately from the final answer.
              @output_items[@msg_index][:phase] = 'commentary' if @msg_opened
              finish_message(status: 'completed')
              open_message(phase: 'commentary')
              on_text_delta(block_index: block_index, text: chunk.delta)
              finish_message(status: 'completed')
            end

            def on_server_tool_result(block_index:, tool_call_id:, result_text:, error: nil)
              state = @pending_tool_calls.values.reverse_each.find { |call| call[:server_tool] && call[:id] == tool_call_id }
              if state && state[:server_label]
                item = mcp_item(id: state[:id], name: state[:name], arguments: state[:arguments_str],
                                server_label: state[:server_label], result: result_text, error: error)
                @output_items[state[:output_index]] = item
                emit_mcp_event(error ? 'response.mcp_call.failed' : 'response.mcp_call.completed', state)
                emit('response.output_item.done', {
                       type: 'response.output_item.done', sequence_number: next_seq,
                       output_index: state[:output_index], item: item
                     })
                return
              end
              on_text_delta(block_index: block_index, text: server_tool_result_text(id: tool_call_id, result: result_text))
            end

            def open_mcp_call(state)
              close_thinking_item
              state[:output_index] = @output_items.length
              item = mcp_item(id: state[:id], name: state[:name], arguments: '', server_label: state[:server_label], status: 'in_progress')
              @output_items << item
              emit('response.output_item.added', {
                     type: 'response.output_item.added', sequence_number: next_seq,
                     output_index: state[:output_index], item: item
                   })
              emit_mcp_event('response.mcp_call.in_progress', state)
            end

            def emit_mcp_event(type, state, **fields)
              emit(type, { type: type, sequence_number: next_seq, item_id: state[:id], output_index: state[:output_index], **fields })
            end

            def on_keep_alive
              # SSE comment line — keeps the connection alive without issuing
              # a typed event.
              @out << ": keep-alive\n\n"
            end

            def on_message_delta(stop_reason:, output_tokens:)
              _ = stop_reason
              _ = output_tokens
              # Consolidated trailer happens in on_done.
            end

            def on_done(stop_reason:, usage:, model:)
              close_thinking_item
              terminal_state = response_terminal_state(stop_reason)

              finish_message(status: terminal_state[:status] == 'completed' ? 'completed' : 'incomplete')

              # Client function handoffs complete normally. Truncated or failed
              # turns use their documented terminal event and retain any earlier
              # completed server-tool items in the final output.
              @output_items.reject! { |item| item[:type] == 'function_call' && item[:status] == 'in_progress' } unless terminal_state[:status] == 'completed'
              event_type = "response.#{terminal_state[:status]}"
              emit(event_type, {
                     type: event_type, sequence_number: next_seq,
                     response: {
                       id: @request_id, object: 'response', created_at: @created_at,
                       **terminal_state, model: model.to_s,
                       output: @output_items, usage: format_usage(usage)
                     }
                   })
              @completed_response_id = @request_id if %i[end_turn stop_sequence].include?(stop_reason)
            end

            def on_error(message:, type:, status_code:)
              _ = status_code
              emit('error', { type: 'error', message: message, code: type })
            end

            private

            def emit(event_name, payload)
              @out << Legion::LLM::API::ClientTranslators::OpenAIResponses.format_sse_event(event: event_name, payload: payload)
            end

            def next_seq
              @seq += 1
            end

            def finish_message(status:)
              return unless @msg_opened

              part = { type: 'output_text', text: @full_text, annotations: [] }
              emit('response.output_text.done', {
                     type: 'response.output_text.done', sequence_number: next_seq,
                     output_index: @msg_index, content_index: 0, item_id: @msg_id, text: @full_text
                   })
              emit('response.content_part.done', {
                     type: 'response.content_part.done', sequence_number: next_seq,
                     output_index: @msg_index, content_index: 0, item_id: @msg_id, part: part
                   })
              completed = @output_items[@msg_index].merge(status: status, content: [part])
              emit('response.output_item.done', {
                     type: 'response.output_item.done', sequence_number: next_seq,
                     output_index: @msg_index, item: completed
                   })
              @output_items[@msg_index] = completed
              @msg_opened = false
            end

            def open_message(phase: nil)
              return if @msg_opened

              @msg_index = @output_items.length
              @msg_id = "msg_#{SecureRandom.hex(12)}"
              @full_text = +''
              message_item = { id: @msg_id, type: 'message', role: 'assistant', content: [], status: 'in_progress' }
              message_item[:phase] = phase if phase
              @output_items << message_item
              emit('response.output_item.added', {
                     type: 'response.output_item.added', sequence_number: next_seq,
                     output_index: @msg_index, item: message_item
                   })
              emit('response.content_part.added', {
                     type: 'response.content_part.added', sequence_number: next_seq,
                     output_index: @msg_index, content_index: 0, item_id: @msg_id,
                     part: { type: 'output_text', text: '', annotations: [] }
                   })
              @msg_opened = true
            end

            def close_thinking_item
              return unless @thinking_state && @thinking_state[:status] == 'in_progress'

              output_index = @output_items.index(@thinking_state)
              @thinking_state[:status] = 'completed'
              text = @thinking_state[:thinking].to_s
              emit('response.thinking.done', {
                     type: 'response.thinking.done', sequence_number: next_seq,
                     output_index: output_index, item_id: @thinking_state[:id], text: text
                   })
              emit('response.thinking_part.done', {
                     type: 'response.thinking_part.done', sequence_number: next_seq,
                     output_index: output_index, item_id: @thinking_state[:id],
                     part: { type: 'thinking', thinking: text }
                   })
              emit('response.output_item.done', {
                     type: 'response.output_item.done', sequence_number: next_seq,
                     output_index: output_index, item: @thinking_state
                   })
              @thinking_state = nil
            end
          end

          private

          def symbolize(body)
            return {} if body.nil?
            return body.transform_keys(&:to_sym) if body.respond_to?(:transform_keys)

            body
          end

          # SSOT: system content belongs in the canonical `system:` field (as the
          # Anthropic translator does), NOT as a role:system message. Extract it
          # from top-level `instructions` and from any inline system/developer
          # input items, and return [system_string_or_nil, non_system_messages].
          def build_system_and_messages(input:, instructions: nil, **)
            raw = case input
                  when Array  then normalize_input_array(input: input)
                  when String then [{ role: 'user', content: input }]
                  else             []
                  end

            system_parts = []
            system_parts << instructions.to_s if instructions
            messages = []
            raw.each do |m|
              role = (m[:role] || m['role']).to_s
              if role == 'system'
                system_parts << extract_system_text(m[:content] || m['content'])
              else
                messages << m
              end
            end

            normalized = messages.map do |m|
              {
                role:         m[:role] || m['role'],
                content:      m[:content] || m['content'],
                name:         m[:name] || m['name'],
                tool_calls:   m[:tool_calls] || m['tool_calls'],
                tool_call_id: m[:tool_call_id] || m['tool_call_id'],
                metadata:     m[:metadata]
              }.compact
            end

            system = system_parts.compact.reject(&:empty?).join("\n\n")
            [system.empty? ? nil : system, normalized]
          end

          def normalize_input_array(input:, **)
            messages = []
            pending_tool_calls = []

            input.each do |item|
              item = symbolize(item)
              case item[:type].to_s
              when 'mcp_call'
                flush_pending_tool_calls(messages: messages, pending: pending_tool_calls)
                append_mcp_history(messages, item)
              when 'image_generation_call'
                raise Legion::LLM::Errors::InvalidRequest, 'Generated image history is not supported'
              when 'function_call'
                pending_tool_calls << {
                  id:        item[:call_id] || item[:id],
                  name:      item[:name].to_s,
                  arguments: item[:arguments].is_a?(String) ? item[:arguments] : Legion::JSON.dump(item[:arguments] || {})
                }
              when 'function_call_output'
                flush_pending_tool_calls(messages: messages, pending: pending_tool_calls)
                messages << { role: 'tool', tool_call_id: item[:call_id], content: item[:output].to_s }
              else
                role = item[:role]&.to_s

                # SSOT: an assistant `message` item that arrives while tool calls
                # are still pending is the SAME assistant turn as those calls
                # (Codex/Responses orders: function_call(s) → assistant message →
                # function_call_output(s)). Merge the text as the assistant
                # message's content and flush ONE combined assistant message
                # (content + tool_calls), so the tool results that follow stay
                # adjacent to their tool_calls. Emitting a separate assistant text
                # message here splits one turn into two and wedges narration
                # between a tool_call and its result — a malformed chat/completions
                # history that makes thinking-enabled models narrate instead of
                # calling the next tool (the "dead stop").
                if role == 'assistant' && !pending_tool_calls.empty?
                  content = canonicalize_content_parts(item[:content])
                  content = content.to_s if content && !content.is_a?(Array)
                  flush_pending_tool_calls(messages: messages, pending: pending_tool_calls, assistant_content: content)
                  next
                end

                flush_pending_tool_calls(messages: messages, pending: pending_tool_calls)
                next unless role

                role = 'system' if role == 'developer'

                if role == 'system'
                  # System items keep their RAW content — build_system_and_messages
                  # converges them through the shared extract_system_text owner
                  # (the "\n\n" join). Canonicalizing here would pre-collapse the
                  # fragments with the message-content join before the system
                  # owner ever sees them.
                  messages << { role: role, content: item[:content] }
                  next
                end

                parts = item[:content]
                if role == 'assistant' && item[:type].to_s == 'message' && parts.is_a?(Array)
                  # The SSE renderer emits annotations: [] on plain output
                  # text. It carries no citation and must match the JSON form.
                  parts = parts.map do |part|
                    next part unless part.is_a?(Hash) && (part[:type] || part['type']).to_s == 'output_text'

                    (part[:annotations] || part['annotations']) == [] ? part.except(:annotations, 'annotations') : part
                  end
                end
                content = canonicalize_content_parts(parts)
                content = content.to_s if content && !content.is_a?(Array)
                message = { role: role, content: content }.compact
                if role == 'assistant' && %w[commentary reasoning].include?(item[:phase].to_s)
                  # Keep all submitted items visible on the current request.
                  # Only exact, fully rendered progress can carry a replay ID.
                  message[:metadata] = { progress_item_id: (item[:id] if emitted_progress_item?(item: item, text: content)) }
                end
                messages << message
              end
            end
            flush_pending_tool_calls(messages: messages, pending: pending_tool_calls)
            messages
          end

          # This identifies a candidate only. The owner-scoped Rack receipt
          # must independently confirm the complete ordered set of items.
          def emitted_progress_item?(item:, text:, **)
            return false unless item[:id].is_a?(String) && text.is_a?(String)

            item == { id: item[:id], type: 'message', role: 'assistant', phase: 'commentary', status: 'completed',
                      content: [{ type: 'output_text', text: text, annotations: [] }] }
          end

          # Emit FLAT tool_call hashes ({id, name, arguments}) — Canonical::Message.from_hash
          # forwards each tool_call hash to ToolCall.from_hash, which expects
          # name and arguments at the top level. The OpenAI nested
          # {type: 'function', function: {name, arguments}} envelope produces
          # ToolCall(name: nil) — provider translators then drop the call,
          # leaving an orphan tool_result that Bedrock rejects with
          # "unexpected tool_use_id in tool_result".
          def flush_pending_tool_calls(messages:, pending:, assistant_content: nil, **)
            if pending.empty?
              # No pending calls but an assistant text turn wants flushing — emit it
              # so a trailing/standalone assistant message is never dropped.
              messages << { role: 'assistant', content: assistant_content } if assistant_content
              return
            end

            tool_calls = pending.map do |tc|
              args = tc[:arguments]
              args = safe_parse_json(args) if args.is_a?(String)
              { id: tc[:id], name: tc[:name].to_s, arguments: args || {} }
            end

            # SSOT: an assistant text item immediately followed by function_call(s)
            # is ONE assistant turn (text + tool_calls), matching the Anthropic
            # translator's single-message shape. Merge into the trailing assistant
            # text message rather than emitting a separate empty-content message.
            last = messages.last
            if last && last[:role] == 'assistant' && !last.key?(:tool_calls)
              last[:tool_calls] = tool_calls
              # Text arriving AFTER the calls (Codex order) belongs to this same turn.
              last[:content] = assistant_content if assistant_content && last[:content].to_s.empty?
            else
              # assistant_content carries text that arrived AFTER the calls in the
              # same turn — keep it ON the tool_calls message so the turn stays one
              # message and the following tool results remain adjacent.
              messages << { role: 'assistant', content: assistant_content || '', tool_calls: tool_calls }
            end
            pending.clear
          end

          # The compatibility route accepts these same Responses input items.
          public :build_system_and_messages, :normalize_input_array, :flush_pending_tool_calls

          def append_mcp_history(messages, item)
            raise Legion::LLM::Errors::InvalidRequest, 'MCP history requires a completed result or error' if item[:output].nil? && item[:error].nil?
            raise Legion::LLM::Errors::InvalidRequest, 'MCP history requires id, name, and server_label' if item[:id].to_s.empty? || item[:name].to_s.empty? || item[:server_label].to_s.empty?

            arguments = item[:arguments].is_a?(String) ? safe_parse_json(item[:arguments]) : item[:arguments]
            output = item[:output] || Legion::JSON.dump(item[:error])
            call = { id: item[:id], name: item[:name], arguments: arguments, source: :mcp,
                     status: item[:error] ? :error : :success, result: output, error: item[:error],
                     metadata: { mcp_server_label: item[:server_label] } }
            messages << { role: 'assistant', content: '', tool_calls: [call] }
            messages << { role: 'tool', tool_call_id: item[:id], name: item[:name], content: output }
          end

          def safe_parse_json(str)
            return {} if str.to_s.empty?

            Legion::JSON.load(str)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.client_translator.openai_responses.safe_parse_json')
            str
          end

          def build_tools(raw_tools)
            return nil unless raw_tools.is_a?(Array) && !raw_tools.empty?

            raw_tools.filter_map do |tool|
              t = symbolize(tool)
              fn = t[:function] || t
              fn = symbolize(fn)
              next if fn[:name].to_s.empty?

              # M5/H1: a client-declared tool carries NO source — source is
              # explicit-or-absent, never fabricated. The dispatch-side source
              # (:client) is stamped by build_tool_definitions (the OUTBOUND
              # tool-definition builder), not on the canonical request tools.
              {
                name:        fn[:name].to_s,
                description: fn[:description].to_s,
                parameters:  fn[:parameters] || {}
              }
            end
          end

          def build_params(body)
            Legion::LLM::API::ClientTranslators::SharedExtractors.generation_params(body: body)
          end

          # /v1/responses uses `reasoning: { effort: low|medium|high }`.
          # Canonical::Thinking::Config accepts {effort:, budget:} — anything
          # else raises ArgumentError downstream. The Anthropic-budget mapping
          # for cross-provider routing lives in the provider translator
          # (lex-llm-anthropic) where the budget translates to budget_tokens.
          def build_thinking(reasoning)
            return nil if reasoning.nil?

            # /v1/responses supplies ONLY the effort axis. The canonical
            # Thinking::Config carries effort as a closed enum (the
            # EFFORT_BUDGET keys); the effort→budget resolution belongs to the
            # provider edge (Config#resolved_budget), NEVER a fabricated budget
            # here. Preserve the drop-unknown-effort → nil behavior: an
            # unrecognized effort would raise at Config construction, so it is
            # dropped rather than forwarded.
            effort = reasoning.is_a?(Hash) ? (reasoning[:effort] || reasoning['effort']) : reasoning
            return nil unless Canonical::Thinking::Config::EFFORT_BUDGET.key?(effort.to_s)

            { effort: effort.to_s }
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
                                  operation: 'llm.client_translator.openai_responses.build_tool', tool_name: hash[:name])
              nil
            end
          end

          def external_refs(body, env)
            refs = {
              http_thread_id:    env['HTTP_THREAD_ID'],
              client_request_id: env['HTTP_X_CLIENT_REQUEST_ID'],
              codex_session_id:  env['HTTP_X_CODEX_SESSION_ID'],
              previous_response: body[:previous_response_id]
            }.compact
            refs.empty? ? nil : refs
          end

          # Actionable tool calls — emitted with status 'in_progress' so the
          # client knows it must execute and post the result back. Server-
          # executed (resolved) LegionIO tools are filtered out here; they
          # surface as completed non-actionable items via
          # build_output_server_tool_items below (G24).
          def build_output_tool_calls(pipeline_response)
            tools = pipeline_response.respond_to?(:tools) ? pipeline_response.tools : nil
            return [] unless tools.respond_to?(:any?) && tools.any?

            tools.filter_map do |tc|
              # G3: the envelope carries Array<Canonical::ToolCall> — member
              # reads only (the former respond_to?/Hash dual shape was the
              # split-world seam).
              name = tc.name
              args = tc.arguments
              next if name.nil?
              next unless pending_client_tool?(tool_call: tc)

              { type: 'function_call', id: "fc_#{SecureRandom.hex(12)}", call_id: tc.id,
                name: name.to_s, arguments: args_as_json_string(args), status: 'completed' }
            end
          end

          # Server executions remain visible in ordinary assistant content;
          # function_call is reserved for tools the client must execute.
          def build_output_server_tool_items(pipeline_response)
            tools = pipeline_response.respond_to?(:tools) ? pipeline_response.tools : nil
            return [] unless tools.respond_to?(:any?) && tools.any?

            tools.flat_map do |tc|
              next [] unless server_tool_resolved?(tc)
              if tc.metadata[:mcp_server_label]
                next [mcp_item(id: tc.id, name: tc.name, arguments: tc.arguments, server_label: tc.metadata[:mcp_server_label],
                               result: tc.result, error: tc.error)]
              end

              [
                {
                  type: 'message', id: "msg_#{SecureRandom.hex(12)}", role: 'assistant', status: 'completed',
                  content: [{ type: 'output_text', text: server_tool_exchange_text(tool_call: tc), annotations: [] }]
                }
              ]
            end
          end

          # The canonical ToolCall.source is the closed dispatch-type enum —
          # a server-executed (G24) tool is registry/special/extension/mcp
          # with a populated result.
          def server_tool_resolved?(tool_call)
            source = tool_call.source
            return false if source.nil?
            return false unless %i[special registry extension mcp].include?(source.to_sym)

            !tool_call.result.nil? || !tool_call.error.nil? || tool_call.success? || tool_call.error?
          end

          # Surface provider thinking as a Responses-API reasoning item. Codex
          # (and the legionio-e2e reasoning gate) consume reasoning as a
          # `message` output item tagged `phase: "reasoning"` whose content
          # carries `output_text` blocks — NOT a `type: "thinking"` item, which
          # the client silently drops. Keep both shapes' text identical so the
          # canonical debug surface and the client surface agree.
          def build_output_reasoning(pipeline_response)
            thinking = pipeline_response.respond_to?(:thinking) ? pipeline_response.thinking : nil
            text = extract_thinking_text(thinking)
            return [] if text.empty?

            [{
              type:    'message',
              id:      "msg_#{SecureRandom.hex(12)}",
              role:    'assistant',
              phase:   'reasoning',
              content: [{ type: 'output_text', text: text }],
              status:  'completed'
            }]
          end
        end
      end
    end
  end
end
