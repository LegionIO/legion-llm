# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/llm/taxonomies'
require 'legion/extensions/llm/responses/tool_arguments'
require 'legion/llm/api/client_translators/shared_extractors'

module Legion
  module LLM
    module API
      # Single SSE state machine for client-format streaming.
      #
      # Per design 2026-06-09 R5/G6:
      #   - block index bookkeeping (one place, not per-route)
      #   - thinking-before-text ordering
      #   - fallback text emission (when provider returned no chunks)
      #   - server tool result emission (LegionIO tools execute server-side and
      #     emit their result inline)
      #   - push raises StreamClosed after client disconnect — caller treats as
      #     cancellation per G10
      #   - finalize no-ops when closed
      #   - provider-error mid-stream emits client-format error event after
      #     failover ladder is exhausted (G6)
      #   - failover phase points: before-first-byte / mid-text / mid-thinking /
      #     mid-tool-call (the assembler tracks the current phase so the
      #     escalation chain knows what to replay)
      #
      # Chunk shape: the assembler consumes Canonical::Chunk only (the
      # provider boundary yields canonical chunks; G3/L2 removed the legacy
      # StreamChunk bridge). The ChunkAdapter projects canonical chunks to a
      # tiny internal struct so the state machine has one shape to reason
      # about.
      class StreamAssembler
        extend Legion::Logging::Helper
        include Legion::Logging::Helper
        include Legion::LLM::API::ClientTranslators::SharedExtractors

        class StreamClosed < StandardError; end

        # The replay buffer spans provider rounds. Track this round's byte
        # count without retaining a second copy of the answer.
        class DeliveryEvidence
          include Legion::Logging::Helper
          include Legion::LLM::API::ClientTranslators::SharedExtractors

          def initialize(&submission)
            @submission = submission
          end

          def start_round!(**)
            @visible = false
            @bytes = 0
            @terminal = nil
            @tool_round = false
          end

          def fail!(**)
            @failed = true
          end

          def record!(chunk:, text:, **)
            # Flat API streams receive the submitted attempt number instead
            # of the assembler's round callback. Do not credit prior narration.
            number = @submission&.call
            if number && number != @seen_submission
              @seen_submission = number
              start_round!
            end
            if text.is_a?(String)
              @bytes = @bytes.to_i + text.bytesize
              @visible = true if text.match?(/\S/)
            end
            return unless chunk.is_a?(Legion::Extensions::Llm::Canonical::Chunk)

            reason = chunk.stop_reason
            fail! if chunk.error? || ((chunk.done? || reason) && !%i[end_turn stop_sequence tool_use pause_turn].include?(reason))
            if chunk.tool_call_delta? || %i[tool_use pause_turn].include?(reason)
              start_round!
              @tool_round = true
            elsif reason
              fail! if @terminal && reason != @terminal
              @terminal = reason
            end
          end

          # A provider can batch the tail of its answer into the final envelope.
          # Only a matching terminal and an exact prefix authorize more bytes.
          def missing_text(answer:, emitted:, reason:, after_tool:, **)
            return if @failed || !%i[end_turn stop_sequence].include?(reason)

            count = @bytes.to_i
            prefix = count.zero? ? '' : emitted.byteslice(-count, count)
            if @tool_round || !answer&.valid_encoding? || !prefix || !answer.start_with?(prefix) || (@terminal && @terminal != reason)
              fail!
              return
            end
            return if count == answer.bytesize

            unless after_tool && @terminal == reason
              fail!
              return
            end
            answer.byteslice(count..)
          end

          # Only the flat HTTP routes also accept pre-canonical string deltas.
          def text_delta(chunk:, **)
            text = case chunk
                   when Legion::Extensions::Llm::Canonical::Chunk
                     chunk.text_delta? ? Legion::LLM::API::StreamAssembler::ChunkAdapter.delta_text(chunk.delta) : ''
                   when String then chunk
                   else chunk.respond_to?(:content) ? chunk.content.to_s : ''
                   end
            record!(chunk: chunk, text: text)
            text
          end

          def reply_rendered?(response:, emitted:, **)
            reason = response.stop&.dig(:reason)
            return false unless completed?(reason: reason) && !@tool_round
            return false if @terminal && @terminal.to_s != reason.to_s
            return false if @submission && @submission.call != @seen_submission

            message = response.message
            return false unless message.is_a?(Hash) && message[:role].to_s == 'assistant'

            answer = extract_content_text(message)
            answer.bytesize == @bytes && emitted.byteslice(-@bytes, @bytes) == answer
          end

          def completed?(reason:, **)
            @visible == true && !@failed && %w[end_turn stop_sequence stop].include?(reason.to_s)
          end
        end

        # Emitter contract — every client format implements:
        #   on_start(model:, request_id:, input_tokens:)
        #   on_text_open(block_index:)                   — content_block_start text
        #   on_text_delta(block_index:, text:)
        #   on_text_close(block_index:)
        #   on_thinking_open(block_index:)
        #   on_thinking_delta(block_index:, text:, signature:)
        #   on_thinking_close(block_index:, signature:)
        #   on_tool_call_open(block_index:, tool_call:, server_tool:)
        #   on_tool_call_delta(block_index:, partial_arguments_json:)
        #   on_tool_call_close(block_index:)
        #   on_tool_progress(block_index:, chunk:)
        #   on_server_tool_result(block_index:, tool_call_id:, result_text:)
        #   on_keep_alive
        #   on_message_delta(stop_reason:, output_tokens:)
        #   on_done(stop_reason:, usage:, model:)
        #   on_error(message:, type:, status_code:)
        #
        # Emitters write to the response stream directly; they don't return
        # values. The assembler catches IOError/EPIPE and flips into closed
        # state.
        attr_reader :phase

        # Phases per G6 — failover ladder branches on this.
        PHASES = %i[
          before_first_byte
          mid_text
          mid_thinking
          mid_tool_call
          finished
        ].freeze

        # H-I / sonnet G6 / D-K: initial_lane required so the assembler always has a lane on hand.
        # Passing initial_lane: nil raises ArgumentError.
        def initialize(emitter:, request_id:, model:, input_tokens: 0,
                       emit_thinking_blocks: nil, tool_call_buffering: nil,
                       keep_alive_interval_ms: nil, initial_lane: nil, source_request_id: nil, **)
          raise ArgumentError, 'initial_lane: must be a non-nil lane Hash' if initial_lane.nil?

          @emitter = emitter
          @request_id = request_id
          # A public reply ID can differ from its incoming request ID.
          @source_request_id = source_request_id || request_id
          @model = model.to_s
          @input_tokens = input_tokens.to_i

          # G30 / D-F: failover tracking for debug trailers. @current_lane tracks the
          # active dispatch lane; @failover_chain records lane IDs for the x-legion-failover-*
          # debug trailers emitted at finalize time. NO custom SSE event (N×N invariant 5).
          @current_lane = initial_lane
          @failover_chain = [initial_lane.is_a?(Hash) ? initial_lane[:id] : initial_lane.to_s]

          settings = Legion::Settings[:llm][:streaming] || {}
          @emit_thinking_blocks = if emit_thinking_blocks.nil?
                                    settings[:emit_thinking_blocks] == true
                                  else
                                    emit_thinking_blocks
                                  end
          @tool_call_buffering = (tool_call_buffering || Legion::Settings[:llm][:streaming][:tool_call_buffering]).to_sym
          @keep_alive_interval_ms = (keep_alive_interval_ms || Legion::Settings[:llm][:streaming][:keep_alive_interval_ms]).to_i

          @phase = :before_first_byte
          @closed = false
          @delivery_evidence = DeliveryEvidence.new
          @started = false
          @next_block_index = 0
          @text_block_index = nil
          @thinking_block_index = nil
          @text_block_open = false
          @thinking_block_open = false
          @thinking_block_closed = false
          @full_text = +''
          @full_thinking = +''
          @full_thinking_signature = nil
          @open_tool_calls = {} # tool_call_id => { block_index:, name:, server_tool:, last_args_str: }
          @completed_server_calls = {}.compare_by_identity
          @tool_call_ids_by_index = {}
          @latest_tool_call_id = nil
          @last_keep_alive_at = nil
        end

        def closed?
          @closed
        end

        # This confirms rendering only. The Rack response owner verifies writes.
        def reply_rendered?(**)
          !closed? && @phase == :finished && @delivery_evidence.completed?(reason: @rendered_stop_reason)
        end

        # Begin the SSE response. Idempotent; safe to call from finalize too.
        def start!
          return if @started || @closed

          model = @submitted_model ? @submitted_model.call : @model
          return if model.nil?

          guard { @emitter.on_start(model: model, request_id: @request_id, input_tokens: @input_tokens, &@submitted_model) }
          @started = true
        end

        # Consume one chunk. Raises StreamClosed if the client disconnected.
        # Returns nil; emission happens through the emitter callbacks.
        def push(chunk)
          raise StreamClosed if @closed
          return if @phase == :finished || @provider_failure

          start! unless @started

          adapted = ChunkAdapter.normalize(chunk)
          return if adapted.nil?

          if chunk.error?
            # The router may still replace this provider. Never retain the
            # provider's diagnostic text or append a success from this round.
            @provider_failure = true
            return
          end

          return emit_tool_progress(chunk: adapted.tool_progress) if adapted.tool_progress

          @delivery_evidence.record!(chunk: chunk, text: adapted.text)

          # Tool call deltas may arrive interleaved with text/thinking — the
          # state machine flushes text/thinking blocks first then opens the
          # tool block.
          if adapted.tool_calls.any?
            close_text_block
            close_thinking_block
            adapted.tool_calls.each do |fragment|
              # A provider describes the requested function. Only the executor
              # can confirm server ownership and report a result.
              if @client_tool_names
                fragment = fragment.except(:server_tool, :result, :error)
                fragment[:server_tool] = false if @client_tool_names.include?(fragment[:name])
              end
              handle_tool_call_delta(fragment)
            end
          end

          if adapted.thinking_text && !adapted.thinking_text.empty?
            handle_thinking_delta(adapted.thinking_text, adapted.thinking_signature)
          elsif adapted.thinking_signature && !adapted.thinking_signature.to_s.empty?
            @full_thinking_signature ||= adapted.thinking_signature.to_s
          end

          handle_text_delta(adapted.text) if adapted.text && !adapted.text.empty?
        rescue StreamClosed
          raise
        rescue StandardError => e
          raise unless client_write_error?(e)

          mark_closed!(e)
          raise StreamClosed, e.message
        end

        # Provider indices restart for each completion, not for the logical request.
        # Completed calls remain available to deduplicate final response emission.
        def provider_round_started(client_tools: nil, **, &submitted_model)
          @submitted_model = submitted_model if submitted_model
          @provider_failure = false
          @client_tool_names = client_tools&.map(&:name)
          @delivery_evidence.start_round!
          @open_tool_calls.clear
          @tool_call_ids_by_index.clear
          @latest_tool_call_id = nil
        end

        def server_tool_started(tool_call:, **)
          raise ArgumentError, 'server tool events require Canonical::ToolCall' unless tool_call.is_a?(Legion::Extensions::Llm::Canonical::ToolCall)
          return unless server_tool_source?(tool_call.source)
          raise StreamClosed if @closed

          start!
          close_text_block
          close_thinking_block
          emit_terminal_tool_call(tool_call.to_h.merge(server_tool: true))
          raise StreamClosed if @closed

          @open_tool_calls.fetch(tool_call.id)[:active_call] = tool_call
        end

        def server_tool_completed(tool_call:, **)
          raise ArgumentError, 'server tool events require Canonical::ToolCall' unless tool_call.is_a?(Legion::Extensions::Llm::Canonical::ToolCall)
          return unless server_tool_source?(tool_call.source)

          result = tool_call.result.nil? ? tool_call.error : tool_call.result
          raise ArgumentError, 'completed server tool event requires a result' if result.nil?
          raise StreamClosed if @closed

          start!
          close_text_block
          close_thinking_block
          emit_terminal_tool_call(tool_call.to_h.merge(server_tool: true, result: result))
          raise StreamClosed if @closed

          @open_tool_calls.fetch(tool_call.id).delete(:active_call)
          @completed_server_calls[tool_call] = true
        end

        # Close the SSE stream. No-ops on a closed stream (per R5).
        # final_response is the executor's pipeline response (carries
        # tool_calls, thinking, stop_reason, tokens for the trailer events).
        def finalize(final_response)
          return if @closed || @phase == :finished
          return on_failover_exhausted(nil, message: 'The request could not be completed.') if @provider_failure

          start! unless @started

          handle_final_thinking(final_response) if @emit_thinking_blocks
          close_thinking_block

          tool_calls = extract_tool_calls(final_response)
          stop_reason = final_response_stop_reason(final_response, tool_calls)
          if !@text_block_open && @full_text.empty? && tool_calls.empty? && @completed_server_calls.empty?
            emit_fallback_text(final_response)
          else
            message = final_response.respond_to?(:message) ? final_response.message : nil
            answer = message.is_a?(Hash) && message[:role].to_s == 'assistant' ? extract_content_text(message) : nil
            suffix = @delivery_evidence.missing_text(answer: answer, emitted: @full_text, reason: stop_reason, after_tool: @completed_server_calls.any?)
            if suffix
              handle_text_delta(suffix)
              @delivery_evidence.record!(chunk: nil, text: suffix)
            end
          end

          close_text_block
          tool_calls.each { |tc| emit_terminal_tool_call(tc) }
          usage = final_response_usage(final_response)
          guard { @emitter.on_message_delta(stop_reason: stop_reason, output_tokens: usage[:output_tokens]) }
          guard { @emitter.on_done(stop_reason: stop_reason, usage: usage, model: resolved_model(final_response)) }
          emit_failover_trailers!
          @rendered_stop_reason = stop_reason
          @phase = :finished
        rescue StandardError => e
          raise unless client_write_error?(e)

          mark_closed!(e)
        end

        # Handle a provider-error after the failover ladder is exhausted (G6).
        # Emits the client-format error event so the client sees a clean
        # failure rather than a truncated stream.
        def on_failover_exhausted(error, status: 502, type: 'overloaded_error', message: error.message, **)
          return if @closed || @phase == :finished

          start! unless @started
          return if @closed

          @delivery_evidence.fail!
          guard { @emitter.on_error(message: message, type: type, status_code: status) }
          @phase = :finished
        rescue StandardError => e
          raise unless client_write_error?(e)

          mark_closed!(e)
        end

        attr_reader :failover_events

        def provider_failed(error:, resolution:)
          return if @closed

          @delivery_evidence.fail!
          @failover_events ||= []
          @failover_events << {
            provider: resolution.provider,
            instance: resolution.instance,
            model:    resolution.model,
            phase:    @phase,
            error:    error.class.name
          }

          case @phase
          when :before_first_byte
            keep_alive! if @started
          when :mid_text
            close_text_block
          when :mid_thinking
            close_thinking_block
          when :mid_tool_call
            abort_open_tool_calls(reason: error.class.name)
          end
        end

        def provider_switched(to:, **)
          return if @closed

          @model = to.model.to_s
          keep_alive! if @started && @phase != :finished
          @phase = :before_first_byte if @phase == :mid_tool_call
        end

        # G30 / D-F / N×N invariant 5: mid-stream failover is silent at the SSE wire.
        # Clears the partial canonical buffer so the next provider renders a clean start.
        # Appends a failover marker to @failover_chain for debug trailers at finalize.
        # NO custom SSE event is emitted — that would violate N×N "always translate".
        def provider_failover_pending!(from:, **)
          return if @closed

          identity = lane_identity(from)
          if identity
            log.warn('[llm][stream_assembler] action=provider_failover_pending ' \
                     "from=#{identity} request_id=#{@request_id}")
          else
            log.warn('[llm][stream_assembler] action=provider_failover_pending ' \
                     "lane_identity_missing=true request_id=#{@request_id}")
          end
          # Clear the partial canonical buffer — partial responses can't cross providers
          # (thinking strip, context invalidation). The next provider starts fresh.
          close_thinking_block if @thinking_block_open
          close_text_block     if @text_block_open
          abort_open_tool_calls(reason: 'provider_failover')
          @full_text.clear
          @full_thinking.clear
          @full_thinking_signature = nil
          @phase = :before_first_byte
          @failover_chain << :failover_marker
        rescue StandardError => e
          raise unless client_write_error?(e)

          mark_closed!(e)
        end

        # Called by the executor after selecting the next lane. Updates @current_lane
        # and appends the new lane ID to the failover chain for debug trailers.
        def begin_dispatch_on(lane:, **)
          return if @closed

          @current_lane = lane
          @failover_chain << (lane.is_a?(Hash) ? lane[:id] : lane.to_s)
          identity = lane_identity(lane)
          if identity
            log.info("[llm][stream_assembler] action=begin_dispatch lane=#{identity} " \
                     "request_id=#{@request_id}")
          else
            log.warn('[llm][stream_assembler] action=begin_dispatch ' \
                     "lane_identity_missing=true request_id=#{@request_id}")
          end
        end

        def safe_replay_snapshot
          {
            emitted_text:               @full_text.dup,
            thinking_emitted:           @thinking_block_open || @thinking_block_closed,
            thinking_signature_present: !@full_thinking_signature.to_s.empty?,
            open_tool_call_count:       @open_tool_calls.size,
            phase:                      @phase
          }
        end

        # Emitters call this to send a keep-alive ping while a buffered tool
        # call is being assembled (so large tool args don't make the provider
        # look dead, per G6c). The assembler invokes it from push() when it
        # detects mid-tool-call gaps; keeping it public lets routes call it
        # directly during long executor pre-steps too.
        def keep_alive!
          return if @closed

          guard { @emitter.on_keep_alive }
        rescue StandardError => e
          raise unless client_write_error?(e)

          mark_closed!(e)
        end

        private

        def emit_tool_progress(chunk:, **)
          raise ArgumentError, 'tool progress belongs to another request' unless chunk.request_id == @source_request_id

          call = @open_tool_calls.dig(chunk.item_id, :active_call)
          raise ArgumentError, 'tool progress requires an executing server tool' unless call
          raise ArgumentError, 'tool progress belongs to another exchange' unless call.exchange_id == chunk.exchange_id

          @emitter.on_tool_progress(block_index: @next_block_index, chunk: chunk) { @full_text }
          @next_block_index += 1
        end

        # Returns the exact five-tuple for complete internal lane hashes.
        # Opaque or partial public values retain control behavior but are never
        # echoed into logs.
        def lane_identity(lane)
          keys = %i[tier provider_family instance_id type model]
          return unless lane.is_a?(Hash)
          return unless keys.all? do |key|
            value = lane[key]
            next false unless lane.key?(key) && (value.is_a?(String) || value.is_a?(Symbol))

            text = value.to_s
            text.valid_encoding? && !text.match?(/[[:cntrl:]]/) && !text.strip.empty?
          end
          return unless Legion::Extensions::Llm::Taxonomies::TYPES.include?(lane[:type].to_sym)

          "#{lane[:tier]}:#{lane[:provider_family]}:#{lane[:instance_id]}:#{lane[:type]}:#{lane[:model]}"
        end

        # G30 / D-F: emit x-legion-failover-* debug trailers after on_done.
        # Only fires when failover actually happened (@failover_chain has markers).
        # Trailers are response metadata, not SSE events — no wire-level event emitted.
        def emit_failover_trailers!
          failover_count = @failover_chain.count(:failover_marker)
          return if failover_count.zero?
          return unless @emitter.respond_to?(:on_trailers)

          real_ids = @failover_chain.reject { |e| e == :failover_marker }
          return unless real_ids.size >= 2

          @emitter.on_trailers(trailers: {
                                 'x-legion-failover-from'  => real_ids.first.to_s,
                                 'x-legion-failover-to'    => real_ids.last.to_s,
                                 'x-legion-failover-count' => failover_count.to_s
                               })
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.api.stream_assembler.emit_failover_trailers')
        end

        def abort_open_tool_calls(reason:)
          @open_tool_calls.delete_if do |_id, state|
            next false if state[:call_closed]

            guard { @emitter.on_tool_call_abort(block_index: state[:block_index], reason: reason) } if state[:opened]
            true
          end
          provider_round_started
        end

        def guard
          return false if @closed

          yield
          true
        rescue StandardError => e
          raise unless client_write_error?(e)

          mark_closed!(e)
          false
        end

        # A failure writing the SSE response back to the HTTP client — the client socket
        # died (disconnect / VPN bounce / timeout). NOT a provider failure. Puma::ConnectionError
        # ("Socket timeout writing data") is a RuntimeError, NOT an IOError, so the historical
        # `rescue IOError, Errno::EPIPE` guards let it escape into the executor, where it was
        # misattributed to the upstream provider and tripped a healthy lane's circuit. Matched
        # by class name so the assembler need not require puma. Everything else re-raises.
        def client_write_error?(error)
          name = error.class.name.to_s
          name.include?('Puma::ConnectionError') ||
            error.is_a?(Errno::EPIPE) ||
            error.is_a?(Errno::ECONNRESET) ||
            error.is_a?(Errno::ECONNABORTED) ||
            error.is_a?(EOFError) ||
            error.is_a?(IOError)
        end

        def mark_closed!(error)
          return if @closed

          @closed = true
          handle_exception(error, level: :warn, handled: true,
                              operation: 'llm.api.stream_assembler.disconnect',
                              request_id: @request_id)
        end

        def handle_text_delta(text)
          # When the provider already attached the signature we can close now.
          # A separate signature may arrive only in the completed envelope.
          close_thinking_block unless @full_thinking_signature.to_s.empty?
          unless @text_block_open
            @text_block_index = @next_block_index
            @next_block_index += 1
            guard { @emitter.on_text_open(block_index: @text_block_index) }
            @text_block_open = true
          end
          @full_text << text
          @phase = :mid_text
          guard { @emitter.on_text_delta(block_index: @text_block_index, text: text) }
        end

        def handle_thinking_delta(text, signature)
          if @emit_thinking_blocks && @text_block_open
            close_thinking_block
            close_text_block
          end
          if @thinking_block_closed
            @full_thinking.clear
            @full_thinking_signature = nil
          end
          @full_thinking << text.to_s unless text.to_s.empty?
          @full_thinking_signature ||= signature.to_s unless signature.to_s.empty?

          return unless @emit_thinking_blocks

          if @thinking_block_closed || !@thinking_block_open
            @thinking_block_closed = false
            @thinking_block_index = @next_block_index
            @next_block_index += 1
            guard { @emitter.on_thinking_open(block_index: @thinking_block_index) }
            @thinking_block_open = true
          end

          @phase = :mid_thinking
          guard { @emitter.on_thinking_delta(block_index: @thinking_block_index, text: text.to_s, signature: signature.to_s) }
        end

        def handle_tool_call_delta(tool_call)
          index = tool_call[:index]
          tc_id = tool_call[:id]
          tc_id ||= index.nil? ? @latest_tool_call_id : @tool_call_ids_by_index[index]
          # An initial fragment without an authoritative id cannot be exposed yet.
          # The provider accumulator supplies its complete ToolCall at completion.
          return unless tc_id

          @tool_call_ids_by_index[index] = tc_id unless index.nil?
          @latest_tool_call_id = tc_id
          state = @open_tool_calls[tc_id]
          if state.nil?
            state = {
              id: tc_id, name: tool_call[:name],
              server_tool: nil, arguments: +'', last_args_str: '',
              opened: false, call_closed: false, result_emitted: false, result: nil
            }
            @open_tool_calls[tc_id] = state
          end
          state[:name] = tool_call[:name] if tool_call[:name]
          state[:server_tool] ||= tool_call[:server_tool] unless tool_call[:server_tool].nil?
          state[:result] = tool_call[:result] unless tool_call[:result].nil?
          state[:metadata] = tool_call[:metadata] if tool_call[:metadata]
          state[:error] = tool_call[:error] if tool_call[:error]
          case tool_call[:arguments]
          when String
            state[:arguments] = +'' unless state[:arguments].is_a?(String)
            state[:arguments] << tool_call[:arguments]
          when Hash
            state[:arguments] = tool_call[:arguments]
          end
          @phase = :mid_tool_call

          if @tool_call_buffering == :buffered
            reserve_tool_index(state: state) if state[:server_tool] == false && state[:name]
            keep_alive! unless state[:call_closed]
          elsif !state[:call_closed] && state[:name] && !state[:server_tool].nil?
            open_tool_call(state)
            # Hash arguments are replaceable snapshots, not append-only JSON
            # fragments. Publish their final value only at tool-call completion.
            emit_tool_arguments(state, state[:arguments]) if state[:arguments].is_a?(String)
          end
          state
        end

        # Known client arguments can be buffered across later text. Server
        # calls take their position only when the executor opens them.
        def reserve_tool_index(state:, **)
          return if state[:block_index]

          state[:block_index] = @next_block_index
          @next_block_index += 1
        end

        def open_tool_call(state)
          return if state[:opened] || @closed

          reserve_tool_index(state: state)
          guard do
            @emitter.on_tool_call_open(
              block_index: state[:block_index],
              tool_call:   { id: state[:id], name: state[:name], arguments: state[:arguments], metadata: state[:metadata] || {} },
              server_tool: state[:server_tool]
            )
          end
          state[:opened] = true
        end

        def emit_tool_arguments(state, arguments)
          return if @closed

          emitted = state[:last_args_str]
          unless arguments.start_with?(emitted)
            # Final canonical arguments may normalize whitespace in JSON already
            # sent as fragments. Equal values need no second copy on the wire.
            parser = Legion::Extensions::Llm::Responses::ToolArguments
            return if parser.parse!(arguments) == parser.parse!(emitted)

            raise ArgumentError, 'completed tool arguments contradict emitted fragments'
          end

          delta = arguments[emitted.length..]
          return if delta.empty?

          guard { @emitter.on_tool_call_delta(block_index: state[:block_index], partial_arguments_json: delta) }
          state[:last_args_str] = arguments.dup
        end

        def close_text_block
          return unless @text_block_open

          guard { @emitter.on_text_close(block_index: @text_block_index) }
          @text_block_open = false
        end

        def close_thinking_block
          return unless @thinking_block_open && !@thinking_block_closed

          guard { @emitter.on_thinking_close(block_index: @thinking_block_index, signature: @full_thinking_signature.to_s) }
          @thinking_block_closed = true
        end

        def emit_fallback_text(final_response)
          fallback = extract_fallback_text(final_response)
          return if fallback.empty?

          @text_block_index = @next_block_index
          @next_block_index += 1
          @text_block_open = true
          @delivery_evidence.record!(chunk: nil, text: fallback)
          @full_text << fallback
          guard { @emitter.on_text_open(block_index: @text_block_index) }
          guard { @emitter.on_text_delta(block_index: @text_block_index, text: fallback) }
        end

        def handle_final_thinking(final_response)
          return if @thinking_block_closed

          payload = extract_thinking_payload(final_response)
          return unless payload

          text = payload[:content].to_s
          signature = payload[:signature].to_s

          return if text.empty? && signature.empty?

          if @thinking_block_open
            # Signature-only deltas can be folded into the final snapshot.
            # Never sign another block's text or replay a completed block.
            @full_thinking_signature = signature if text == @full_thinking && !signature.empty?
            return
          end

          close_text_block
          @thinking_block_index = @next_block_index
          @next_block_index += 1
          guard { @emitter.on_thinking_open(block_index: @thinking_block_index) }
          @thinking_block_open = true
          @full_thinking << text unless text.empty? || @full_thinking.include?(text)
          @full_thinking_signature ||= signature unless signature.empty?
          guard { @emitter.on_thinking_delta(block_index: @thinking_block_index, text: text, signature: signature) } unless text.empty?
        end

        # Both live executor events and final response replay use this lifecycle.
        # An execution-owned server classification supersedes an unknown fragment.
        def emit_terminal_tool_call(tool_call)
          state = handle_tool_call_delta(tool_call)
          return unless state

          unless state[:call_closed]
            open_tool_call(state)
            emit_tool_arguments(state, serialize_args(state[:arguments]))
            guard { @emitter.on_tool_call_close(block_index: state[:block_index]) } unless @closed
            state[:call_closed] = true
          end

          return unless state[:server_tool] && !state[:result].nil? && !state[:result_emitted]
          return if @closed

          result_block = @next_block_index
          @next_block_index += 1
          guard do
            @emitter.on_server_tool_result(
              block_index: result_block, tool_call_id: state[:id],
              result_text: serialize_result(state[:result]), error: state[:error]
            )
          end
          state[:result_emitted] = true
        end

        # G3: the envelope carries Array<Canonical::ToolCall> — member reads
        # only (the former respond_to?/Hash dual shape was the split-world
        # seam).
        def extract_tool_calls(final_response)
          tools = final_response.respond_to?(:tools) ? final_response.tools : nil
          return [] unless tools.respond_to?(:any?) && tools.any?

          tools.filter_map do |tc|
            next if @completed_server_calls.key?(tc)
            next if tc.source == :client && (tc.success? || tc.error? || !tc.result.nil? || !tc.error.nil?)

            {
              id:          tc.id,
              name:        tc.name,
              arguments:   tc.arguments,
              result:      tc.result.nil? ? tc.error : tc.result,
              error:       tc.error,
              metadata:    tc.metadata,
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

        def extract_fallback_text(final_response)
          msg = final_response.respond_to?(:message) ? final_response.message : nil
          extract_content_text(msg).strip
        end

        # G3: the envelope carries the provider's Canonical::Thinking —
        # member reads only (the former Hash-OR-member dual shape was the
        # split-world seam).
        def extract_thinking_payload(final_response)
          thinking = final_response.respond_to?(:thinking) ? final_response.thinking : nil
          return nil if thinking.nil?

          { content: thinking.content.to_s, signature: thinking.signature.to_s }
        end

        def final_response_stop_reason(final_response, tool_calls)
          return :tool_use if tool_calls.any? { |tc| !tc[:server_tool] && tc[:result].nil? }
          return :pause_turn if tool_calls.any? { |tc| tc[:server_tool] && tc[:result].nil? }

          # M7: the stop reason is exactly what the provider declared — an
          # enum symbol or nil (absent). Nothing here fabricates :end_turn:
          # the client edge renders absence distinctly from a
          # provider-declared completion.
          stop = final_response.respond_to?(:stop) ? final_response.stop : nil
          reason = stop.is_a?(Hash) ? (stop[:reason] || stop['reason']) : nil
          reason&.to_sym
        end

        # G3: the envelope's tokens member is a plain Hash (or {}) — one
        # shape, no dual reader.
        def final_response_usage(final_response)
          tokens = final_response.respond_to?(:tokens) ? final_response.tokens.to_h : nil
          {
            input_tokens:    token_value(tokens, :input, :input_tokens) || @input_tokens,
            output_tokens:   token_value(tokens, :output, :output_tokens) || 0,
            thinking_tokens: token_value(tokens, :thinking_tokens)
          }.compact
        end

        def token_value(tokens, *keys)
          return nil if tokens.nil?

          keys.each do |key|
            value = tokens.is_a?(Hash) ? (tokens[key] || tokens[key.to_s]) : nil
            return value.to_i unless value.nil?
          end
          nil
        end

        def resolved_model(final_response)
          routing = final_response.respond_to?(:routing) ? final_response.routing || {} : {}
          (routing[:model] || routing['model'] || @model).to_s
        end

        def serialize_args(args)
          return args.to_s if args.is_a?(String)

          Legion::JSON.dump(args || {})
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.stream_assembler.serialize_args')
          args.to_s
        end

        def serialize_result(result)
          return result if result.is_a?(String)

          Legion::JSON.dump(result)
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.stream_assembler.serialize_result')
          result.to_s
        end

        # Per-chunk projection of Canonical::Chunk into the assembler's
        # internal shape. G3/L2: the provider boundary yields canonical
        # chunks only (the legacy .content/.thinking StreamChunk bridge is
        # gone — a non-canonical chunk is a contract fault, not a shape to
        # duck-type).
        AdaptedChunk = ::Struct.new(:text, :thinking_text, :thinking_signature, :tool_calls, :tool_progress, keyword_init: true) do
          def initialize(**kwargs)
            kwargs[:tool_calls] ||= []
            super
          end
        end
        private_constant :AdaptedChunk

        module ChunkAdapter
          extend Legion::LLM::API::ClientTranslators::SharedExtractors

          module_function

          def normalize(chunk)
            return nil if chunk.nil?

            raise ArgumentError, "ChunkAdapter expects Canonical::Chunk, got #{chunk.class}" unless chunk.is_a?(::Legion::Extensions::Llm::Canonical::Chunk)

            from_canonical(chunk)
          end

          # A canonical chunk delta is normally a String, but a non-incremental
          # final message can arrive as a Canonical::ContentBlock (or array of
          # them). Unwrap to text — never `.to_s` a value object onto the wire.
          def delta_text(delta)
            return '' if delta.nil?
            return delta if delta.is_a?(String)
            return delta.map { |part| delta_text(part) }.join if delta.is_a?(Array)
            return delta.text.to_s if delta.respond_to?(:text) && delta.text
            return delta.content.to_s if delta.respond_to?(:content) && delta.content

            ''
          end

          def from_canonical(chunk)
            case chunk.type
            when :text_delta
              AdaptedChunk.new(text: delta_text(chunk.delta))
            when :thinking_delta
              AdaptedChunk.new(thinking_text: delta_text(chunk.delta), thinking_signature: chunk.signature)
            when :tool_progress
              AdaptedChunk.new(tool_progress: chunk)
            when :tool_call_delta
              tc = chunk.tool_call
              return AdaptedChunk.new if tc.nil?

              source = tool_fragment_field(tc, :source)
              AdaptedChunk.new(
                tool_calls: [{
                  id:          tool_fragment_field(tc, :id),
                  name:        tool_fragment_field(tc, :name),
                  arguments:   tool_fragment_field(tc, :arguments),
                  index:       tool_fragment_field(tc, :index) || chunk.block_index || chunk.index,
                  result:      tool_fragment_field(tc, :result),
                  error:       tool_fragment_field(tc, :error),
                  metadata:    tool_fragment_field(tc, :metadata),
                  server_tool: source.nil? ? nil : server_tool_source?(source)
                }]
              )
            else
              AdaptedChunk.new
            end
          end

          # R4: the chunk's tool_call member is the delta fragment (Hash) or
          # a full Canonical::ToolCall; the source, when present, is the
          # closed dispatch-type enum — server-executed tools are the
          # registry/special/extension/mcp set (G24).
          def server_tool_source?(source)
            return false if source.nil?

            type = source.is_a?(Hash) ? (source[:type] || source['type']) : source
            %i[special registry extension mcp].include?(type&.to_sym)
          end
        end
      end
    end
  end
end
