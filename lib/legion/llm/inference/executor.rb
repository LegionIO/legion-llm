# frozen_string_literal: true

require 'concurrent'
require 'faraday'

require_relative '../publisher_identity'
require_relative '../tools/special'
require_relative '../tools/mcp_execution'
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

        # Internal handoff to the Rack response owner. Never serialize the
        # principal, scoped selection or its source IDs in an inference response.
        def delivery_receipt(**)
          return unless @delivery_receipt

          unless gaia_guidance_current?
            @delivery_receipt = nil
            return
          end

          prompt = @gaia_projection[:visible_prompt]
          return @delivery_receipt unless prompt

          # The provider's final answer and the client's renderer must agree.
          # The response body owner checks the write separately. No answer
          # text or renderer block is kept on the receipt.
          applied = @delivery_receipt.fetch(:applied)
          if block_given? && final_line?(text: @raw_response.text, line: prompt[:text]) && final_line?(text: yield, line: prompt[:text])
            visible = [prompt.fetch(:id)].freeze
            matched = applied.merge(adjustment_ids: (applied[:adjustment_ids] | visible).freeze, visible_adjustment_ids: visible)
            return @delivery_receipt.merge(applied: matched.freeze).freeze
          end

          @delivery_receipt if applied.values_at(:adjustment_ids, :behavioral_synapse_ids, :trace_ids).any?(&:any?)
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
          # Some HTTP clients repeat the thread ID as the request ID for
          # every submission. Allocate this execution's exchange before
          # preflight so all its records share one key, including retries.
          if request.caller.is_a?(Hash) && request.caller[:path] && request.conversation_id && request.id == request.conversation_id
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
          set_log_context
          Thread.current[:legion_llm_in_pipeline] = true
          log.debug "[llm][executor] action=call request_id=#{@request.id} profile=#{@profile}"
          execute_steps
          build_response
        rescue StandardError, NotImplementedError => e
          account_failed_execution(error: e)
          raise
        ensure
          Thread.current[:legion_llm_in_pipeline] = nil
          clear_log_context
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
          set_log_context
          Thread.current[:legion_llm_in_pipeline] = true
          log.debug "[llm][executor] action=stream_preflight request_id=#{@request.id} profile=#{@profile}"
          execute_pre_provider_steps
          @pre_provider_steps_done = true
          ssot_v3_stream_preflight
        rescue StandardError, NotImplementedError => e
          account_failed_execution(error: e)
          raise
        ensure
          Thread.current[:legion_llm_in_pipeline] = nil
          clear_log_context
        end

        def call_stream(stream_observer: nil, &block)
          @stream_observer = stream_observer
          return call unless block

          set_log_context
          Thread.current[:legion_llm_in_pipeline] = true
          log.debug "[llm][executor] action=call_stream request_id=#{@request.id} profile=#{@profile}"
          execute_pre_provider_steps unless @pre_provider_steps_done
          step_provider_call_stream(&block)
          execute_post_provider_steps
          build_response
        rescue StandardError, NotImplementedError => e
          account_failed_execution(error: e)
          raise
        ensure
          release_preflight_lease
          @stream_observer = nil
          Thread.current[:legion_llm_in_pipeline] = nil
          clear_log_context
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
          set_log_context
          Thread.current[:legion_llm_in_pipeline] = true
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
          account_failed_execution(error: e)
          raise
        ensure
          release_preflight_lease
          Thread.current[:legion_llm_in_pipeline] = nil
          @stream_observer = nil
          clear_log_context
        end

        private

        def set_log_context
          Thread.current[:legion_log_request_id] = @request.id
          Thread.current[:legion_log_conv_id] = @request.conversation_id
          Thread.current[:legion_log_exchange_id] = @exchange_id if @exchange_id
        end

        def clear_log_context
          Thread.current[:legion_log_request_id] = nil
          Thread.current[:legion_log_conv_id] = nil
          Thread.current[:legion_log_exchange_id] = nil
          Thread.current[:legion_log_chain_id] = nil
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

        def step_conversation_uuid
          if @request.conversation_id
            Thread.current[:legion_log_conv_id] = @request.conversation_id
            log.debug "[llm][executor] action=step_conversation_uuid existing=#{@request.conversation_id}"
            return
          end

          new_id = "conv_#{SecureRandom.hex(8)}"
          @request = @request.with(conversation_id: new_id)
          Thread.current[:legion_log_conv_id] = new_id
          log.debug "[llm][executor] action=step_conversation_uuid generated=#{new_id}"
        end

        def step_context_load
          conv_id = Legion::LLM::Inference::Conversation.history_key(request: @request)
          @context_accounting[:component_status][:context_load] = :observed
          return unless conv_id

          loaded_history = nil
          projection = nil
          Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conv_id, wait: false) do |snapshot|
            loaded_history = snapshot.messages
            curator = Legion::LLM::Context::Curator.new(conversation_id: conv_id)
            projection = context_history_projection(snapshot: snapshot, curator: curator, conversation_id: conv_id)
          end
          unless loaded_history
            snapshot = Legion::LLM::Inference::Conversation.read_snapshot(conversation_id: conv_id)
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
          history = reject_client_resent_history(projection[:messages])
          @enrichments['context:conversation_history'] = history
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

        # Drop stored-history messages the client already re-sent in
        # @request.messages, matched by (role, content-text) fingerprint. Prevents
        # the same turns reaching the provider twice (structured messages +
        # injected system text). See step_context_load.
        def reject_client_resent_history(history)
          resent = Array(@request.messages).to_set { |m| history_dedup_key(m) }
          Array(history).reject { |m| resent.include?(history_dedup_key(m)) }
        end

        def history_dedup_key(msg)
          role = msg.is_a?(Hash) ? (msg[:role] || msg['role']) : msg.role
          content = msg.is_a?(Hash) ? (msg[:content] || msg['content']) : msg.content
          [role.to_s, ContextAccounting.content_text(content).to_s.strip]
        end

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

        def dispatch_native_tool_call(tool_call, round)
          normalized_call = normalize_native_tool_call(tool_call)
          source = find_tool_source(normalized_call[:name])
          log.debug "[llm][executor] action=dispatch_native_tool_call round=#{round} tool=#{normalized_call[:name]} source_type=#{source[:type]}"
          emit_tool_call_event(normalized_call, round, source: source, metadata: Tools::MCPExecution.metadata_for(source))
          tool_exchange_id = Tracing.exchange_id
          result = Tools::MCPExecution.dispatch(
            tool_call:   normalized_call,
            source:      source,
            definition:  native_dispatch_tools[normalized_call[:name].to_sym],
            exchange_id: tool_exchange_id
          )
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
          Thread.current[:legion_current_tool_call_id] = nil
          Thread.current[:legion_current_tool_name] = nil
          Thread.current[:legion_current_tool_started_at] = nil
          Thread.current[:legion_current_tool_history_index] = nil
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
          if status.respond_to?(:to_sym) && status.to_sym == :error
            raw = Legion::LLM::Tools::Dispatcher.error_log_detail(result)
            return raw unless raw.to_s.empty?
          end

          raw = result[:result] || result[:content] || result[:error] ||
                result['result'] || result['content'] || result['error']
          raw.is_a?(String) ? raw : Legion::JSON.dump(raw || {})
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

          @stream_observer&.server_tool_started(tool_call: typed_call)
          @tool_event_handler&.call(
            type: :tool_call, tool_call_id: tc_id, tool_name: tc_name,
            arguments: tc_args, round: round, started_at: started_at
          )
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
            entry = @pending_tool_history.find { |e| e[:tool_call_id] == tc_id && e[:result].nil? }
            entry ||= @pending_tool_history[Thread.current[:legion_current_tool_history_index]]
            if entry
              entry[:result] = result_str.is_a?(String) ? result_str : result_str.to_s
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
          end

          log.debug("[pipeline][tool-result] action=emit id=#{tc_id} tool=#{tc_name} status=#{is_error ? :error : :success} duration_ms=#{duration_ms}")
          log.info("[pipeline][tool-result] id=#{tc_id} tool=#{tc_name} duration_ms=#{duration_ms}")

          @tool_event_handler&.call(
            type: :tool_result, tool_call_id: tc_id, tool_name: tc_name,
            result: result_str[0, Legion::Settings[:llm][:compliance][:tool_audit_result_max_chars]], result_size: result_str.bytesize, status: is_error ? :error : :success,
            started_at: started_at, finished_at: finished_at, duration_ms: duration_ms
          )

          publish_tool_audit(tc_id, tc_name, result_str, is_error, duration_ms, started_at, finished_at)
          @stream_observer&.server_tool_completed(tool_call: completed_call)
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

          request_id      = @execution_request_id || @request.id
          conversation_id = @request.conversation_id
          exchange_id     = @exchange_id
          caller_data     = @request.caller
          classification  = @request.classification
          tracing         = @tracing

          Concurrent::Promises.future do
            audits.each do |audit|
              event = {
                request_id:      request_id,
                conversation_id: conversation_id,
                exchange_id:     exchange_id,
                tool_name:       audit[:tc_name],
                tool_call:       {
                  id:          audit[:tc_id],
                  name:        audit[:tc_name],
                  source:      audit[:source],
                  status:      audit[:status] || (audit[:is_error] ? :error : :success),
                  duration_ms: audit[:duration_ms],
                  started_at:  audit[:started_at],
                  finished_at: audit[:finished_at]
                }.compact,
                result:          audit[:result_str]&.[](0, result_limit),
                caller:          caller_data,
                classification:  classification,
                tracing:         tracing,
                timestamp:       audit[:finished_at] || audit[:started_at],
                request_type:    'tool'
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
            reported_usage:     accounting&.fetch(:tokens),
            latency_ms:         latency_ms,
            wall_clock_ms:      wall_clock_ms,
            cost_usd:           cost_usd,
            request_id:         @execution_request_id || @request.id,
            conversation_id:    @request.conversation_id,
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
            **routing
          )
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
              output_tokens: tokens.respond_to?(:output_tokens) ? tokens.output_tokens : nil,
              tool_calls: tool_loop_final_tool_calls
            )
          end
          receipt = Legion::LLM::Inference::Conversation.ingest_turn(
            conversation_id: conv_id, messages: @request.messages, history_mode: @request.history_mode,
            protected_context: @protected_conversation_context,
            generated_messages: context_store_generated_messages, assistant_message: assistant,
            task_id: @request.respond_to?(:task_id) ? @request.task_id : nil
          )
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

        # Preserve the existing native-loop selection; journal only stored rows.
        def context_store_generated_messages
          return [] unless @tool_loop_messages

          @tool_loop_messages[@request.messages.size...-1] || []
        end

        # The owner projects final tool calls to the existing stored Hash shape.
        def tool_loop_final_tool_calls
          return nil if @tool_loop_messages.nil? || @tool_loop_messages.empty?

          last = @tool_loop_messages.last
          return nil unless last.is_a?(Legion::Extensions::Llm::Canonical::Message) && last.role.to_s == 'assistant'

          tool_calls = last.tool_calls
          return nil unless tool_calls && !tool_calls.empty?

          tool_calls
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
          @delivery_receipt = nil
          return unless completed_human_response?

          fire_pipeline_observation if @human_observation[:observed] == true
          return unless gaia_guidance_dispatched?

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
          return false unless @human_identity && @human_exchange_id && @route_attempts.last&.fetch(:status) == :success
          return false unless @raw_response.is_a?(Legion::Extensions::Llm::Canonical::Response)
          return false unless %i[end_turn stop_sequence].include?(@raw_response.stop_reason)
          return false if @raw_response.text.to_s.strip.empty? || @raw_response.tool_call? || @enrichments.key?('debate:result')

          # Provider prompt-token reuse is still a fresh answer. Replayed
          # responses and incomplete or synthetic results are not deliveries.
          @raw_response.metadata.none? do |key, value|
            value && %w[cache_hit cached_response fallback cancelled partial error refusal].include?(key.to_s)
          end
        end

        def gaia_guidance_dispatched?
          @gaia_rendered && @gaia_projection && @gaia_injected_system && @cached_injected_system.equal?(@gaia_injected_system)
        end

        def finalize_context_accounting
          tokens = @context_accounting[:tokens]
          tokens[:request_message_estimated_tokens] = ContextAccounting.estimate_message_tokens(@request.messages)

          final_estimate =
            tokens[:request_message_estimated_tokens].to_i +
            effective_history_tokens(tokens) +
            tokens[:rag_injected_estimated_tokens].to_i +
            tokens[:system_prompt_estimated_tokens].to_i +
            tokens[:tool_definition_estimated_tokens].to_i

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

          @context_accounting
        end

        def effective_history_tokens(tokens)
          loaded = tokens[:loaded_history_estimated_tokens].to_i
          saved = tokens[:curation_saved_estimated_tokens].to_i +
                  tokens[:archive_saved_estimated_tokens].to_i +
                  tokens[:stripped_thinking_estimated_tokens].to_i +
                  tokens[:context_window_saved_estimated_tokens].to_i
          [loaded - saved, 0].max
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

          Response.build(
            request_id:      @request.id,
            conversation_id: @request.conversation_id || "conv_#{SecureRandom.hex(8)}",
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
            audit:           @audit.merge(context_accounting: @context_accounting),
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
          Array(requested).map { |name| name.to_s.tr('.', '_') }.reject(&:empty?)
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

        def response_tool_calls
          raw_tool_calls = @raw_response.respond_to?(:tool_calls) ? @raw_response.tool_calls : nil
          current = raw_tool_calls&.any? ? build_response_tool_calls(raw_tool_calls) : []
          # Earlier server rounds remain visible when the last round asks the
          # client to execute a different tool. Execution IDs, not names, dedupe.
          executed = @pending_tool_history.filter_map { |entry| entry[:typed_call] }
                                          .select { |call| %i[special registry extension mcp].include?(call.source) && !call.result.nil? }
          executed_ids = executed.map(&:id)
          executed + current.reject { |call| executed_ids.include?(call.id) }
        end

        # G3: the response exit carries Canonical::ToolCall — one tool-call
        # type from execution through the client edge. Every source fallback
        # (response member, pending history, timeline) is the canonical
        # dispatch-type enum, so the strict build validates clean.
        def build_response_tool_calls(tool_calls)
          tool_timeline = build_tool_timeline_index

          # Track per-tool-name call order so each tool call maps to its timeline entry
          call_index = Hash.new(0)

          Array(tool_calls).map do |tool_call|
            tc_id   = tool_call_field(tool_call, :id)
            tc_name = tool_call_field(tool_call, :name)
            tc_args = tool_call_field(tool_call, :arguments) || {}

            call_index[tc_name] += 1
            entry_key = call_index[tc_name] > 1 ? "#{tc_name}:#{call_index[tc_name]}" : tc_name
            timeline_data = tool_timeline[entry_key] || tool_timeline[tc_name] || {}
            pending_data = pending_tool_call_data(tc_id, tc_name)

            # SSOT: executor resolves execution authority by tool NAME. The
            # provider may omit source (vLLM/qwen does); pending_data carries
            # source only if the tool loop already dispatched it; timeline_data
            # carries source_type only for tools the step_tool_calls step ran.
            # Final fallback: find_tool_source(tc_name) resolves from the
            # request's tool map (builtin → :client via canonical_source_symbol).
            source = canonical_source_symbol(
              tool_call_field(tool_call, :source) || pending_data[:source] || timeline_data[:source_type] || find_tool_source(tc_name)
            )

            # A client handoff must never inherit a result from a server
            # execution in a previous round.
            client_pending = source == :client

            Legion::Extensions::Llm::Canonical::ToolCall.build(
              name:        tc_name,
              id:          tc_id,
              arguments:   tc_args,
              exchange_id: tool_call_field(tool_call, :exchange_id) || pending_data[:exchange_id] || timeline_data[:exchange_id],
              source:      source,
              status:      client_pending ? nil : (tool_call_field(tool_call, :status) || pending_data[:status] || timeline_data[:status]),
              duration_ms: tool_call_field(tool_call, :duration_ms) || pending_data[:duration_ms] || timeline_data[:duration_ms],
              result:      client_pending ? nil : (tool_call_field(tool_call, :result) || pending_data[:result] || timeline_data[:result]),
              error:       client_pending ? nil : (tool_call_field(tool_call, :error) || pending_data[:error]),
              metadata:    (tool_call_field(tool_call, :metadata) || {}).merge(pending_data[:metadata] || {})
            )
          end
        end

        def pending_tool_call_data(tool_call_id, tool_name)
          entry = @pending_tool_history&.find do |candidate|
            candidate[:tool_call_id] == tool_call_id || candidate[:tool_name] == tool_name
          end
          return {} unless entry

          typed_call = entry[:typed_call]
          {
            exchange_id: typed_call&.exchange_id,
            source:      typed_call&.source,
            status:      typed_call&.status,
            duration_ms: typed_call&.duration_ms,
            result:      typed_call&.result || entry[:result],
            error:       typed_call&.error || (entry[:result] if entry[:error]),
            metadata:    typed_call&.metadata
          }.compact
        end

        # Reconstruct per-tool execution facts for the response exit. The
        # timeline carries the canonical dispatch-type enum under :source_type
        # (G3 — the response exit is canonical); the display string
        # (describe_tool_source) stays under :source for the native SSE surface.
        # A :passthrough dispatcher status means "not executed by the daemon"
        # and maps to nil (no canonical execution state), never to a
        # fabricated :success.
        def build_tool_timeline_index
          index = {}
          call_counts = Hash.new(0)
          @timeline.events.each do |event|
            key = event[:key]
            data = event[:data] || {}

            if key&.start_with?('tool:execute:')
              tool_name = key.sub('tool:execute:', '')
              call_counts[tool_name] += 1
              entry_key = call_counts[tool_name] > 1 ? "#{tool_name}:#{call_counts[tool_name]}" : tool_name
              index[entry_key] = {
                tool_name:   tool_name,
                exchange_id: event[:exchange_id],
                source_type: data[:source_type],
                status:      data[:status] == :passthrough ? nil : data[:status],
                duration_ms: event[:duration_ms]
              }
            elsif key&.start_with?('tool:result:')
              tool_name = key.sub('tool:result:', '')
              # Match result to the most recent execute entry for this tool
              entry_key = (call_counts[tool_name] > 1 ? "#{tool_name}:#{call_counts[tool_name]}" : tool_name)
              index[entry_key][:result] = data[:result] if index[entry_key]
            end
          end

          index
        end
      end
    end
  end
end
