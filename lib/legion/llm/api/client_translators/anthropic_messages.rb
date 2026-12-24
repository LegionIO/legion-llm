# frozen_string_literal: true

require 'digest/sha2'
require 'securerandom'
require 'legion/logging/helper'
require 'legion/extensions/llm'
require 'legion/llm/types'
require 'legion/llm/inference/request'
require 'legion/llm/api/client_translators/shared_extractors'

module Legion
  module LLM
    module API
      module ClientTranslators
        # Anthropic /v1/messages client translator.
        #
        # Per Phase 5 (P5):
        #   - parse_request(body, env) -> Canonical::Request
        #   - format_response(canonical) -> Hash (Anthropic Messages shape)
        #   - format_error(error, status_code:, type:) -> Hash
        #   - events_emitter(out, request_id:, model:, conv_id:) -> Events
        #     emitter for StreamAssembler (Anthropic SSE event names).
        #
        # Absorbs the logic of api/translators/anthropic_request.rb and
        # api/translators/anthropic_response.rb (now deleted in P6).
        class AnthropicMessages
          extend Legion::Logging::Helper
          include Legion::Logging::Helper
          include SharedExtractors

          Canonical = Legion::Extensions::Llm::Canonical

          # N8: a provider :error stop is an error state, not a clean
          # completion — it renders as 'error', never 'end_turn'.
          STOP_REASON_MAP = {
            end_turn:       'end_turn',
            tool_use:       'tool_use',
            max_tokens:     'max_tokens',
            stop_sequence:  'stop_sequence',
            content_filter: 'content_filter',
            error:          'error',
            pause_turn:     'pause_turn'
          }.freeze

          # G24 — declares which execution-proxy contract shape this translator
          # surfaces. Consumed by the lex-llm conformance shared examples.
          def g24_format
            :claude_messages
          end

          # Parse an Anthropic Messages API body + Rack env into a
          # Canonical::Request. R9: conversation_id is the Legion-internal id;
          # external refs (HTTP_THREAD_ID, claude session ids, body
          # conversation_id) are persisted in metadata[:external_refs].
          def parse_request(body, env = {})
            log.debug('[llm][client_translator][anthropic] action=parse_request')
            body = symbolize(body)

            messages = extract_messages(body[:messages] || [])
            system = extract_system_text(body[:system])
            tools = extract_tools(body[:tools])
            params = extract_params(body)
            thinking = extract_thinking(body[:thinking])
            tool_choice = extract_tool_choice(body[:tool_choice])
            external_refs = extract_external_refs(body, env)

            Canonical::Request.build(
              id:              env['HTTP_X_CLIENT_REQUEST_ID'] || "msg_#{SecureRandom.hex(12)}",
              messages:        messages,
              system:          system,
              tools:           tools,
              tool_choice:     tool_choice,
              params:          params,
              thinking:        thinking,
              stream:          body[:stream] == true,
              conversation_id: self.class.conversation_id(body: body, env: env) || "conv_#{SecureRandom.hex(8)}",
              caller:          nil,
              routing:         legion_routing_from_env(env),
              metadata:        {
                client_model:      body[:model],
                routing_headers:   Legion::LLM::API::ClientTranslators::SharedExtractors.routing_headers(env: env),
                anthropic_version: body[:anthropic_version],
                history_mode:      :replay,
                tier:              env['HTTP_X_LEGION_TIER'],
                routing_explicit:  legion_routing_explicit_from_env(env),
                external_refs:     external_refs
              }.compact
            )
          end

          def self.conversation_id(body:, env:, **)
            env['HTTP_X_LEGION_CONVERSATION_ID'] || body[:conversation_id] || env['HTTP_THREAD_ID'] || env['HTTP_X_CLAUDE_CODE_SESSION_ID']
          end

          # Both Messages routes accept a completed call and its typed result.
          # Neither block can become a pending request to execute a tool.
          def self.completed_server_messages(content:, **)
            pending = {}
            messages = []
            content.each do |raw|
              next unless raw.is_a?(Hash)

              block = raw.transform_keys(&:to_sym)
              id = block[:id]
              case block[:type].to_s
              when 'server_tool_use'
                return [] unless id.is_a?(String) && !id.empty? && !pending.key?(id) && block[:input].is_a?(Hash)
                return [] unless block[:name].is_a?(String) && !block[:name].empty?

                pending[id] = block
              when 'server_tool_result'
                action = pending.delete(id)
                parts = block[:content]
                return [] unless action && parts.is_a?(Array) && parts.one? && parts.first.is_a?(Hash)

                row = parts.first.transform_keys(&:to_sym)
                return [] unless row[:type].to_s == 'text' && row[:text].is_a?(String)

                call = { id: id, name: action[:name], arguments: action[:input], source: :mcp,
                         status: block[:is_error] ? :error : :success, result: row[:text] }
                messages << { role: :assistant, content: '', tool_calls: [call] }
                messages << { role: :tool, tool_call_id: id, name: action[:name], content: row[:text] }
              end
            end
            pending.empty? ? messages : []
          end

          # Build an Inference::Request from a parsed Canonical::Request +
          # the raw env (the executor still consumes Inference::Request as of
          # P4a; this is the Phase-5 bridge).
          def build_inference_request(canonical_request, request_id:, server_caller:, modality: nil, origin: {}, **)
            tool_defs = build_tool_definitions(canonical_request.tools)

            extra = {}
            tier = canonical_request.metadata[:tier]
            extra[:tier] = Legion::LLM::API::ClientTranslators::SharedExtractors.tier_hint(value: tier) unless tier.nil?
            routing_explicit = canonical_request.metadata[:routing_explicit]
            extra[:routing_explicit] = routing_explicit if routing_explicit

            # N x N law: the executor receives canonical messages end-to-end.
            # No canonical-to-hash de-canonicalization (the former
            # inference_messages bridge is deleted).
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
              # (or nil) — the Anthropic dialect is re-shaped by the PROVIDER
              # translator at the provider edge, never in the pipeline.
              thinking:        canonical_request.thinking,
              cache:           { strategy: :default, cacheable: true },
              extra:           extra,
              metadata:        canonical_request.metadata.except(:human_turn, :routing_headers).merge(origin)
            }

            apply_canonical_params_to_inference(request_kwargs, canonical_request.params,
                                                canonical_metadata: canonical_request.metadata)

            Legion::LLM::Inference::Request.build(**request_kwargs)
          end

          # Non-streaming response formatting — pipeline_response is an
          # Inference::Response (the executor's envelope; carries the
          # provider-boundary canonical shape inside).
          def format_response(pipeline_response, model:, request_id:)
            content = build_content(pipeline_response)
            tokens = pipeline_response.respond_to?(:tokens) ? pipeline_response.tokens : nil
            routing = pipeline_response.respond_to?(:routing) ? pipeline_response.routing || {} : {}
            resolved_model = (routing[:model] || routing['model'] || model).to_s

            {
              id:            request_id,
              type:          'message',
              role:          'assistant',
              content:       content,
              model:         resolved_model,
              stop_reason:   format_stop_reason(pipeline_response),
              stop_sequence: nil,
              usage:         {
                input_tokens:  token_value(tokens, :input, :input_tokens) || 0,
                output_tokens: token_value(tokens, :output, :output_tokens) || 0
              }
            }
          end

          # Both Messages routes project completed executions before the final
          # assistant response and preserve the order of pending handoffs.
          def format_content(tool_calls:, text:, thinking: nil, **)
            blocks = []
            completed, pending = tool_calls.partition { |tc| tc[:server_tool] && !tc[:result].nil? }
            completed.each do |tc|
              blocks << tool_use_block(call: tc)
              result_block = { type: 'server_tool_result', id: tc[:id], content: [{ type: 'text', text: serialize_result(tc[:result]) }] }
              result_block[:is_error] = true if tc[:error]
              blocks << result_block
            end

            blocks << thinking if thinking
            blocks << { type: 'text', text: text } unless text.empty? && !tool_calls.empty?
            pending.each { |tc| blocks << tool_use_block(call: tc) }
            blocks
          end

          def format_error(error, status_code: 500, type: 'api_error')
            [status_code, { type: 'error', error: { type: type, message: error.respond_to?(:message) ? error.message : error.to_s } }]
          end

          # Emitter implementing the StreamAssembler emitter contract for the
          # Anthropic SSE format (event: name + data: payload).
          def events_emitter(out, request_id:, model:, conv_id: nil)
            Events.new(out: out, request_id: request_id, model: model.to_s, conv_id: conv_id)
          end

          # SSE emitter for Anthropic Messages API.
          class Events
            include Legion::Logging::Helper

            attr_reader :request_id, :completed_response_id

            def initialize(out:, request_id:, model:, conv_id: nil)
              @out = out
              @request_id = request_id
              @model = model
              @conv_id = conv_id
              @next_block = 0
              @wire_index = 0
              @waiting_blocks = {}
            end

            def on_start(model:, request_id:, input_tokens:)
              emit('message_start', {
                     type:    'message_start',
                     message: {
                       id:            @request_id || request_id,
                       type:          'message',
                       role:          'assistant',
                       content:       [],
                       model:         model.to_s,
                       stop_reason:   nil,
                       stop_sequence: nil,
                       usage:         { input_tokens: input_tokens.to_i, output_tokens: 0 }
                     }
                   })
            end

            def on_text_open(block_index:)
              emit('content_block_start', {
                     type:          'content_block_start',
                     index:         block_index,
                     content_block: { type: 'text', text: '' }
                   })
              emit('ping', { type: 'ping' })
            end

            def on_text_delta(block_index:, text:)
              emit('content_block_delta', {
                     type:  'content_block_delta',
                     index: block_index,
                     delta: { type: 'text_delta', text: text }
                   })
              @progress_digest&.update(text)
            end

            def on_text_close(block_index:)
              emit('content_block_stop', { type: 'content_block_stop', index: block_index })
            end

            def on_thinking_open(block_index:)
              emit('content_block_start', {
                     type:          'content_block_start',
                     index:         block_index,
                     content_block: { type: 'thinking', thinking: '', signature: '' }
                   })
            end

            def on_thinking_delta(block_index:, text:, signature:)
              _ = signature
              # A signature is a block snapshot. Emit it exactly once on close.
              return if text.to_s.empty?

              emit('content_block_delta', {
                     type:  'content_block_delta',
                     index: block_index,
                     delta: { type: 'thinking_delta', thinking: text }
                   })
            end

            def on_thinking_close(block_index:, signature:)
              unless signature.to_s.empty?
                emit('content_block_delta', {
                       type:  'content_block_delta',
                       index: block_index,
                       delta: { type: 'signature_delta', signature: signature }
                     })
              end
              emit('content_block_stop', { type: 'content_block_stop', index: block_index })
            end

            def on_tool_call_open(block_index:, tool_call:, server_tool:)
              emit('content_block_start', {
                     type:          'content_block_start',
                     index:         block_index,
                     content_block: {
                       type:  server_tool ? 'server_tool_use' : 'tool_use',
                       id:    tool_call[:id] || (server_tool ? "srvtoolu_#{SecureRandom.hex(12)}" : "toolu_#{SecureRandom.hex(12)}"),
                       name:  tool_call[:name],
                       input: {}
                     }
                   })
            end

            def on_tool_call_delta(block_index:, partial_arguments_json:)
              emit('content_block_delta', {
                     type:  'content_block_delta',
                     index: block_index,
                     delta: { type: 'input_json_delta', partial_json: partial_arguments_json }
                   })
            end

            def on_tool_call_close(block_index:)
              emit('content_block_stop', { type: 'content_block_stop', index: block_index })
            end

            def on_tool_call_abort(block_index:, reason:)
              _ = reason
              # The client cannot retract an opened tool. Discard a waiting
              # block silently, but terminate a published partial call.
              @waiting_blocks.delete(block_index)
              incomplete_tool_error if @open_tool_index == block_index
            end

            def progress_digest(**)
              @progress_digest&.hexdigest
            end

            def on_tool_progress(block_index:, chunk:, **)
              # Messages replays plain status blocks together with the answer.
              # Start from the existing preamble and retain only its digest.
              @progress_digest ||= Digest::SHA256.new.update(block_given? ? yield : '')
              on_text_open(block_index: block_index)
              on_text_delta(block_index: block_index, text: chunk.delta)
              on_text_close(block_index: block_index)
            end

            def on_server_tool_result(block_index:, tool_call_id:, result_text:, error: nil)
              content_block = { type: 'server_tool_result', id: tool_call_id,
                                content: [{ type: 'text', text: result_text }] }
              content_block[:is_error] = true if error
              emit('content_block_start', {
                     type:          'content_block_start',
                     index:         block_index,
                     content_block: content_block
                   })
              emit('content_block_stop', { type: 'content_block_stop', index: block_index })
            end

            def on_keep_alive
              emit('ping', { type: 'ping' })
            end

            def on_message_delta(stop_reason:, output_tokens:)
              return if @failed
              return incomplete_tool_error if @open_tool_index

              # A discarded tool can leave a gap. Only completed waiting
              # blocks may become visible in this terminal flush.
              @waiting_blocks.keys.sort.each do |index|
                next unless @waiting_blocks[index].last[:type] == 'content_block_stop'

                write_waiting_block(index: index)
              end
              @waiting_blocks.clear
              # N8/M7: an absent or unmapped stop state renders as 'error',
              # never a fabricated 'end_turn' — the client must be able to
              # tell a provider-declared completion from a stop the daemon
              # did not observe (matches the sync edge policy).
              emit('message_delta', {
                     type:  'message_delta',
                     delta: { stop_reason: STOP_REASON_MAP[stop_reason] || 'error', stop_sequence: nil },
                     usage: { output_tokens: output_tokens.to_i }
                   })
            end

            def on_done(stop_reason:, usage:, model:)
              _ = usage
              _ = model
              return if @failed

              emit('message_stop', { type: 'message_stop' })
              @completed_response_id = @request_id if %i[end_turn stop_sequence].include?(stop_reason)
            end

            def on_error(message:, type:, status_code:)
              _ = status_code
              return if @failed

              @failed = true
              @waiting_blocks.clear
              write_event('error', { type: 'error', error: { type: type, message: message } })
            end

            private

            def incomplete_tool_error
              on_error(message: 'The request could not be completed.', type: 'api_error', status_code: 500)
            end

            # Late tool ownership and final thinking signatures can hold an
            # earlier block open. Only defer subsequent blocks, never pings.
            def emit(event_name, payload)
              return if @failed
              return write_event(event_name, payload) unless payload.key?(:index)

              index = payload.fetch(:index)
              if index > @next_block
                (@waiting_blocks[index] ||= []) << payload
                return
              end

              write_block(payload)
              return unless event_name == 'content_block_stop'

              @waiting_blocks.size.times do
                break unless @waiting_blocks.key?(@next_block)

                write_waiting_block(index: @next_block)
              end
            end

            def write_waiting_block(index:, **)
              @waiting_blocks.delete(index).each { |payload| write_block(payload) }
            end

            def write_block(payload)
              write_event(payload.fetch(:type), payload.merge(index: @wire_index))
              @open_tool_index = payload.fetch(:index) if payload[:type] == 'content_block_start' && %w[tool_use server_tool_use].include?(payload.dig(:content_block, :type))
              return unless payload[:type] == 'content_block_stop'

              @open_tool_index = nil
              @next_block = payload.fetch(:index) + 1
              @wire_index += 1
            end

            def write_event(event_name, payload)
              @out << "event: #{event_name}\ndata: #{Legion::JSON.dump(payload)}\n\n"
            end
          end

          # Per the spec equivalence invariant (G21): /v1/messages and
          # /v1/responses with semantically equivalent payloads must parse to
          # canonically equal Canonical::Request structs.
          def format_chunk(canonical_chunk)
            return nil if canonical_chunk.nil?

            case canonical_chunk.type
            when :text_delta, :tool_progress
              {
                type:  'content_block_delta',
                index: canonical_chunk.block_index || 0,
                delta: { type: 'text_delta', text: canonical_chunk.delta.to_s }
              }
            when :thinking_delta
              {
                type:  'content_block_delta',
                index: canonical_chunk.block_index || 0,
                delta: { type: 'thinking_delta', thinking: canonical_chunk.delta.to_s }
              }
            when :tool_call_delta
              format_tool_call_delta_chunk(canonical_chunk)
            when :done
              { type: 'message_stop' }
            end
          end

          # G24 — when the canonical chunk carries a server-executed tool
          # (registry/special/extension/mcp source) the streaming surface is
          # `content_block_start` with `server_tool_use` rather than
          # `input_json_delta`. The accompanying server_tool_result emits as
          # a sibling block on close (handled by the StreamAssembler which
          # owns block-index bookkeeping). This single-chunk shape just
          # surfaces the call shape so consumers can preview names/args
          # without buffering through the assembler.
          def format_tool_call_delta_chunk(canonical_chunk)
            tc = canonical_chunk.tool_call
            args = tool_fragment_field(tc, :arguments) || {}
            block_index = canonical_chunk.block_index || 0

            if server_tool_chunk?(tc)
              {
                type:          'content_block_start',
                index:         block_index,
                content_block: {
                  type:  'server_tool_use',
                  id:    tool_fragment_field(tc, :id),
                  name:  tool_fragment_field(tc, :name).to_s,
                  input: args_as_object(args)
                }
              }
            else
              {
                type:  'content_block_delta',
                index: block_index,
                # Anthropic streaming partial_json is a String fragment that
                # accumulates into a JSON object — wire-spec is string here,
                # the assembled object is what input becomes when the block
                # closes. args_as_json_string is the right helper.
                delta: { type: 'input_json_delta', partial_json: args_as_json_string(args) }
              }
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

          private

          def emit(event_name, payload)
            "event: #{event_name}\ndata: #{Legion::JSON.dump(payload)}\n\n"
          end

          def symbolize(body)
            return {} if body.nil?
            return body.transform_keys(&:to_sym) if body.respond_to?(:transform_keys)

            body
          end

          def extract_external_refs(body, env)
            refs = {
              body_conversation_id: body[:conversation_id],
              http_thread_id:       env['HTTP_THREAD_ID'],
              claude_session_id:    env['HTTP_X_CLAUDE_CODE_SESSION_ID'],
              client_request_id:    env['HTTP_X_CLIENT_REQUEST_ID']
            }.compact
            refs.empty? ? nil : refs
          end

          # Anthropic content blocks (assistant/user) map to canonical messages
          # one-to-one for assistant; user messages with tool_result blocks
          # split at tool-result boundaries. Canonical messages remain typed
          # through the inference request.
          def extract_messages(raw_messages)
            raw_messages.flat_map { |m| normalize_message(m) }
          end

          def normalize_message(msg)
            msg = symbolize(msg)
            role = msg[:role].to_sym
            content = msg[:content]

            case role
            when :assistant
              normalize_assistant_message(content)
            when :user
              normalize_user_message(content: content)
            else
              [{ role: role, content: extract_text_content(content) }]
            end
          end

          def normalize_assistant_message(content)
            return [{ role: :assistant, content: content }] if content.is_a?(String)
            return [{ role: :assistant, content: content.to_s }] unless content.is_a?(Array)

            text_parts = []
            tool_calls = []

            content.each do |block|
              bs = symbolize(block)
              type = bs[:type].to_s
              case type
              when 'text'
                text_parts << canonical_content_block(bs)
              when 'tool_use'
                tool_calls << { id: bs[:id], name: bs[:name], arguments: bs[:input] || {} }
              when 'thinking', 'redacted_thinking', 'server_tool_use', 'server_tool_result'
                # Completed server exchanges are accounted for separately.
                next
              else
                raise Legion::LLM::Errors::InvalidRequest, "Unsupported assistant content block type: #{type}"
              end
            end

            msg = { role: :assistant, content: canonical_message_content(parts: text_parts) }
            msg[:tool_calls] = tool_calls if tool_calls.any?
            self.class.completed_server_messages(content: content) << msg
          end

          def normalize_user_message(content:, **)
            return [{ role: :user, content: content }] if content.is_a?(String)
            return [{ role: :user, content: content.to_s }] unless content.is_a?(Array)

            messages = []
            parts = []

            content.each do |block|
              bs = symbolize(block)
              if bs[:type].to_s == 'tool_result'
                messages << { role: :user, content: canonical_message_content(parts: parts) } unless parts.empty?
                parts = []
                result_content = bs[:content]
                result_content = if result_content.is_a?(Array)
                                   canonical_message_content(parts: result_content.map { |part| anthropic_content_block(part: symbolize(part)) })
                                 else
                                   result_content.to_s
                                 end
                messages << { role: :tool, tool_call_id: bs[:tool_use_id], content: result_content }
              else
                parts << anthropic_content_block(part: bs)
              end
            end

            messages << { role: :user, content: canonical_message_content(parts: parts) } unless parts.empty?
            messages.empty? ? [{ role: :user, content: '' }] : messages
          end

          # Both registrations split mixed user/tool-result items at the same boundaries.
          public :normalize_user_message

          # Both user images and tool-result images use the same source envelope.
          def anthropic_content_block(part:)
            return canonical_content_block(part) unless part[:type].to_s == 'image'

            source = part[:source]
            raise Legion::LLM::Errors::InvalidRequest, 'Image source must be an object' unless source.is_a?(Hash)

            source = symbolize(source)
            raise Legion::LLM::Errors::InvalidRequest, 'Image file sources are not supported' if source[:type].to_s == 'file' || source.key?(:file_id) || part.key?(:file_id)

            source_type = source[:type].to_s.to_sym
            data = source_type == :url ? source[:url] : source[:data]
            image_source_block(source_type: source_type, data: data, media_type: source[:media_type])
              .merge(cache_control: part[:cache_control]).compact
          end

          def extract_text_content(content)
            return content if content.is_a?(String)
            return content.to_s unless content.is_a?(Array)

            content.filter_map do |block|
              bs = symbolize(block)
              bs[:text].to_s if bs[:type].to_s == 'text'
            end.join
          end

          # Anthropic tool definitions use `input_schema`; canonicalize to
          # parameters: at the canonical layer.
          def extract_tools(raw)
            return nil unless raw.is_a?(Array) && !raw.empty?

            raw.map do |t|
              ts = symbolize(t)
              # M5/H1: a client-declared tool carries NO source — source is
              # explicit-or-absent, never fabricated. The dispatch-side source
              # (:client) is stamped by build_tool_definitions (the OUTBOUND
              # tool-definition builder), not on the canonical request tools.
              {
                name:        ts[:name].to_s,
                description: ts[:description].to_s,
                parameters:  ts[:input_schema] || ts[:parameters] || {}
              }
            end
          end

          def extract_params(body)
            Legion::LLM::API::ClientTranslators::SharedExtractors.generation_params(body: body)
          end

          # Map an Anthropic-style thinking block ({type:, budget_tokens:}) to
          # the canonical {effort:, budget:} kwargs that
          # Canonical::Thinking::Config.new accepts. Anthropic doesn't carry an
          # effort spelling — only a budget — so effort stays nil.
          def extract_thinking(thinking)
            return nil if thinking.nil?

            if thinking.is_a?(Hash)
              h = thinking.transform_keys(&:to_sym)
              return nil if h[:type].to_s == 'disabled'

              budget = h[:budget] || h[:budget_tokens]
              effort = h[:effort]
              return nil if budget.nil? && effort.nil?

              { effort: effort, budget: budget }.compact
            else
              # Bare (non-Hash) flag: the dialect's formal spelling is the
              # {type:, budget_tokens:} block. A bare value maps only when it
              # is itself a closed-enum effort (the M4 EFFORT_BUDGET keys) —
              # honored 1:1. Anything else (true, 'enabled', 'on', ...)
              # expresses neither effort nor budget and this dialect documents
              # no default — the config drops out, same treatment as
              # {type: 'enabled'} with no budget above. Never fabricate.
              value = thinking.is_a?(Symbol) ? thinking.to_s : thinking
              return nil unless value.is_a?(String)

              normalized = value.downcase
              return { effort: normalized } if Canonical::Thinking::Config::EFFORT_BUDGET.key?(normalized)

              nil
            end
          end

          def build_tool_definitions(canonical_tools)
            return [] if canonical_tools.nil? || canonical_tools.empty?

            canonical_tools.values.filter_map do |t|
              hash = t.respond_to?(:to_h) ? t.to_h : t
              next if hash[:name].to_s.empty?

              Legion::LLM::Types::ToolDefinition.build(
                name:        hash[:name].to_s,
                description: (hash[:description] || '').to_s,
                parameters:  hash[:parameters] || {},
                source:      { type: :client, executable: false, raw_name: hash[:name].to_s }
              )
            rescue StandardError => e
              handle_exception(e, level: :warn, handled: true,
                                  operation: 'llm.client_translator.anthropic.build_tool', tool_name: hash[:name])
              nil
            end
          end

          def build_content(pipeline_response)
            tool_calls = extract_tool_calls(pipeline_response)
            msg = pipeline_response.respond_to?(:message) ? pipeline_response.message : nil
            format_content(tool_calls: tool_calls, thinking: thinking_content_block(pipeline_response), text: extract_content_text(msg))
          end

          def tool_use_block(call:, **)
            # Anthropic input is always a JSON object, including degraded output.
            { type: call[:server_tool] ? 'server_tool_use' : 'tool_use', id: call[:id], name: call[:name], input: args_as_object(call[:arguments]) }
          end

          # G3: the envelope carries the provider's Canonical::Thinking —
          # member reads only (the former Hash-OR-member dual shape was the
          # split-world seam).
          def thinking_content_block(pipeline_response)
            thinking = pipeline_response.respond_to?(:thinking) ? pipeline_response.thinking : nil
            return nil if thinking.nil?

            content = thinking.content.to_s
            signature = thinking.signature.to_s

            return nil if content.empty? && signature.empty?

            block = { type: 'thinking', thinking: content }
            block[:signature] = signature unless signature.empty?
            block
          end

          # G3: the envelope carries Array<Canonical::ToolCall> — member
          # reads only (the former respond_to?/Hash dual shape was the
          # split-world seam).
          def extract_tool_calls(pipeline_response)
            tools = pipeline_response.respond_to?(:tools) ? pipeline_response.tools : nil
            return [] if tools.nil?

            Array(tools).filter_map do |tc|
              next if tc.source == :client && (tc.success? || tc.error? || !tc.result.nil? || !tc.error.nil?)

              {
                id:          tc.id,
                name:        tc.name,
                arguments:   tc.arguments,
                result:      tc.result.nil? ? tc.error : tc.result,
                error:       tc.error || tc.error?,
                server_tool: server_tool_source?(tc.source)
              }
            end
          end

          # The canonical ToolCall.source is the closed dispatch-type enum —
          # server-executed tools are the registry/special/extension/mcp set
          # (G24).
          def server_tool_source?(source)
            return false if source.nil?

            %i[special registry extension mcp].include?(source.to_sym)
          end

          def format_stop_reason(pipeline_response)
            tool_calls = extract_tool_calls(pipeline_response)

            pending_legionio = tool_calls.select { |tc| tc[:server_tool] && tc[:result].nil? }
            return 'pause_turn' if pending_legionio.any?
            return 'tool_use' if tool_calls.any? { |tc| !tc[:server_tool] && tc[:result].nil? }

            stop = pipeline_response.respond_to?(:stop) ? pipeline_response.stop : nil
            # The envelope's stop member is the { reason: } Hash — one shape
            # (G3).
            reason = stop.is_a?(Hash) ? (stop[:reason] || stop['reason']) : nil
            # N8/M7: only known completion states render as completions.
            # :error stays an error, and an absent or unmapped stop state
            # surfaces as 'error' — the client must be able to tell a
            # provider-declared end_turn from a stop the daemon did not
            # observe. Never fabricate :end_turn. (The legacy :stop dialect
            # value is not in the canonical stop vocabulary — it falls
            # through to the error surface like any unmapped state.)
            case reason&.to_sym
            when :end_turn
              'end_turn'
            when :stop_sequence
              'stop_sequence'
            when :tool_use
              'tool_use'
            when :max_tokens
              'max_tokens'
            when :content_filter
              'content_filter'
            when :pause_turn
              'pause_turn'
            else
              'error'
            end
          end

          def serialize_result(result)
            return result if result.is_a?(String)

            Legion::JSON.dump(result)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.client_translator.anthropic.serialize_result')
            result.to_s
          end
        end
      end
    end
  end
end
