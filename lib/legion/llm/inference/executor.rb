# frozen_string_literal: true

require 'concurrent'
require 'digest'
require 'faraday'

require_relative '../publisher_identity'
require_relative '../tools/special'
require_relative '../tools/mcp_execution'
require 'legion/llm/tools/progress'
require 'legion/llm/inference/background'
require 'legion/llm/inference/executor/failure_accounting'
require 'legion/llm/inference/steps/human_turn'
require_relative 'native_tool_loop'
require_relative 'route_attempts'
require_relative 'executor/routing'
require_relative 'executor/escalation'
require_relative 'executor/context_window'
require_relative 'executor/tool_injection'

module Legion
  module LLM
    module Inference
      class Executor
        include Legion::Logging::Helper
        include Legion::LLM::Inference::Executor::FailureAccounting
        include NativeToolLoop
        include RouteAttempts
        include Routing
        include Escalation
        include ContextWindow
        include ToolInjection
        include Steps::Logging
        include Steps::Rbac
        include Steps::Classification
        include Steps::Billing
        include Legion::LLM::Inference::Steps::HumanTurn
        include Steps::GaiaAdvisory
        include Steps::PostResponse
        include Steps::RagContext

        attr_reader :request, :profile, :timeline, :tracing, :enrichments,
                    :audit, :warnings, :discovered_tools, :confidence_score
        attr_accessor :tool_event_handler
        attr_writer :client_closed

        # Only the renderer knows the exact assistant text delivered to the
        # client. The target contains identifiers, independent of advice credit.
        def rendered_reply_target(plain: false, **)
          target = plain ? @plain_reply_target : @rendered_reply_target
          target if target && (plain ? completed_plain_response? : completed_human_response?)
        end

        # Internal handoff to the Rack response owner. Never serialize the
        # principal, scoped selection or its source IDs in an inference response.
        def delivery_receipt(on_artifact: nil, **)
          return unless @delivery_receipt
          return if @gaia_handoff && !block_given?

          unless gaia_guidance_current?
            @delivery_receipt = nil
            return
          end

          prompt = @gaia_projection&.dig(:visible_prompt)
          artifact = @gaia_handoff&.artifact || @gaia_projection&.dig(:artifact)
          return @delivery_receipt unless prompt || artifact

          # The provider's final answer and the client's renderer must agree.
          # The response body owner checks the write separately. No answer
          # text or renderer block is kept on the receipt.
          applied = @delivery_receipt.fetch(:applied)
          rendered = block_given? ? yield : nil
          if artifact
            # A stream can include narration from earlier tool rounds.
            size = @plain_reply_target&.dig(:terminal_bytes)
            rendered = rendered.byteslice(-size, size) if size && rendered.is_a?(String) && rendered.bytesize > size
            if gaia_artifact_visible?(artifact: artifact, rendered: rendered)
              on_artifact&.call(rendered)
            else
              applied = applied.merge(adjustment_ids: (applied[:adjustment_ids] - [artifact.fetch(:id)]).freeze)
            end
          end
          if prompt && final_line?(text: @raw_response.text, line: prompt[:text]) && final_line?(text: rendered, line: prompt[:text])
            visible = [prompt.fetch(:id)].freeze
            applied = applied.merge(adjustment_ids: (applied[:adjustment_ids] | visible).freeze, visible_adjustment_ids: visible)
          end

          @delivery_receipt.merge(applied: applied.freeze).freeze if applied.values_at(:adjustment_ids, :behavioral_synapse_ids, :trace_ids).any?(&:any?)
        end

        def final_line?(text:, line:)
          text.is_a?(String) && text.valid_encoding? && text.chomp.rpartition("\n").last == line
        end
        private :final_line?

        def context_accounting
          @context_accounting ||= ContextAccounting.empty
        end

        include Steps::TriggerMatch
        include Steps::SkillInjector
        include Steps::ToolDiscovery
        include Steps::ToolCalls
        include Steps::KnowledgeCapture
        include Steps::ConfidenceScoring
        include Steps::TokenBudget
        include Steps::PromptCache
        include Steps::Debate
        include Steps::Metering
        include Steps::StickyRunners
        include Steps::ToolHistory
        include Steps::StickyPersist
        include Steps::GutCheck

        PRE_PROVIDER_STEPS = %i[
          tracing_init idempotency conversation_uuid context_load
          rbac classification billing human_turn gaia_advisory tier_assignment rag_context
          trigger_match sticky_runners skill_injector tool_history_inject tool_discovery
          routing request_normalization token_budget
        ].freeze

        POST_PROVIDER_STEPS = %i[
          response_normalization post_response gut_check metering debate confidence_scoring
          tool_calls sticky_persist
          context_store knowledge_capture response_return
        ].freeze

        STEPS = (PRE_PROVIDER_STEPS + %i[provider_call] + POST_PROVIDER_STEPS).freeze

        ASYNC_SAFE_STEPS = %i[knowledge_capture].freeze

        THINKING_TAG_PAIRS = [
          ['<thinking>', '</thinking>'],
          ['<think>',    '</think>'],
          ['<thought>',  '</thought>']
        ].freeze

        CONFIG_ERROR_PATTERNS = [
          /AccessDeniedException/,
          /InvalidModel/i,
          /model.*not found/i,
          /not authorized/i,
          /AWS Marketplace/i
        ].freeze

        REQUEST_PAYLOAD_ERROR_PATTERNS = [
          /input_schema/i,
          /tools\.\d+/,
          /messages\.\d+/,
          /Field required/i,
          /ValidationException/
        ].freeze

        CONTEXT_OVERFLOW_ERROR_PATTERNS = [
          /maximum context length/i,
          /context length.*input_tokens/i,
          /prompt contains at least \d+ input tokens/i
        ].freeze

        ToolResultEvent = Struct.new(:result, :tool_call_id, :tool_name, :started_at, :status, keyword_init: true)

        def initialize(request)
          @request = extract_turn_origin(request: request)
          @profile = Profile.derive(request.caller)
          @timeline = Timeline.new
          @tracing = nil
          @enrichments = {}
          @audit = {}
          @warnings = []
          @timestamps = { received: Time.now }
          @raw_response = nil
          # HTTP clients can reuse an ID, and a direct caller can pass its
          # thread ID as the request ID. Keep one stable Ledger reference
          # per execution, including preflight and provider retries.
          if (request.caller.is_a?(Hash) && request.caller[:path]) || Legion::LLM::Inference::AuditPublisher.thread_request?(request:)
            @execution_request_id = Legion::LLM::Inference::Tracing.exchange_id
          end
          @exchange_id = @execution_request_id
          @discovered_tools = []
          @triggered_tools = []
          @resolved_provider = nil
          @resolved_instance = nil
          @resolved_model = nil
          @resolved_tier = nil
          @resolved_offering_id = nil
          @resolved_offering_metadata = {}
          @confidence_score = nil
          @escalation_history = []
          @route_attempts = []
          @current_escalation_context = nil
          @router = nil
          @current_attempt_context = nil
          @pre_provider_steps_done = false
          @preflight_lease = nil
          @proactive_tier_assignment = nil
          @tool_event_handler = nil
          @sticky_turn_snapshot = nil
          @pending_tool_history = Concurrent::Array.new
          @pending_tool_history_mutex = Mutex.new
          @deferred_tool_audits = []
          @injected_tool_map = {}
          @native_tool_source_map = {}
          @freshly_triggered_keys = []
          @applied_signals = {
            advisory_id:            nil,
            behavioral_synapse_ids: [],
            trace_ids:              [],
            advisory_types:         [],
            envelope_keys:          [],
            prediction_id:          nil,
            response_stats:         {}
          }
          @context_accounting = ContextAccounting.empty
        end

        def call
          previous = set_log_context
          start_inference_lifecycle
          log.debug "[llm][executor] action=call request_id=#{@request.id} profile=#{@profile}"
          execute_steps
          build_response
        rescue StandardError, NotImplementedError => e
          @lifecycle_error = e
          account_failed_execution(error: e)
          raise
        ensure
          finish_inference_lifecycle
          restore_log_context(previous: previous)
        end

        # SSOT v4 §19 streaming preflight. Runs the pre-provider steps and, when
        # the SSOT inventory path is active, selects AND acquires the exact lane
        # (Router#next_attempt! + a DispatchLease) BEFORE the route opens the SSE
        # event-stream. A routing rejection therefore surfaces as
        # Errors::RoutingRejected here — mapped to a proper HTTP status by the
        # route's RoutingErrorMapper rescue — instead of an SSE server_error
        # emitted after the response headers are already committed.
        #
        # Returns the selected lane Hash (for StreamAssembler#initial_lane) when
        # SSOT selection ran, or nil when the SSOT path is not active (fallback
        # preserves the prior behavior: the route opens SSE and call_stream selects
        # inline). The selected AttemptContext, Router, and lease are retained on
        # the executor and reused by the subsequent call_stream.
        def stream_preflight!
          previous = set_log_context
          start_inference_lifecycle
          log.debug "[llm][executor] action=stream_preflight request_id=#{@request.id} profile=#{@profile}"
          execute_pre_provider_steps
          @pre_provider_steps_done = true
          ssot_v3_stream_preflight
        rescue StandardError, NotImplementedError => e
          @lifecycle_error = e
          account_failed_execution(error: e)
          raise
        ensure
          finish_inference_lifecycle if @lifecycle_error
          restore_log_context(previous: previous)
        end

        def call_stream(stream_observer: nil, &block)
          @stream_observer = stream_observer
          return call unless block

          previous = set_log_context
          start_inference_lifecycle
          log.debug "[llm][executor] action=call_stream request_id=#{@request.id} profile=#{@profile}"
          execute_pre_provider_steps unless @pre_provider_steps_done
          step_provider_call_stream(&block)
          execute_post_provider_steps
          build_response
        rescue StandardError, NotImplementedError => e
          @lifecycle_error = e
          account_failed_execution(error: e)
          raise
        ensure
          release_preflight_lease
          @stream_observer = nil
          finish_inference_lifecycle
          restore_log_context(previous: previous)
        end

        # Release the streaming preflight DispatchLease (SSOT v3 §15.2). Always
        # called from call_stream's ensure so every streaming exit — success,
        # provider failure, cancellation, client disconnect, thread interruption —
        # retires the exact lease acquired during preflight exactly once.
        def release_preflight_lease
          return unless @preflight_lease

          @preflight_lease.release unless @preflight_lease.released?
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: 'llm.pipeline.release_preflight_lease')
        ensure
          @preflight_lease = nil
        end

        # N×N: Delegates to the canonical execution path.
        # The API namespace translator has already parsed the Responses API format
        # into canonical form. The provider adapter decides how to wire canonical
        # requests internally — the executor is format-agnostic.
        def call_responses(stream: false, stream_observer: nil, **, &block)
          @stream_observer = stream_observer
          previous = set_log_context
          start_inference_lifecycle
          log.debug "[llm][executor] action=call_responses->canonical request_id=#{@request.id} profile=#{@profile} stream=#{stream}"

          execute_pre_provider_steps unless @pre_provider_steps_done
          if stream && block
            step_provider_call_stream(&block)
          else
            step_provider_call
          end
          execute_post_provider_steps
          build_response
        rescue StandardError, NotImplementedError => e
          @lifecycle_error = e
          account_failed_execution(error: e)
          raise
        ensure
          release_preflight_lease
          @stream_observer = nil
          finish_inference_lifecycle
          restore_log_context(previous: previous)
        end

        private

        def set_log_context
          # A tool can run a nested inference on this fiber. The next round
          # still belongs to the caller, including after a rejected attempt.
          thread = Thread.current
          fields = %i[legion_llm_in_pipeline legion_log_request_id legion_log_conv_id legion_log_exchange_id legion_log_chain_id]
          previous = fields.to_h { |key| [key, thread[key]] }
          thread[:legion_llm_in_pipeline] = true
          thread[:legion_log_request_id] = @request.id
          thread[:legion_log_conv_id] = @request.conversation_id
          thread[:legion_log_exchange_id] = @exchange_id
          previous
        end

        def restore_log_context(previous:, **)
          previous&.each { |key, value| Thread.current[key] = value }
        end

        def registry_tool_limit
          return nil unless local_provider?

          raw_limit = Legion::Settings.dig(:llm, :tools, :trigger, :local_tool_limit)
          limit = raw_limit.to_i
          limit.positive? ? limit : nil
        end

        def execute_steps
          executed = 0
          skipped = 0
          pipeline_start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          @step_timing_hash = {}
          STEPS.each do |step|
            if Legion::LLM::Inference::Profile.skip?(@profile, step)
              skipped += 1
              next
            end

            t0 = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            execute_step(step) { send(:"step_#{step}") }
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - t0) * 1000).round
            @step_timing_hash[step] = elapsed_ms
            executed += 1
          end
          total_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - pipeline_start) * 1000).round
          @step_timing_hash[:total] = total_ms
          @timestamps[:step_timings] = @step_timing_hash
          log.debug do
            step_timings = @step_timing_hash.except(:total).map { |step, duration| "#{step}=#{duration}ms" }.join(' ')
            "[pipeline][timing] request_id=#{@request.id} conversation_id=#{@request.conversation_id} " \
              "provider=#{@resolved_provider} model=#{@resolved_model} profile=#{@profile} " \
              "total=#{total_ms}ms executed=#{executed} skipped=#{skipped} #{step_timings}"
          end
          annotate_top_level_span(steps_executed: executed, steps_skipped: skipped)
        end

        def step_tracing_init
          log.debug "[llm][executor] action=step_tracing_init existing=#{!@request.tracing.nil?}"
          @tracing = Tracing.init(existing: @request.tracing)
          @timeline.record(
            category: :internal, key: 'tracing:init',
            direction: :internal, detail: 'trace initialized',
            from: 'pipeline', to: 'pipeline'
          )
        end

        def step_idempotency; end

        # Service calls skip conversation setup. Keep the audit, meter and
        # returned response together without opening conversation history.
        def response_conversation_id
          @response_conversation_id ||= @request.conversation_id || "conv_#{SecureRandom.hex(8)}"
        end

        def step_conversation_uuid
          if @request.conversation_id
            Thread.current[:legion_log_conv_id] = @request.conversation_id
            log.debug "[llm][executor] action=step_conversation_uuid existing=#{@request.conversation_id}"
            return
          end

          new_id = response_conversation_id
          @request = @request.with(conversation_id: new_id)
          Thread.current[:legion_log_conv_id] = new_id
          log.debug "[llm][executor] action=step_conversation_uuid generated=#{new_id}"
        end

        def step_context_load
          conv_id = Legion::LLM::Inference::Conversation.history_key(request: @request)
          @context_accounting[:component_status][:context_load] = :observed
          return unless conv_id

          @stored_dialogue = []
          @history_submission = submission_fingerprint(conversation_id: conv_id)
          loaded_history = nil
          projection = nil
          Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conv_id, wait: false, visible_only: true) do |snapshot|
            loaded_history = snapshot.messages
            curator = Legion::LLM::Context::Curator.new(conversation_id: conv_id)
            projection = context_history_projection(snapshot: snapshot, curator: curator, conversation_id: conv_id)
          end
          unless loaded_history
            snapshot = Legion::LLM::Inference::Conversation.read_snapshot(conversation_id: conv_id, visible_only: true)
            if snapshot
              loaded_history = snapshot.messages
              curator = Legion::LLM::Context::Curator.new(conversation_id: conv_id)
              projection = context_history_projection(snapshot: snapshot, curator: curator, conversation_id: conv_id, maintenance: false)
            end
          end
          return unless projection

          loaded_tokens = Legion::LLM::Inference::ContextAccounting.estimate_message_tokens(loaded_history)
          @context_accounting[:tokens][:loaded_history_estimated_tokens] = loaded_tokens
          @context_accounting[:counts][:loaded_history_message_count] = loaded_history.size
          @context_accounting[:events] << Legion::LLM::Inference::ContextAccounting.event(
            event_type: :context_load, component: :conversation_history,
            before_tokens: 0, after_tokens: loaded_tokens, before_count: 0, after_count: loaded_history.size
          )
          @context_accounting[:component_status][:curation] = :observed
          @context_accounting[:component_status][:archive] = :observed
          if projection[:curated]
            curated = projection[:curated]
            curated_tokens = Legion::LLM::Inference::ContextAccounting.estimate_message_tokens(curated)
            @context_accounting[:tokens][:curated_history_estimated_tokens] = curated_tokens
            @context_accounting[:tokens][:curation_saved_estimated_tokens] = [loaded_tokens - curated_tokens, 0].max
            @context_accounting[:counts][:curated_history_message_count] = curated.size
            @context_accounting[:events] << Legion::LLM::Inference::ContextAccounting.event(
              event_type: :curation_applied, component: :curated_history,
              before_tokens: loaded_tokens, after_tokens: curated_tokens, before_count: loaded_history.size, after_count: curated.size
            )
            @timeline.record(
              category: :internal, key: 'context:curated',
              direction: :internal, detail: "curated #{curated.size} of #{loaded_history.size} messages",
              from: 'context_curator', to: 'pipeline'
            )
          end
          if projection[:compaction]
            compact = projection[:compaction]
            @timeline.record(
              category: :internal, key: 'context:compacted', direction: :internal,
              detail: "compacted #{compact[:before_count]} messages (#{compact[:before_tokens]} est. tokens) -> #{compact[:after_count]}",
              from: 'compressor', to: 'pipeline'
            )
          end
          record_history_archive(accounting: projection[:archive]) if projection[:archive]
          state = Legion::LLM::Inference::Conversation.replay_state(conversation_id: conv_id) if conv_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)
          @delta_snapshot = state if @request.history_mode == :delta && @turn_origin
          restore_delivered_tools(state: state, history: projection[:messages])
          history = reject_client_resent_history(projection[:messages], state: state)
          @enrichments['context:conversation_history'] = projected_history_results(history: history)
          @stored_dialogue = stored_dialogue(history: history, state: state)
          @timeline.record(
            category: :internal, key: 'context:loaded',
            direction: :internal, detail: "loaded #{history.size} prior messages",
            from: 'conversation_store', to: 'pipeline'
          )
        end

        def context_history_projection(snapshot:, curator:, conversation_id:, maintenance: true)
          @protected_conversation_context = snapshot.protected_context
          intent = maintenance ? Legion::LLM::Inference::Conversation.pending_archive(snapshot: snapshot) : nil
          return if snapshot.messages.empty? && intent.nil?

          result = { curated: nil, compaction: nil, archive: nil }
          if intent&.status == :confirmed
            snapshot = Legion::LLM::Inference::Conversation.commit_archive(snapshot: snapshot, intent_id: intent.operation_id)
            result[:archive] = intent.accounting
          end

          curated = curator.curated_messages(raw_messages: snapshot.raw_messages)
          if curated && !curated.empty?
            result[:curated] = curated
            candidate = curated
          else
            # Followers reuse committed history instead of paying for a summary they cannot publish.
            return result.merge(messages: snapshot.messages) unless maintenance

            compact = maybe_compact_history(conversation_id, snapshot.messages)
            candidate = compact[:messages]
            if compact[:compacted]
              accounting = {
                before_count:  snapshot.messages.size,
                before_tokens: Legion::LLM::Context::Compressor.estimate_tokens(snapshot.messages),
                after_count:   candidate.size
              }
              prepared = Legion::LLM::Inference::Conversation.prepare_replacement(snapshot: snapshot, messages: candidate)
              snapshot = Legion::LLM::Inference::Conversation.commit_replacement(snapshot: snapshot, replacement: prepared)
              candidate = snapshot.messages
              result[:compaction] = accounting
            end
          end
          return result.merge(messages: candidate) unless maintenance

          if intent
            if intent.status != :confirmed && Legion::Settings[:llm][:context_curation][:archive_dropped_turns]
              confirmed = Legion::LLM::Inference::Conversation.attempt_archive(snapshot: snapshot, intent_id: intent.operation_id) do |payload:, backend:|
                curator.persist_archive(payload: payload, backend: backend)
              end
              if confirmed
                snapshot = Legion::LLM::Inference::Conversation.commit_archive(snapshot: snapshot, intent_id: intent.operation_id)
                candidate = snapshot.messages
                result[:archive] = intent.accounting
              end
            end
            return result.merge(messages: candidate)
          end

          plan = curator.prepare_archive(messages: candidate, conversation_id: conversation_id)
          if plan
            intent = Legion::LLM::Inference::Conversation.begin_archive(snapshot: snapshot, plan: plan)
            confirmed = Legion::LLM::Inference::Conversation.attempt_archive(snapshot: snapshot, intent_id: intent.operation_id) do |payload:, backend:|
              curator.persist_archive(payload: payload, backend: backend)
            end
            if confirmed
              snapshot = Legion::LLM::Inference::Conversation.commit_archive(snapshot: snapshot, intent_id: intent.operation_id)
              candidate = snapshot.messages
              result[:archive] = intent.accounting
            end
          end
          result.merge(messages: candidate)
        end

        def record_history_archive(accounting:)
          archived_tokens = [accounting[:before_tokens] - accounting[:after_tokens], 0].max
          dropped_count = accounting[:before_count] - accounting[:after_count]
          @context_accounting[:tokens][:archived_history_estimated_tokens] = archived_tokens
          @context_accounting[:tokens][:archive_saved_estimated_tokens] = archived_tokens
          @context_accounting[:counts][:archived_history_message_count] = dropped_count
          @context_accounting[:events] << Legion::LLM::Inference::ContextAccounting.event(
            event_type: :archive_applied, component: :archived_history,
            before_tokens: accounting[:before_tokens], after_tokens: accounting[:after_tokens],
            before_count: accounting[:before_count], after_count: accounting[:after_count]
          )
          @timeline.record(
            category: :internal, key: 'context:archived', direction: :outbound,
            detail: "archived #{dropped_count} prior messages to Apollo",
            from: 'context_curator', to: 'apollo'
          )
          log.warn("[llm][executor] action=archive_committed conversation_id=#{@request.conversation_id} " \
                   "messages_dropped=#{dropped_count} retained=#{accounting[:after_count]} tokens_freed=#{accounting[:tokens_freed]}")
        end

        # A shortened replay can repeat either side of an older exchange.
        # Only a confirmed pair establishes where that replay began.
        def replay_boundary(client:, history:, state:, **)
          return unless state && (@request.history_mode == :replay || @replayed_continuation) && client.length >= 3 && history.length >= client.length

          first = client.index { |message| message.role != :system }
          return unless first && client[first].role == :user

          original = state.replayed_prompts(messages: client).key(first)
          state.position_for(message_id: original) if original
        end
        private :replay_boundary

        def reject_client_resent_history(history, state: nil, **)
          client = Array(@request.messages)
          distinct = @request.history_mode == :delta && client.last&.role == :user && client[...-1].all? { |message| message.role == :system }
          if @request.history_mode == :replay && client.one? && client.first.role == :user
            # A singleton can repeat an answered question. The latest
            # pending user item may still be the caller's own copy.
            last_reply = Array(history).rindex { |row| row[:role].to_s == 'assistant' && Array(row[:tool_calls]).empty? }
          end
          pending = {}
          resent = (distinct ? client[...-1] : client).to_set { |message| history_dedup_key(message, pending:) }
          boundary = replay_boundary(client: client, history: history, state: state)
          repeated = state&.replayed_client_prompt(messages: client) if history&.any? && !@history_submission && @turn_origin && client.last&.role == :tool
          if state && history&.any? && dialogue_input?
            answers, tool_answers = submitted_answers(history: history, state: state)
            # A fresh occurrence may repeat earlier wording. Only the
            # prefix was re-sent as history in that case.
            prefix = @history_submission ? client[...-1].to_set { |message| history_dedup_key(message, pending:) } : resent
          end
          pending.clear
          Array(history).reject.with_index do |row, index|
            next true if @replayed_result_ids && row.is_a?(Hash) && @replayed_result_ids.include?(row[:id])

            entry = row.is_a?(Hash) ? state&.binding_for(message_id: row[:id]) : nil
            client_prompt = entry&.dig(:client_prompt_id)
            next true if repeated && client_prompt == repeated

            submission = answers && entry&.dig(:submission)
            if submission
              next true if submission == @history_submission
              next true if superseded_attempt?(pair: answers[submission], row: row, client_prompt: client_prompt, state: state, tools: tool_answers)
            end
            next false if last_reply && index < last_reply && row[:role].to_s == 'user'
            next false if boundary && entry && row[:role] != :system && state.position_for(message_id: row[:id]) < boundary

            keys = submission ? prefix : resent
            next false if keys.empty?

            key = history_dedup_key(row, pending:)
            keys.include?(key) || (key.first == :tool && keys.include?([:tool, key[1], nil]))
          end
        end

        def superseded_attempt?(pair:, row:, client_prompt:, state:, tools:, **)
          return false unless pair
          return true if pair.empty? || (client_prompt && pair.first != client_prompt)
          return false if pair.include?(row[:id])
          return true if Array(row[:tool_calls]).empty? && row[:role] != :tool
          return false if client_prompt || tools[row[:id]] == pair.last

          !state.binding_for(message_id: pair.last)&.dig(:client_prompt_id)
        end
        private :superseded_attempt?

        # Multiple transport attempts remain in the journal. On later
        # turns show a single pair, preferring the last confirmed answer.
        def submitted_answers(history:, state:, **)
          pairs = {}
          unconfirmed = {}
          tools = {}
          visible = {}
          history.each do |row|
            next unless row.is_a?(Hash) && row[:id]

            visible[row[:id]] = row[:role]
            if row[:role] == :tool || Array(row[:tool_calls]).any?
              tools[row[:id]] = nil
              next
            end
            next unless row[:role] == :assistant

            answer = state.binding_for(message_id: row[:id])
            next unless answer&.dig(:submission)

            input = generated_prompt(state: state, answer: answer, tools: tools)
            unless answer[:delivered_prompt_id]
              unconfirmed[answer[:submission]] = [input, row[:id]] if visible[input] == :user
              next
            end

            # Curation can retain an answer while removing its repeated
            # question. Never associate that answer with a different row.
            pairs[answer[:submission]] ||= []
            next unless visible[answer[:delivered_prompt_id]] == :user

            active = state.active_answer(entry: answer)
            pairs[answer[:submission]] = active.values_at(:delivered_prompt_id, :message_id) if active
          end
          prompt, answer = state.latest_pair
          prompt = state.binding_for(message_id: answer[:client_prompt_id]) if answer&.dig(:client_prompt_id)
          if prompt&.dig(:submission) && prompt[:submission] == answer[:submission] && !pairs[prompt[:submission]]&.any?
            complete = visible[prompt[:message_id]] == :user && visible[answer[:message_id]] == :assistant
            pairs[prompt[:submission]] = complete ? [prompt[:message_id], answer[:message_id]] : []
          end
          [unconfirmed.merge(pairs), tools]
        end

        # Keep a server tool result with the answer generated on that attempt.
        # Client handoffs have their own prompt binding. Generated rows alone
        # do not prove delivery or authorize new observations.
        def generated_prompt(state:, answer:, tools:, **)
          return unless answer[:origin] == :generated
          return answer[:client_prompt_id] if answer[:client_prompt_id]

          index = state.position_for(message_id: answer[:message_id])
          return unless index&.positive?

          (index - 1).downto(0) do |position|
            entry = state.entries.fetch(position)
            break unless entry[:submission] == answer[:submission]
            return entry[:message_id] if entry[:origin] == :input
            break unless entry[:origin] == :generated && tools.key?(entry[:message_id])

            tools[entry[:message_id]] = answer[:message_id]
          end
          nil
        end
        private :generated_prompt

        def maybe_compact_history(_conv_id, history)
          # Summarization can invoke a child inference; never recursively compact.
          return { messages: history, compacted: false } if Thread.current[:legion_compacting]

          conv_settings = Legion::Settings[:llm][:conversation]
          return { messages: history, compacted: false } unless conv_settings[:auto_compact]
          return { messages: history, compacted: false } if Legion::LLM::Context::Compressor.estimate_tokens(history) < conv_settings[:summarize_threshold]

          Thread.current[:legion_compacting] = true
          begin
            compact = Legion::LLM::Context::Compressor.auto_compact(
              history, target_tokens: conv_settings[:target_tokens], preserve_recent: conv_settings[:preserve_recent]
            )
            { messages: compact, compacted: true }
          ensure
            Thread.current[:legion_compacting] = nil
          end
        end

        # G3: the tool loop appends Canonical::Message, not Hash messages —
        # shared execution carries canonical through the loop. The dispatch
        # boundary (project_dispatch_arguments) re-canonicalizes as a no-op.
        def native_assistant_tool_message(result, tool_calls)
          Legion::Extensions::Llm::Canonical::Message.build(
            role:       :assistant,
            content:    result.text.to_s,
            tool_calls: tool_calls
          )
        end

        def native_tool_result_message(tool_call, dispatch_result)
          Legion::Extensions::Llm::Canonical::Message.build(
            role:         :tool,
            content:      native_tool_result_content(dispatch_result),
            tool_call_id: tool_call.id,
            name:         tool_call.name
          )
        end

        def dispatch_native_tool_call(tool_call, round, batch: nil, &stream)
          previous_scope = ::Thread.current[:legion_current_tool_scope]
          previous_batch = ::Thread.current[:legion_current_tool_batch]
          ::Thread.current[:legion_current_tool_scope] = tool_conversation_scope
          ::Thread.current[:legion_current_tool_batch] = batch
          normalized_call = normalize_native_tool_call(tool_call)
          source = find_tool_source(normalized_call[:name])
          log.debug "[llm][executor] action=dispatch_native_tool_call round=#{round} tool=#{normalized_call[:name]} source_type=#{source[:type]}"
          started = emit_tool_call_event(normalized_call, round, source: source, metadata: Legion::LLM::Tools::MCPExecution.metadata_for(source))
          tool_exchange_id = Tracing.exchange_id
          result = Legion::LLM::Tools::Progress.during(request: @request, tool_call: started, stream: stream) do
            Legion::LLM::Tools::MCPExecution.dispatch(
              tool_call:   normalized_call,
              source:      source,
              definition:  native_dispatch_tools[normalized_call[:name].to_sym],
              exchange_id: tool_exchange_id
            )
          end
          record_tool_execution(tool_call_id: normalized_call[:id], tool_name: normalized_call[:name],
                                arguments: normalized_call[:arguments], source: source, result: result,
                                exchange_id: tool_exchange_id)
          if result[:status] == :error
            err_detail = Legion::LLM::Tools::Dispatcher.error_log_detail(result)
            log.warn "[llm][native_tool_loop] action=tool_call_failed round=#{round} " \
                     "tool=#{normalized_call[:name]} source_type=#{source[:type]} error=#{err_detail}"
          else
            log.info "[llm][native_tool_loop] action=tool_result_received round=#{round} " \
                     "tool=#{normalized_call[:name]} status=#{result[:status]} duration_ms=#{result[:duration_ms]}"
          end
          emit_tool_result_event(
            ToolResultEvent.new(
              result:       native_tool_result_content(result),
              tool_call_id: normalized_call[:id],
              tool_name:    normalized_call[:name],
              started_at:   Thread.current[:legion_current_tool_started_at],
              status:       result[:status] || result['status']
            )
          )
          result
        ensure
          ::Thread.current[:legion_current_tool_scope] = previous_scope
          ::Thread.current[:legion_current_tool_batch] = previous_batch
          Thread.current[:legion_current_tool_call_id] = nil
          Thread.current[:legion_current_tool_name] = nil
          Thread.current[:legion_current_tool_started_at] = nil
          Thread.current[:legion_current_tool_history_index] = nil
        end

        # A runner can scope short-lived results to this principal and chat.
        # Never accept the scope from the model or put caller details on the wire.
        def tool_conversation_scope
          return if @request.conversation_id.to_s.empty? || metering_capture_privacy_blocked?

          caller = @request.caller
          return unless caller.is_a?(Hash)

          principal = caller[:requested_by]
          return unless principal.is_a?(Hash)
          return if Legion::LLM::PublisherIdentity.generic_requested_by?(principal)

          key = Legion::LLM::Inference::Conversation.history_key(request: @request)
          return Digest::SHA256.hexdigest(Legion::JSON.dump([key.scope, key.public_id])).freeze if key.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)

          identity = extract_rbac_caller_id
          return if identity.to_s.empty? || identity.to_s == 'anonymous'

          scope = [caller[:tenant_id], principal[:tenant_id], principal[:type], principal[:principal_id], identity, @request.conversation_id]
          Digest::SHA256.hexdigest(Legion::JSON.dump(scope)).freeze
        end

        # G3: the tool loop carries Canonical::ToolCall — the dispatcher is a
        # daemon-internal Hash consumer, so this projects the canonical call to
        # its wire shape with member reads (id/name are strict members; no
        # fabrication, no Hash-index fallback).
        def normalize_native_tool_call(tool_call)
          {
            id:        tool_call.id,
            name:      tool_call.name,
            arguments: tool_call.arguments
          }
        end

        def native_tool_result_content(result)
          status = result[:status] || result['status']
          if status.to_s == 'error' && result[:result].nil? && result['result'].nil?
            raw = Legion::LLM::Tools::Dispatcher.error_log_detail(result)
            return raw unless raw.to_s.empty?
          end

          raw = result.values_at(:result, :content, :error, 'result', 'content', 'error').find { |value| !value.nil? }
          return raw if raw.is_a?(String)

          Legion::JSON.dump(raw.nil? ? {} : raw)
        end

        def execute_pre_provider_steps
          log.debug "[llm][executor] action=pre_provider_steps.enter step_count=#{PRE_PROVIDER_STEPS.size} profile=#{@profile}"
          skipped = []
          PRE_PROVIDER_STEPS.each do |step|
            if Legion::LLM::Inference::Profile.skip?(@profile, step)
              skipped << step
              next
            end

            execute_step(step) { send(:"step_#{step}") }
          end
          if skipped.any?
            log.debug "[llm][executor] action=pre_provider_steps.complete executed=#{PRE_PROVIDER_STEPS.size - skipped.size} skipped=#{skipped.size} skipped_steps=#{skipped.join(',')}"
          end
          log.debug '[llm][executor] action=pre_provider_steps.complete' if skipped.empty?
        end

        def execute_post_provider_steps
          async = async_post_enabled?
          log.debug "[llm][executor] action=post_provider_steps.enter async=#{async} step_count=#{POST_PROVIDER_STEPS.size} profile=#{@profile}"
          if async
            execute_post_provider_steps_mixed
          else
            skipped = []
            POST_PROVIDER_STEPS.each do |step|
              if Legion::LLM::Inference::Profile.skip?(@profile, step)
                skipped << step
                next
              end

              execute_step(step) { send(:"step_#{step}") }
            end
            if skipped.any?
              log.debug "[llm][executor] action=post_provider_steps.complete executed=#{POST_PROVIDER_STEPS.size - skipped.size} skipped=#{skipped.size} skipped_steps=#{skipped.join(',')}"
            else
              log.debug '[llm][executor] action=post_provider_steps.complete'
            end
          end
        end

        def execute_post_provider_steps_mixed
          POST_PROVIDER_STEPS.each do |step|
            next if Legion::LLM::Inference::Profile.skip?(@profile, step)
            next if ASYNC_SAFE_STEPS.include?(step) || step == :post_response

            execute_step(step) { send(:"step_#{step}") }
          end

          # Audit the final envelope after normalization, metering and context
          # storage, as the old async path did, without optional admission.
          execute_step(:post_response) { step_post_response } unless Legion::LLM::Inference::Profile.skip?(@profile, :post_response)

          async_steps = ASYNC_SAFE_STEPS.reject { |step| Legion::LLM::Inference::Profile.skip?(@profile, step) }
          async_steps.delete(:knowledge_capture) unless knowledge_capture_requested?
          return if async_steps.empty?

          # Prompt audit and metering stay outside optional-work admission.
          # Only capture runs here; its I/O must not enqueue a second job.
          @_response_timeline_snapshot = @timeline.events.dup.freeze
          @_response_warnings_snapshot = @warnings.dup.freeze
          @_response_participants_snapshot = @timeline.participants.dup.freeze
          profile = @profile
          accepted = Legion::LLM::Inference::Background.post(workload: :post_steps) do
            async_steps.each do |step|
              next if Legion::LLM::Inference::Profile.skip?(profile, step)

              send(:"step_#{step}", async: false)
            end
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.async_post_steps', steps: async_steps)
          end
          return if accepted

          @warnings << 'optional post-response capture skipped: background executor unavailable'
          @_response_warnings_snapshot = @warnings.dup.freeze
        end

        private :execute_post_provider_steps_mixed

        def async_post_enabled?
          Legion::Settings[:llm][:pipeline_async_post_steps] == true
        end

        private :async_post_enabled?

        def normalize_message_content(content)
          return content if content.nil? || content.is_a?(String)
          return content unless content.is_a?(Array)

          text_parts = content.filter_map do |b|
            next unless (b[:type] || b['type']).to_s == 'text'

            b[:text] || b['text']
          end
          text_parts.empty? ? nil : text_parts.join("\n\n")
        end

        def emit_tool_call_event(tool_call, round, source: nil, metadata: {})
          tc_id   = tool_call_field(tool_call, :id)
          tc_name = tool_call_field(tool_call, :name)
          tc_args = tool_call_field(tool_call, :arguments)
          started_at = Time.now

          # G3: the pending tool history carries Canonical::ToolCall — the
          # response exit and the client edge share one tool-call type. The
          # daemon-internal routing source hash folds to the canonical
          # dispatch-type enum at this boundary (canonical_source_symbol).
          typed_call = Legion::Extensions::Llm::Canonical::ToolCall.build(
            name: tc_name, id: tc_id, arguments: tc_args,
            source: canonical_source_symbol(source),
            exchange_id: @exchange_id, started_at: started_at, metadata: metadata
          )

          log.debug("[pipeline][tool-call] action=emit round=#{round} id=#{tc_id} tool=#{tc_name}")
          log.info("[pipeline][tool-call] round=#{round} id=#{tc_id} tool=#{tc_name}")

          @pending_tool_history_mutex.synchronize do
            pending_index = @pending_tool_history.size
            @pending_tool_history << {
              tool_call_id:  tc_id,
              pending_index: pending_index,
              submission:    @submitted_attempts,
              tool_name:     tc_name,
              args:          tc_args,
              result:        nil,
              error:         false,
              runner_key:    nil,
              typed_call:    typed_call
            }
            Thread.current[:legion_current_tool_history_index] = pending_index
          end

          Thread.current[:legion_current_tool_call_id] = tc_id
          Thread.current[:legion_current_tool_name] = tc_name
          Thread.current[:legion_current_tool_started_at] = started_at

          deliver_tool_event do
            @stream_observer&.server_tool_started(tool_call: typed_call)
            @tool_event_handler&.call(
              type: :tool_call, tool_call_id: tc_id, tool_name: tc_name,
              arguments: tc_args, round: round, started_at: started_at
            )
          end
          typed_call
        end

        def emit_tool_result_event(tool_result)
          tc_id      = tool_result.respond_to?(:tool_call_id) ? tool_result.tool_call_id : Thread.current[:legion_current_tool_call_id]
          tc_name    = tool_result.respond_to?(:tool_name)    ? tool_result.tool_name    : Thread.current[:legion_current_tool_name]
          started_at = tool_result.respond_to?(:started_at)   ? tool_result.started_at   : Thread.current[:legion_current_tool_started_at]
          finished_at = Time.now
          raw = tool_result.respond_to?(:result) ? tool_result.result : tool_result
          status = tool_result.respond_to?(:status) ? tool_result.status : nil
          duration_ms = started_at ? ((finished_at - started_at) * 1000).round : nil

          result_str = (raw.is_a?(String) ? raw : raw.to_s)
          result_str = result_str.encode('UTF-8', invalid: :replace, undef: :replace, replace: '�') unless result_str.valid_encoding?
          result_str = result_str.delete("\x00")
          is_error = status.to_s == 'error' || (raw.is_a?(Hash) && (raw[:error] || raw['error']) ? true : false)

          completed_call = @pending_tool_history_mutex.synchronize do
            index = Thread.current[:legion_current_tool_history_index]
            entry = if index
                      @pending_tool_history[index]
                    else
                      @pending_tool_history.find { |e| e[:tool_call_id] == tc_id && e[:result].nil? }
                    end
            unless entry && entry[:tool_call_id] == tc_id && entry[:result].nil? && (!entry[:tool_name] || entry[:tool_name] == tc_name)
              raise Legion::LLM::PipelineError.new('Tool result does not match a pending invocation', step: :tool_calls)
            end

            entry[:result] = result_str
            entry[:error]  = is_error
            if entry[:typed_call]
              entry[:typed_call] = entry[:typed_call].with_result(
                result:      result_str,
                status:      is_error ? :error : :success,
                duration_ms: duration_ms,
                finished_at: finished_at
              )
            end
          end

          log.debug("[pipeline][tool-result] action=emit id=#{tc_id} tool=#{tc_name} status=#{is_error ? :error : :success} duration_ms=#{duration_ms}")
          log.info("[pipeline][tool-result] id=#{tc_id} tool=#{tc_name} duration_ms=#{duration_ms}")

          publish_tool_audit(tc_id, tc_name, result_str, is_error, duration_ms, started_at, finished_at)
          deliver_tool_event do
            @tool_event_handler&.call(
              type: :tool_result, tool_call_id: tc_id, tool_name: tc_name,
              result: result_str[0, Legion::Settings[:llm][:compliance][:tool_audit_result_max_chars]], result_size: result_str.bytesize, status: is_error ? :error : :success,
              started_at: started_at, finished_at: finished_at, duration_ms: duration_ms
            )
            @stream_observer&.server_tool_completed(tool_call: completed_call)
          end
        end

        def publish_tool_audit(tc_id, tc_name, result_str, is_error, duration_ms, started_at, finished_at)
          @deferred_tool_audits << {
            tc_id: tc_id, tc_name: tc_name, result_str: result_str,
            is_error: is_error, duration_ms: duration_ms,
            started_at: started_at, finished_at: finished_at
          }
        end

        def flush_deferred_tool_audits
          return if @deferred_tool_audits.empty?

          result_limit = Legion::Settings[:llm][:compliance][:tool_audit_result_max_chars]
          raise ArgumentError, 'llm.compliance.tool_audit_result_max_chars must be a nonnegative integer' unless result_limit.is_a?(Integer) && result_limit >= 0

          audits = @deferred_tool_audits.dup
          @deferred_tool_audits.clear

          references = { request_id: @request.id, conversation_id: @request.conversation_id || @response_conversation_id, exchange_id: @exchange_id }
          references.merge!(Legion::LLM::Inference::AuditPublisher.execution_references(request: @request, execution_id: @execution_request_id))
          caller_data     = @request.caller
          classification  = @request.classification
          tracing         = @tracing

          Concurrent::Promises.future do
            audits.each_with_index do |audit, position|
              event = {
                **references,
                tool_name:      audit[:tc_name],
                tool_call:      {
                  id:          audit[:tc_id],
                  index:       position + 1,
                  name:        audit[:tc_name],
                  source:      audit[:source],
                  status:      audit[:status] || (audit[:is_error] ? :error : :success),
                  duration_ms: audit[:duration_ms],
                  started_at:  audit[:started_at],
                  finished_at: audit[:finished_at]
                }.compact,
                result:         audit[:result_str]&.[](0, result_limit),
                caller:         caller_data,
                classification: classification,
                tracing:        tracing,
                timestamp:      audit[:finished_at] || audit[:started_at],
                request_type:   'tool'
              }.compact
              Legion::LLM::Audit.emit_tools(event)
            rescue StandardError => e
              Legion::Logging.log.warn("[llm][pipeline] publish_tool_audit failed tool=#{audit[:tc_name]}: #{e.message} — spooling")
              spool_failed_tool_audit(event)
            end
          end
        end

        def spool_failed_tool_audit(event)
          spoolable = (event || {}).merge(event_type: 'tool_audit', spooled_at: Time.now.iso8601)
          Legion::LLM::Metering.send(:spool_event, spoolable)
        rescue StandardError => e
          Legion::Logging.log.warn("[llm][pipeline] spool_failed_tool_audit failed: #{e.message}")
        end

        def tool_call_field(tool_call, field)
          return tool_call.public_send(field) if tool_call.respond_to?(field)

          tool_call[field]
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.pipeline.tool_call_field', field: field)
          nil
        end

        def execute_step(name, &block)
          started_at = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          log_step_debug(name, :enter)
          unless pipeline_spans_enabled?
            begin
              result = block.call
              log_step_debug(name, :complete, duration_ms: elapsed_monotonic_ms(started_at))
              return result
            rescue StandardError => e
              log_step_info(name, :failed, error_class: e.class.name)
              raise
            end
          end

          block_called = false
          begin
            result = Legion::Telemetry.with_span("pipeline.#{name}", kind: :internal) do |span|
              block_called = true
              step_result = block.call
              annotate_span(span, name)
              step_result
            end
            log_step_debug(name, :complete, duration_ms: elapsed_monotonic_ms(started_at))
            result
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.with_step_span', step: name, block_called: block_called)
            log_step_info(name, :failed, error_class: e.class.name)
            raise if block_called

            fallback_result = block.call
            log_step_debug(name, :complete_after_span_failure, duration_ms: elapsed_monotonic_ms(started_at))
            fallback_result
          end
        end

        def elapsed_monotonic_ms(started_at)
          ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started_at) * 1000).round
        end

        def telemetry_enabled?
          !!(defined?(Legion::Telemetry) &&
            Legion::Telemetry.respond_to?(:enabled?) &&
            Legion::Telemetry.enabled?)
        end

        def pipeline_spans_enabled?
          return false unless telemetry_enabled?

          Legion::Settings[:llm][:telemetry][:pipeline_spans] != false
        end

        def annotate_span(span, step_name)
          return unless span.respond_to?(:set_attribute)

          attrs = Steps::SpanAnnotator.attributes_for(step_name, audit: @audit, enrichments: @enrichments)
          attrs.each { |key, val| span.set_attribute(key, val) unless val.nil? }
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.pipeline.annotate_span', step: step_name)
          nil
        end

        def annotate_top_level_span(steps_executed:, steps_skipped:)
          return unless telemetry_enabled?
          return unless Legion::Telemetry.respond_to?(:current_span)

          span = Legion::Telemetry.current_span
          return unless span.respond_to?(:set_attribute)

          span.set_attribute('legion.pipeline.steps_executed', steps_executed)
          span.set_attribute('legion.pipeline.steps_skipped', steps_skipped)

          cost_entry = @audit[:'billing:budget_check'] || @audit[:'provider:response']
          if cost_entry.is_a?(Hash) && (cost = cost_entry.dig(:data, :estimated_cost_usd) || cost_entry[:estimated_cost_usd])
            span.set_attribute('gen_ai.usage.cost_usd', cost)
          end

          routing_entry = @audit[:'routing:provider_selection']
          if routing_entry.is_a?(Hash) && (data = routing_entry[:data])
            span.set_attribute('routing.strategy', data[:strategy].to_s) if data[:strategy]
            span.set_attribute('routing.tier', data[:tier].to_s) if data[:tier]
          end
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.pipeline.annotate_top_level_span')
          nil
        end

        def step_response_normalization
          # Normalize enrichment keys to consistent string "source:type" format
          normalized = {}
          @enrichments.each do |key, value|
            normalized[key.to_s] = value
          end
          @enrichments = normalized
        end

        def step_metering
          @extracted_tokens ||= extract_tokens
          input_tokens  = @extracted_tokens.respond_to?(:input_tokens)  ? @extracted_tokens.input_tokens.to_i  : 0
          output_tokens = @extracted_tokens.respond_to?(:output_tokens) ? @extracted_tokens.output_tokens.to_i : 0
          tier = @resolved_tier || @audit.dig(:'routing:provider_selection', :data, :tier)
          latency_ms = if @timestamps[:provider_start] && @timestamps[:provider_end]
                         ((@timestamps[:provider_end] - @timestamps[:provider_start]) * 1000).round
                       else
                         0
                       end
          wall_clock_ms = if @timestamps[:received]
                            ((Time.now - @timestamps[:received]) * 1000).round
                          else
                            0
                          end
          agent = request_agent_context
          accounting = submission_accounting
          cost_usd = if accounting
                       accounting[:cost_usd]
                     else
                       @audit.dig(:'provider:response', :data, :estimated_cost_usd) || estimate_cost(input_tokens, output_tokens)
                     end
          log.debug("[pipeline][metering] action=build provider=#{@resolved_provider} model=#{@resolved_model} input=#{input_tokens} output=#{output_tokens}")
          capture_content = metering_capture_content?
          attempts = @route_attempts.map do |attempt|
            attempt.slice(:provider, :provider_instance, :model, :tier, :operation, :dispatch_path, :status)
          end
          routing = {
            provider_instance:     @resolved_instance,
            dispatch_path:         attempts.last&.dig(:dispatch_path),
            route_attempts:        attempts.size,
            route_attempt_details: attempts
          }
          reason = @raw_response.is_a?(Legion::Extensions::Llm::Canonical::Response) ? @raw_response.stop_reason : nil
          outcome = Legion::LLM::Inference::AuditPublisher.terminal_failure(reason: reason, submitted: @submitted_attempts.to_i.positive?)
          event = Legion::LLM::Inference::Steps::Metering.build_event(
            provider:           @resolved_provider,
            model_id:           @resolved_model,
            offering_id:        @resolved_offering_id,
            offering_metadata:  @resolved_offering_metadata,
            tier:               tier,
            request_type:       if @request.respond_to?(:request_type)
                                  @request.request_type
                                else
                                  (@request.respond_to?(:metadata) && @request.metadata.is_a?(Hash) ? (@request.metadata[:task] || @request.metadata[:request_type] || 'chat') : 'chat')
                                end,
            input_tokens:       input_tokens,
            output_tokens:      output_tokens,
            thinking_tokens:    provider_thinking_tokens_for_accounting,
            reported_usage:     @answer_cache_producer ? {} : accounting&.fetch(:tokens),
            latency_ms:         latency_ms,
            wall_clock_ms:      wall_clock_ms,
            cost_usd:           cost_usd,
            request_id:         @execution_request_id || @request.id,
            conversation_id:    response_conversation_id,
            correlation_id:     @tracing&.dig(:correlation_id),
            caller:             @request.caller,
            identity:           metering_identity,
            billing:            @request.billing,
            agent_id:           agent[:id],
            task_id:            agent[:task_id],
            routing_reason:     @audit.dig(:'routing:provider_selection', :data, :reason),
            messages:           capture_content ? @request.messages : nil,
            response_content:   capture_content ? extract_response_content : nil,
            response_thinking:  capture_content ? extract_thinking : nil,
            context_accounting: finalize_context_accounting.merge(accounting ? accounting[:context] : {}),
            **routing, **outcome
          )
          if @answer_cache_producer
            event[:cache_hit] = true
            event[:provider_submitted] = @submitted_attempts.to_i.positive?
            event[:cost_usd] = 0 unless event[:provider_submitted]
          end
          event.merge!(Legion::LLM::Inference::AuditPublisher.execution_references(request: @request, execution_id: @execution_request_id))
          @meter_publication_started = true
          Steps::Metering.publish_or_spool(event)
          flush_deferred_tool_audits
        rescue StandardError => e
          @warnings << "metering error: #{e.message}"
          handle_exception(e, level: :warn, operation: 'llm.pipeline.step_metering')

          # Attempt to spool the event so billing isn't lost even if publish fails.
          begin
            Legion::LLM::Metering.spool_event(event) if event
          rescue StandardError => spool_e
            handle_exception(spool_e, level: :error, operation: 'llm.pipeline.step_metering.spool_fallback')
          end
        end

        # M8: the metering stream (RMQ + JSONL spool) is a raw-content
        # compliance sink. Request messages, response content, and response
        # thinking flow into metering events only when the operator opts
        # into raw capture (llm.metering.capture_mode: :raw) AND the request
        # is not privacy-classified — a privacy-classified request never
        # emits raw content, regardless of capture mode. Tokens, cost, and
        # routing always flow.
        def metering_capture_content?
          return false unless metering_capture_mode? == :raw

          !metering_capture_privacy_blocked?
        end

        def metering_capture_mode?
          Legion::Settings.dig(:llm, :metering, :capture_mode)&.to_sym || :metadata_only
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.pipeline.metering_capture_mode')
          :metadata_only
        end

        # Checks the declared classification and the post-scan effective
        # state (the classification scan can upgrade the level above the
        # declared one).
        def metering_capture_privacy_blocked?
          classification = @request.classification
          scan = @audit.dig(:'classification:scan', :data)
          return false unless classification.is_a?(Hash) || scan.is_a?(Hash)

          declared_blocked = classification.is_a?(Hash) &&
                             (classification[:privacy]&.to_sym == :strict ||
                              classification[:level]&.to_sym == :restricted ||
                              classification[:contains_phi] || classification[:contains_pii])
          scan_blocked = scan.is_a?(Hash) &&
                         (scan[:effective]&.to_sym == :restricted ||
                          scan[:contains_phi] || scan[:contains_pii])
          declared_blocked || scan_blocked
        end

        def estimate_cost(input_tokens, output_tokens)
          model_id = metering_model_id
          if (input_tokens + output_tokens).zero? && model_id
            log.warn(
              "[llm][metering] zero_tokens request_id=#{@request.id} " \
              "provider=#{@resolved_provider || 'none'} model=#{model_id} cost_estimate_skipped=true"
            )
            return nil
          end

          estimated = Legion::LLM::Metering::Pricing.estimate(
            model_id: model_id, input_tokens: input_tokens, output_tokens: output_tokens
          )
          if estimated.nil? && model_id
            log.warn(
              "[llm][metering] cost_estimate_unavailable request_id=#{@request.id} " \
              "provider=#{@resolved_provider || 'none'} model=#{model_id}"
            )
          end
          estimated
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: 'llm.pipeline.estimate_cost')
          nil
        end

        def request_agent_context
          direct_agent = normalize_agent_context(@request.agent)
          return direct_agent unless direct_agent.empty?

          caller = @request.caller
          return {} unless caller.is_a?(Hash)

          normalize_agent_context(caller[:agent] || caller['agent'])
        end

        def normalize_agent_context(value)
          return {} unless value.is_a?(Hash)

          value.transform_keys { |key| key.respond_to?(:to_sym) ? key.to_sym : key }
        end

        def metering_identity
          return Legion::LLM::PublisherIdentity.current unless @request.caller.is_a?(Hash) && @request.caller.any?

          @request.caller
        end

        def step_context_store
          conv_id = Legion::LLM::Inference::Conversation.history_key(request: @request)
          return unless conv_id

          @protected_conversation_context ||= gaia_guidance_dispatched? if conv_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)
          assistant = nil
          response_text = canonical_response_text(@raw_response)
          if response_text && !response_text.empty?
            tokens = @extracted_tokens || extract_tokens
            assistant = Legion::Extensions::Llm::Canonical::Message.build(
              role: :assistant, content: response_text,
              provider: @resolved_provider, model: @resolved_model,
              input_tokens: tokens.respond_to?(:input_tokens) ? tokens.input_tokens : nil,
              output_tokens: tokens.respond_to?(:output_tokens) ? tokens.output_tokens : nil
            )
          end
          client_calls = pending_client_calls
          # Direct Ruby callers return the result without a Rack write callback.
          http = @request.caller.is_a?(Hash) && @request.caller[:path]
          receipt = Legion::LLM::Inference::Conversation.ingest_turn(
            conversation_id: conv_id, messages: journal_input, history_mode: @replayed_continuation ? :replay : @request.history_mode,
            protected_context: @protected_conversation_context, submission: @history_submission, previous_delivery: http && @gaia_advisory_reference&.dig(:delivered),
            turn_context: gaia_context_for_history(pending: !client_calls.nil?),
            client_calls: client_calls, client_results: @client_results,
            generated_messages: context_store_generated_messages, assistant_message: assistant,
            task_id: @request.respond_to?(:task_id) ? @request.task_id : nil
          )
          # The owner may have deleted the conversation during generation.
          return if receipt.nil? && Legion::LLM::Inference::Conversation.tombstoned?(conversation_id: conv_id)

          if (@human_identity || receipt[:client_prompt_id]) && receipt[:assistant_message]
            prompt_id = receipt[:client_prompt_id] || receipt[:request_messages].last&.dig(:id) || receipt[:matched_message_ids].last
            target = { conversation_id: conv_id, generation: receipt.fetch(:generation), prompt_id: prompt_id,
                       message_id: receipt[:assistant_message].fetch(:id) }
            if receipt[:client_prompt_id]
              @plain_reply_target = target.merge(plain: true).freeze if @pending_tool_history.empty?
            else
              @rendered_reply_target = target.freeze if @pending_tool_history.any? { |row| row[:typed_call] }
              if @human_plain_text && @human_message.equal?(@request.messages.last) && @human_conversation_id == @request.conversation_id &&
                 @pending_tool_history.all? { |row| row[:typed_call]&.success? }
                plain = target.merge(plain: true)
                plain[:terminal_bytes] = response_text.bytesize if @request.stream && @rendered_reply_target
                @plain_reply_target = plain.freeze
              end
            end
          end
          trigger_async_curation(
            conversation_id: conv_id, turn_messages: receipt[:request_messages] + receipt[:generated_messages],
            assistant_response: receipt[:assistant_message]&.dig(:content), generation: receipt[:generation]
          )
          log.debug("[pipeline][context_store] action=store conversation_id=#{conv_id} " \
                    "new_inputs=#{receipt[:request_messages].size} matched_inputs=#{receipt[:matched_message_ids].size} " \
                    "generated=#{receipt[:generated_messages].size} assistant=#{!receipt[:assistant_message].nil?}")
          @timeline.record(
            category: :internal, key: 'context:stored',
            direction: :internal, detail: "stored to #{conv_id}",
            from: 'pipeline', to: 'conversation_store'
          )
        end

        # Both loops append complete call/result pairs to the prepared input.
        # The final assistant reply is persisted separately by step_context_store.
        def context_store_generated_messages
          @generated_tool_messages || []
        end

        def trigger_async_curation(conversation_id:, turn_messages:, assistant_response:, generation:)
          Legion::LLM::Context::Curator.new(conversation_id: conversation_id)
                                       .curate_turn(turn_messages: turn_messages, assistant_response: assistant_response, generation: generation)
        rescue Legion::LLM::Inference::Conversation::InvariantError, Legion::LLM::Inference::Conversation::PendingArchiveError
          raise
        rescue StandardError => e
          @warnings << "context_curation trigger failed: #{e.message}"
          handle_exception(e, level: :warn, operation: 'llm.pipeline.trigger_async_curation', conversation_id: conversation_id)
        end

        def step_response_return
          populate_response_stats
          @delivery_receipt = @gaia_handoff && gaia_handoff_receipt
          return unless completed_human_response?

          fire_pipeline_observation if @human_observation[:observed] == true
          return unless gaia_guidance_dispatched?
          return if @gaia_advisory_reference[:delivered]

          applied = @gaia_projection.slice(:adjustment_ids, :behavioral_synapse_ids, :trace_ids, :context_key)
          applied[:conversation_id] = @human_conversation_id
          applied[:exchange_id] = @human_exchange_id
          @delivery_receipt = { advisory_id: @gaia_projection.fetch(:advisory_id), identity: @human_identity, applied: applied.freeze }.freeze
        end

        def populate_response_stats
          @applied_signals[:response_stats] = {
            output_tokens:   @extracted_tokens.respond_to?(:output_tokens) ? @extracted_tokens.output_tokens.to_i : 0,
            provider:        @resolved_provider,
            model:           @resolved_model,
            tier:            @resolved_tier,
            latency_ms:      if @timestamps&.dig(:provider_start) && @timestamps[:provider_end]
                               ((@timestamps[:provider_end] - @timestamps[:provider_start]) * 1000).round
                             else
                               0
                             end,
            exchange_id:     @exchange_id,
            conversation_id: @request.conversation_id
          }
        end

        def fire_pipeline_observation
          return unless defined?(Legion::Gaia.observe_from_pipeline) && defined?(Legion::Gaia.started?) && Legion::Gaia.started?

          Legion::Gaia.observe_from_pipeline(
            caller:          { requested_by: { type: :human, principal_id: @human_identity } },
            conversation_id: @human_conversation_id,
            exchange_id:     @human_exchange_id
          )
        rescue IOError, SystemCallError, RuntimeError => e
          handle_exception(e, level: :warn, operation: 'llm.pipeline.response_return.observe_pipeline')
        end

        def completed_human_response?
          return false unless @human_identity && @human_exchange_id

          completed_plain_response?
        end

        def completed_plain_response?
          successful_provider_response? && %i[end_turn stop_sequence].include?(@raw_response.stop_reason) && !@raw_response.text.to_s.strip.empty? && !@raw_response.tool_call?
        end

        def successful_provider_response?
          return false unless @route_attempts.last&.fetch(:status) == :success && @raw_response.is_a?(Legion::Extensions::Llm::Canonical::Response)
          return false if @enrichments.key?('debate:result')

          # Provider prompt-token reuse is still a fresh answer. Replayed
          # responses and incomplete or synthetic results are not deliveries.
          @raw_response.metadata.none? do |key, value|
            value && %w[cache_hit cached_response fallback cancelled partial error refusal].include?(key.to_s)
          end
        end

        def gaia_guidance_dispatched?
          @gaia_rendered && @gaia_projection && @cached_injected_system.equal?(@gaia_injected_system)
        end

        def finalize_context_accounting
          # Prompt audit and metering can run in either order. Reconcile once.
          return @finalized_context_accounting if @finalized_context_accounting

          tokens = @context_accounting[:tokens]
          tokens[:request_message_estimated_tokens] = ContextAccounting.estimate_message_tokens(@request.messages) + @gaia_turn_tokens.to_i

          # Loaded history and retrieval are diagnostics. The projected text
          # already contains the portions retained after curation and replay.
          text_estimate = @submitted_text_tokens || (tokens[:request_message_estimated_tokens] + tokens[:system_prompt_estimated_tokens].to_i)
          final_estimate = text_estimate + tokens[:tool_definition_estimated_tokens].to_i
          tokens[:final_context_estimated_tokens] = final_estimate

          provider_input = provider_input_tokens_for_accounting
          provider_cached = provider_cached_input_tokens_for_accounting
          provider_cache_creation = provider_cache_creation_tokens_for_accounting
          provider_thinking = provider_thinking_tokens_for_accounting
          if provider_input.positive? || provider_cached.positive? || provider_cache_creation.positive? || provider_thinking.positive?
            @context_accounting[:status] = :provider_reconciled
            @context_accounting[:reconciliation] = {
              provider_input_tokens:          provider_input,
              provider_cached_input_tokens:   provider_cached,
              provider_cache_creation_tokens: provider_cache_creation,
              provider_thinking_tokens:       provider_thinking,
              estimated_input_tokens:         final_estimate,
              delta_tokens:                   provider_input - final_estimate
            }
            @context_accounting[:events] << ContextAccounting.event(
              event_type:    :provider_reconciliation,
              component:     :provider_input,
              before_tokens: final_estimate,
              after_tokens:  provider_input
            )
          end

          @finalized_context_accounting = @context_accounting
        end

        def provider_input_tokens_for_accounting
          @extracted_tokens ||= extract_tokens
          return @extracted_tokens.input_tokens.to_i if @extracted_tokens.respond_to?(:input_tokens)

          0
        end

        def provider_cached_input_tokens_for_accounting
          @extracted_tokens ||= extract_tokens
          return @extracted_tokens.cache_read_tokens.to_i if @extracted_tokens.respond_to?(:cache_read_tokens)
          return @extracted_tokens.cached_input_tokens.to_i if @extracted_tokens.respond_to?(:cached_input_tokens)

          0
        end

        def provider_cache_creation_tokens_for_accounting
          @extracted_tokens ||= extract_tokens
          return @extracted_tokens.cache_write_tokens.to_i if @extracted_tokens.respond_to?(:cache_write_tokens)
          return @extracted_tokens.cache_creation_tokens.to_i if @extracted_tokens.respond_to?(:cache_creation_tokens)

          0
        end

        def provider_thinking_tokens_for_accounting
          @extracted_tokens ||= extract_tokens
          return @extracted_tokens.thinking_tokens.to_i if @extracted_tokens.respond_to?(:thinking_tokens)

          0
        end

        def build_response
          @extracted_tokens ||= extract_tokens

          # L4/G3: @raw_response is the canonical provider response — its
          # .text is the client-visible content. There is no `.to_s`
          # fallback: a value that cannot yield text is a contract fault
          # (canonical_response_text raises), never a Ruby inspect string
          # leaked to the client.
          content = canonical_response_text(@raw_response).to_s

          # G3: the envelope's message member is the canonical response's
          # rendering projection — built directly from canonical members,
          # no legacy Types::Message re-wrap at the exit.
          msg = {
            role:            :assistant,
            content:         content,
            provider:        @resolved_provider,
            model:           @resolved_model,
            input_tokens:    @extracted_tokens.respond_to?(:input_tokens) ? @extracted_tokens.input_tokens : nil,
            output_tokens:   @extracted_tokens.respond_to?(:output_tokens) ? @extracted_tokens.output_tokens : nil,
            conversation_id: @request.conversation_id
          }.compact

          @timestamps[:returned] = Time.now

          timeline_events = @_response_timeline_snapshot || @timeline.events
          timeline_parts = @_response_participants_snapshot || @timeline.participants
          warnings_snapshot = @_response_warnings_snapshot || @warnings

          log.debug("[pipeline][build_response] action=build request_id=#{@request.id} provider=#{@resolved_provider} model=#{@resolved_model}")

          # Synchronous delivery attribution hook (H2-llm)
          # Records what signals (GAIA hints, role mappings, etc) were actually applied to the final route.
          emit_final_delivery_attribution

          audit = @audit.merge(context_accounting: finalize_context_accounting).merge(execution_observations)
          # The public token envelope supplies zero defaults. Structured callers
          # need to distinguish an omitted counter from a provider reporting zero.
          if @submission_lanes && @request.response_format.is_a?(Hash) && @request.response_format[:type] == :json_schema
            audit[:terminal_usage] = reported_usage(submissions: [{ tokens: @usage_by_submission&.dig(@submitted_attempts) }])
          end

          Response.build(
            request_id:      @request.id,
            conversation_id: response_conversation_id,
            message:         msg,
            routing:         build_response_routing,
            tokens:          build_response_tokens,
            thinking:        extract_thinking,
            stop:            extract_stop_reason,
            tools:           response_tool_calls,
            stream:          @request.stream == true,
            cache:           build_response_cache,
            cost:            estimate_response_cost,
            timestamps:      @timestamps,
            enrichments:     @enrichments,
            audit:           audit,
            timeline:        timeline_events,
            participants:    timeline_parts,
            warnings:        warnings_snapshot,
            tracing:         @tracing,
            caller:          @request.caller,
            classification:  @request.classification,
            billing:         @request.billing,
            test:            @request.test,
            quality:         @confidence_score&.to_h,
            features:        build_response_features
          )
        end

        def emit_final_delivery_attribution
          keys = @applied_signals.is_a?(Hash) ? @applied_signals[:envelope_keys] : []
          return if keys.nil? || keys.empty?

          log.info("[pipeline][attribution] action=emit_final_delivery signals=#{keys.join(',')}")
          @audit[:'delivery:attribution'] = {
            applied_signals: @applied_signals,
            timestamp:       Time.now
          }
        end

        def requested_deferred_tool_names
          return [] unless @request.respond_to?(:metadata)

          metadata = @request.metadata || {}
          requested = metadata[:requested_tools] || metadata['requested_tools'] || []
          return [] if Array(requested).empty?

          names = registry_tool_snapshot.fetch(:names)
          Array(requested).map { |name| names.fetch(name.to_s) { name.to_s.tr('.', '_') } }.reject(&:empty?)
        end

        def build_response_routing
          routing = {
            provider: @resolved_provider,
            instance: @resolved_instance,
            model:    @resolved_model,
            tier:     @resolved_tier
          }.compact
          routing[:offering_id] = @resolved_offering_id if @resolved_offering_id
          routing[:offering_metadata] = @resolved_offering_metadata if @resolved_offering_metadata&.any?

          if @raw_response.is_a?(Legion::Extensions::Llm::Canonical::Response)
            revision = @raw_response.routing[:model_revision]
            routing[:model_revision] = revision.strip if revision.is_a?(String) && !revision.strip.empty?
          end

          routing_audit = @audit[:'routing:provider_selection']
          if routing_audit.is_a?(Hash) && routing_audit[:data].is_a?(Hash)
            routing[:strategy] = routing_audit[:data][:strategy]
            routing[:tier]   ||= routing_audit[:data][:tier]
          end

          routing[:escalated] = @escalation_history.size > 1
          routing[:escalation_chain] = @escalation_history if @escalation_history.any?
          if @route_attempts.any?
            routing[:route_attempts] = @route_attempts.dup
            routing[:dispatch_path] = @route_attempts.last[:dispatch_path]
          end

          routing[:latency_ms] = ((@timestamps[:provider_end] - @timestamps[:provider_start]) * 1000).round if @timestamps[:provider_start] && @timestamps[:provider_end]

          routing
        end

        def build_response_tokens
          tokens = @extracted_tokens
          return tokens unless tokens.respond_to?(:input_tokens)

          input  = tokens.input_tokens.to_i
          output = tokens.output_tokens.to_i
          result = {
            input_tokens:       input,
            output_tokens:      output,
            # Backwards-compatible aliases used by token_value/inference_token_value helpers
            input:              input,
            output:             output,
            cache_read_tokens:  tokens.respond_to?(:cache_read_tokens) ? tokens.cache_read_tokens.to_i : 0,
            cache_write_tokens: tokens.respond_to?(:cache_write_tokens) ? tokens.cache_write_tokens.to_i : 0,
            total:              input + output
          }

          # Preserve canonical accounting; client translators own wire spellings.
          result[:thinking_tokens] = tokens.thinking_tokens if tokens.respond_to?(:thinking_tokens) && !tokens.thinking_tokens.nil?

          context_window = @resolved_offering_metadata&.dig(:limits, :context_window) ||
                           @resolved_offering_metadata&.dig(:context_window)
          if context_window&.to_i&.positive?
            result[:context_window] = context_window.to_i
            result[:utilization]    = (result[:input_tokens].to_f / context_window.to_i).round(4)
            result[:headroom]       = context_window.to_i - result[:input_tokens]
          end

          result
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: 'llm.pipeline.build_response_tokens')
          @extracted_tokens
        end

        # G3: the raw response is canonical — content and thinking are direct
        # member reads (the former .content/Hash[] duck-typing branches were
        # the split-world seam).
        def extract_response_content
          @raw_response&.text
        end

        def extract_thinking
          # G3: the envelope carries the provider's Canonical::Thinking
          # member directly — one thinking type from the provider boundary
          # through the client edge. (The legacy metadata[:thinking] Hash
          # fallback and the dead request-config attachment are gone.)
          @raw_response&.thinking
        end

        # G3: shared execution carries Canonical::Response — the text read is
        # the direct .text member. nil is "no response" (absent, not a
        # type) and projects to no content; any other object is a
        # split-world contract violation (a Hash raw response would leak its
        # inspect to the client — the L4 defect), so it raises instead of
        # duck-typing through Hash/.content branches.
        def canonical_response_text(response)
          return nil if response.nil?

          raise ArgumentError, "canonical_response_text expects Canonical::Response, got #{response.class}" unless response.is_a?(Legion::Extensions::Llm::Canonical::Response)

          response.text
        end

        def build_response_cache
          return { hit: true, replay: true, producer: @answer_cache_producer } if @answer_cache_producer

          return {} unless @extracted_tokens

          cache_read  = @extracted_tokens.respond_to?(:cache_read_tokens) ? @extracted_tokens.cache_read_tokens.to_i : 0
          cache_write = @extracted_tokens.respond_to?(:cache_write_tokens) ? @extracted_tokens.cache_write_tokens.to_i : 0
          return {} if cache_read.zero? && cache_write.zero?

          {
            read_tokens:  cache_read,
            write_tokens: cache_write,
            hit:          cache_read.positive?,
            strategy:     @request.respond_to?(:cache) ? @request.cache : nil
          }
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: 'llm.pipeline.build_response_cache')
          {}
        end

        def build_response_features
          features = {}
          features[:thinking]       = true if @request.thinking
          features[:streaming]      = true if @request.stream == true
          features[:tools]          = true if response_tool_calls&.any?
          features[:prompt_caching] = true if @extracted_tokens.respond_to?(:cache_read_tokens) &&
                                              (@extracted_tokens.cache_read_tokens.to_i.positive? ||
                                               @extracted_tokens.cache_write_tokens.to_i.positive?)
          features[:enrichments]    = true if @enrichments&.any?
          features.empty? ? nil : features
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: 'llm.pipeline.build_response_features')
          nil
        end

        # M7: the stop reason is exactly what the provider declared — a
        # canonical enum symbol, a tool/pause stop derived from pending tool
        # calls, or nil (absent). Nothing here fabricates :end_turn: an
        # absent stop is nil (the client edge renders absence distinctly
        # from a provider-declared completion), and a read fault is nil
        # with a loud log, never a clean-completion stand-in.
        def extract_stop_reason
          raw_tool_calls = @raw_response.respond_to?(:tool_calls) ? @raw_response.tool_calls : nil
          reason = @raw_response.stop_reason&.to_sym if @raw_response.respond_to?(:stop_reason)
          reason = stop_reason_for_tool_calls(response_tool_calls) if reason.nil? && raw_tool_calls&.any?

          { reason: reason }
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.pipeline.extract_stop_reason')
          { reason: nil }
        end

        def stop_reason_for_tool_calls(tool_calls)
          return nil if tool_calls.empty?

          tool_calls.each do |tc|
            source = tc.source
            next unless source.is_a?(Hash)

            type = source[:type] || source['type']
            next unless %i[special registry extension].include?(type&.to_sym)

            # LegionIO tool: only return :pause_turn if it hasn't been executed yet.
            # If the tool already has a result, the server-side tool loop completed
            # and we should fall through to :end_turn.
            tc_result = tc.respond_to?(:result) ? tc.result : (tc[:result] || tc['result'])
            return :pause_turn if tc_result.nil?
          end

          # All LegionIO tools have results (already executed), or only
          # client-side tools remain — treat as normal tool_use for the client.
          :tool_use
        end

        def estimate_response_cost
          @extracted_tokens ||= extract_tokens
          # L5: no Hash-compat [] fallback — extract_tokens yields a typed
          # Usage or {} (no usage observed); non-typed shapes estimate zero.
          input  = @extracted_tokens.respond_to?(:input_tokens) ? @extracted_tokens.input_tokens : 0
          output = @extracted_tokens.respond_to?(:output_tokens) ? @extracted_tokens.output_tokens : 0
          return {} unless @resolved_model && (input + output).positive?

          estimated = Legion::LLM::Metering::Pricing.estimate(
            model_id:      @resolved_model,
            input_tokens:  input,
            output_tokens: output
          )
          { estimated_usd: estimated, provider: @resolved_provider, model: @resolved_model }
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.pipeline.estimate_response_cost')
          {}
        end

        # Only the dispatcher can supply a server receipt. A later provider
        # round can reuse an ID without inheriting an earlier call's outcome.
        def response_tool_calls
          executed = @pending_tool_history.filter_map do |entry|
            call = entry[:typed_call]
            next unless call && %i[special registry extension mcp].include?(call.source)
            next unless call.success? || call.error?

            call
          end
          return executed unless @raw_response.respond_to?(:tool_calls)

          pending = Array(@raw_response.tool_calls).select do |call|
            call.source == :client && [nil, :pending].include?(call.status) && call.result.nil? && call.error.nil?
          end
          executed + pending
        end
      end
    end
  end
end
