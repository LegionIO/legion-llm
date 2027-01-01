# frozen_string_literal: true

require 'legion/extensions/llm/fleet/protocol'
require 'legion/extensions/llm/taxonomies'
require 'legion/logging/helper'
require 'digest'
require 'legion/llm/cache'

module Legion
  module LLM
    module Inference
      # Shared executor helpers for direct/fleet provider dispatch attempt metadata.
      module RouteAttempts
        include Legion::Logging::Helper

        # N9: :headers was a dead contract key — nothing populates it in the
        # SSOT dispatch path (native_dispatch_options), and per-request caller
        # headers are a transport concern of the calling side, not fleet wire.
        CONTRACT_OPTION_KEYS = %i[tools temperature params schema thinking tool_prefs].freeze
        NONCONTRACT_GENERATION_KEYS = %i[top_p top_k frequency_penalty presence_penalty seed].freeze
        private_constant :CONTRACT_OPTION_KEYS, :NONCONTRACT_GENERATION_KEYS

        attr_reader :submitted_attempts

        # A preflight selection can be replaced before submission. Render only
        # the submitted lane, including a receipt from an earlier tool round.
        def submitted_model(tool_call: nil, **)
          number = @submitted_attempts
          if tool_call
            entry = @pending_tool_history.find { |item| item[:typed_call].equal?(tool_call) }
            return unless entry

            number = entry.fetch(:submission)
          end
          @submission_lanes&.dig(number, :model)
        end

        private

        def execution_observations
          result = {}
          result[:effective_input] = @effective_inputs.dup.freeze if @effective_inputs
          result[:cache_producer] = @answer_cache_producer if @answer_cache_producer
          if @router
            trusted = @request.trusted_constraints
            result[:execution_policy] = {
              maximum_router_attempts: @router.maximum_attempts,
              trusted_constraints: {
                provider: trusted.provider, instance_id: trusted.instance_id, model: trusted.model,
                tier: trusted.tier, maximum_attempts: trusted.maximum_attempts
              }.freeze,
              callable_invocations: @callable_invocations.to_i, physical_submissions: nil
            }.freeze
          end
          result
        end

        def start_inference_lifecycle
          return if @lifecycle_started

          @lifecycle_started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          log.unknown { "[llm][inference] action=start #{Legion::JSON.dump(inference_lifecycle_context)}" }
        end

        def finish_inference_lifecycle
          return if !@lifecycle_started || @lifecycle_finished

          @lifecycle_finished = true
          outcome = if @lifecycle_error
                      @submitted_attempts.to_i.positive? ? :uncertain : :unsubmitted_error
                    elsif @answer_cache_producer
                      :cache_replay
                    elsif @raw_response.is_a?(Legion::Extensions::Llm::Canonical::Response)
                      @raw_response.stop_reason || :unknown
                    else
                      @submitted_attempts.to_i.positive? ? :uncertain : :unsubmitted
                    end
          elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - @lifecycle_started) * 1000).round(3)
          log.unknown do
            "[llm][inference] action=complete #{Legion::JSON.dump(inference_lifecycle_context.merge(
                                                                    outcome: outcome, error: @lifecycle_error&.class&.name, elapsed_ms: elapsed,
                                                                    callable_invocations: @callable_invocations.to_i, physical_submissions: nil,
                                                                    usage_by_submission: @usage_by_submission, stop: @raw_response&.stop_reason
                                                                  ))}"
          end
        end

        def inference_lifecycle_context
          attempt = @current_attempt_context if @current_attempt_context.is_a?(Legion::LLM::Inference::AttemptContext)
          caller = @request.caller
          Legion::LLM::Inference::AuditPublisher.execution_references(request: @request, execution_id: @execution_request_id).merge(
            request_id: @request.id, conversation_id: @request.conversation_id, exchange_id: @execution_request_id || @exchange_id,
            caller: caller.is_a?(Hash) ? caller.slice(:source, :origin, :path, :role) : caller,
            operation: attempt&.selection&.operation || @router&.operation || (@request.stream ? :stream_chat : :chat),
            provider: @resolved_provider, instance: @resolved_instance, model: @resolved_model,
            attempt: attempt&.attempt_number || @effective_inputs&.last&.dig(:attempt), timestamps: @timestamps,
            references: @request.extra.slice(:task_id, :parent_id, :master_id, :chain_id, :relationship_id).merge(
              @request.metadata.slice(:task_id, :parent_id, :master_id, :chain_id, :relationship_id)
            )
          )
        end

        def fleet_dispatch?
          @resolved_tier == :fleet && Legion::Settings[:llm][:fleet][:dispatch][:enabled] != false
        end

        def dispatch_provider_request(capability:, operation:, messages:, stream_block: nil)
          @effective_input_index = nil
          @effective_input_submitted = false
          raw_options = native_dispatch_options
          if stream_block && @stream_observer
            declared = raw_options.fetch(:tools, {}).values.select { |definition| client_passthrough_source?(definition.source) }
            deliver_tool_event do
              @stream_observer.provider_round_started(client_tools: declared) { submitted_model }
            end
          end
          dispatch_messages, dispatch_options = if @current_attempt_context
                                                  project_dispatch_arguments(
                                                    messages: messages, options: raw_options
                                                  )
                                                else
                                                  [messages, raw_options]
                                                end
          capture_effective_input(messages: dispatch_messages, options: dispatch_options) if @request && @current_attempt_context
          cache_key = ssot_cache_key_for(messages: dispatch_messages, options: dispatch_options) if @request && !stream_block
          if cache_key && (cached = ssot_response_cache(key: cache_key))
            finish_effective_input(outcome: :cache_replay)
            return cached
          end
          stream_block = observe_stream_usage(consumer: stream_block) if stream_block
          if fleet_dispatch?
            fleet_operation = ssot_v3_fleet_operation(operation)
            log.debug "[llm][route_attempts] action=dispatch path=fleet provider=#{@resolved_provider} model=#{@resolved_model} operation=#{fleet_operation}"
            dispatch_fleet_request(
              operation: fleet_operation, messages: dispatch_messages,
              dispatch_options: dispatch_options, stream_block: stream_block
            )
          else
            log.debug "[llm][route_attempts] action=dispatch path=direct provider=#{@resolved_provider} model=#{@resolved_model} operation=#{operation}"
            dispatch_direct_request(
              capability: capability, operation: operation, messages: dispatch_messages,
              raw_messages: messages, dispatch_options: dispatch_options,
              raw_dispatch_options: raw_options, stream_block: stream_block
            )
          end.tap do |response|
            # Measure the final round after projection. SSOT folds the system into
            # these messages, while legacy dispatch keeps it in the options.
            @submitted_text_tokens = ContextAccounting.estimate_message_tokens(dispatch_messages) +
                                     ContextAccounting.estimate_text_tokens(dispatch_options[:system])
            remember_usage(usage: response.usage) if response.is_a?(Legion::Extensions::Llm::Canonical::Response)
            finish_effective_input(outcome: fleet_dispatch? ? :origin_completed_worker_input_unknown : :callable_completed)
            if cache_key && cacheable_answer?(response: response)
              selection = @current_attempt_context.selection
              producer = response.with(routing: {
                provider: selection.provider_family, instance: selection.instance_id, model: selection.model,
                model_revision: effective_model_revision
              }.compact)
              Legion::LLM::Cache.set(cache_key, producer.to_h)
            end
          end
        rescue StandardError, NotImplementedError
          finish_effective_input(outcome: @effective_input_submitted ? :uncertain : :unsubmitted)
          raise
        end

        # Cache identity comes only from the attempt already admitted by this Router.
        def ssot_cache_key_for(messages:, options:)
          return unless @current_attempt_context && !fleet_dispatch? && @current_attempt_context.selection.operation == :chat
          return if @request.stream || options[:schema] || @native_tool_loop_round.to_i.positive?

          choice = @request.cache
          return if choice == false || (choice.is_a?(Hash) && choice[:cacheable] == false)
          return unless Legion::LLM::Cache.enabled? && !messages.empty? && options.fetch(:tools, {}).empty?
          return if messages.any? { |row| row.role == :tool || row.tool_calls&.any? }
          return unless @request.response_format.is_a?(Hash) && @request.response_format[:type].to_s == 'text'
          return if messages.any? { |row| Array(row.content).any? { |block| block.is_a?(Legion::Extensions::Llm::Canonical::ContentBlock) && (block.tool_use? || block.tool_result?) } }

          params = options[:params].to_h
          temperature = options[:temperature] || params[:temperature] || Legion::Settings[:llm][:default_temperature]
          return unless temperature.to_f.zero?

          selection = @current_attempt_context.selection
          revision = effective_model_revision
          revision = revision ? "revision:#{revision}" : "instance:#{selection.instance_id}"
          Legion::LLM::Cache.selection_key(
            provider_family: selection.provider_family, model: selection.model, revision: revision,
            operation: selection.operation, system: nil, messages: messages.map { |row| row.to_h.slice(:role, :content, :name, :tool_calls, :tool_call_id, :cache_control, :metadata) },
            tools: nil, generation: options, response_format: @request.response_format
          )
        end

        def cacheable_answer?(response:)
          return false unless response.is_a?(Legion::Extensions::Llm::Canonical::Response)
          return false unless %i[end_turn stop_sequence].include?(response.stop_reason) && response.tool_calls.empty?
          return false unless response.text.is_a?(String) && !response.text.empty?

          response.metadata.none? { |key, value| value && %w[partial error cancelled refusal fallback cache_hit cached_response].include?(key.to_s) }
        end

        def ssot_response_cache(key:)
          stored = Legion::LLM::Cache.get(key)
          return unless stored.is_a?(Hash)

          producer = Legion::Extensions::Llm::Canonical::Response.from_hash(stored)
          return unless cacheable_answer?(response: producer)

          @answer_cache_producer = { routing: producer.routing, usage: producer.usage&.to_h, effective_input: :unknown }
          # Keep the producer's usage as provenance, never fresh measured usage.
          producer.with(usage: nil, metadata: { cache_hit: true })
        rescue ArgumentError, TypeError, KeyError => e
          handle_exception(e, level: :warn, operation: 'llm.cache.rehydrate')
          nil
        end

        def effective_model_revision
          return unless @current_attempt_context

          evidence = @current_attempt_context.lane.model_revision_evidence
          revision = evidence.value.strip if evidence.known? && evidence.value.is_a?(String)
          revision unless revision.nil? || revision.empty?
        end

        def capture_effective_input(messages:, options:)
          @effective_inputs ||= []
          attempt = @current_attempt_context
          selection = attempt.selection
          payload = Legion::JSON.dump({ messages: messages.map(&:to_h), options: options })
          material = Legion::JSON.load(payload)
          fields = []
          effective_text_fields(value: material, path: [], fields: fields)
          observation = {
            request_id: @request.id, execution_id: @execution_request_id || @request.id,
            attempt: attempt&.attempt_number, tool_round: @native_tool_loop_round.to_i,
            operation: selection.operation, lane_id: selection.lane_id, instance: selection.instance_id, model: selection.model,
            provider: selection.provider_family, inventory_generation: attempt&.inventory_generation,
            model_revision: effective_model_revision,
            serialization: 'legion-json-v1', sha256: Digest::SHA256.hexdigest(payload),
            material: material, text_fields: fields, outcome: :unsubmitted,
            transport_submission: :unknown, provider_consumption: :unknown
          }.compact
          @effective_inputs << freeze_effective_input(value: observation)
          @effective_input_index = @effective_inputs.length - 1
        end

        def effective_text_fields(value:, path:, fields:)
          case value
          when Hash
            value.each { |key, child| effective_text_fields(value: child, path: path + [key], fields: fields) }
          when Array
            value.each_with_index { |child, index| effective_text_fields(value: child, path: path + [index], fields: fields) }
          when String
            fields << { path: path, bytes: value.bytesize, sha256: Digest::SHA256.hexdigest(value), encoding: value.encoding.name }
          end
        end

        def freeze_effective_input(value:)
          case value
          when Hash then value.each do |key, child|
            key.freeze
            freeze_effective_input(value: child)
          end
          when Array then value.each { |child| freeze_effective_input(value: child) }
          end
          value.freeze
        end

        def finish_effective_input(outcome:)
          return unless @effective_inputs && @effective_input_index

          current = @effective_inputs[@effective_input_index]
          @effective_inputs[@effective_input_index] = current.merge(outcome: outcome).freeze
        end

        # REMOVED: dispatch_responses_request
        # N×N LAW: all dispatch goes through dispatch_provider_request(capability: :chat/:stream).
        # The capability :responses capability is a provider wire-format detail — the canonical
        # core only knows :chat and :stream. See lex-llm-* adapters for wire-format decisions.

        def dispatch_direct_request(capability:, operation:, messages:, raw_messages:,
                                    dispatch_options:, raw_dispatch_options:, stream_block: nil)
          idempotency_key = next_route_idempotency_key
          enforce_final_context_budget!(raw_messages, raw_dispatch_options) unless @current_attempt_context

          if @current_attempt_context
            return ssot_v3_direct_dispatch(
              operation: operation, messages: messages,
              dispatch_options: dispatch_options, idempotency_key: idempotency_key,
              stream_block: stream_block
            )
          end

          mark_submission!
          result = Legion::LLM::Call::Dispatch.call(
            provider:   @resolved_provider,
            instance:   @resolved_instance,
            capability: capability,
            model:      @resolved_model,
            messages:   messages,
            **dispatch_options,
            &stream_block
          )
          record_route_attempt(
            dispatch_path:   :direct,
            operation:       operation,
            status:          :success,
            idempotency_key: idempotency_key,
            selected_lane:   nil
          )
          result
        rescue StandardError => e
          record_unfinished_attempt(error: e, dispatch_path: :direct, operation: operation, idempotency_key: idempotency_key)
          raise
        end

        def mark_submission!
          @callable_invocations = @callable_invocations.to_i + 1 unless fleet_dispatch?
          @effective_input_submitted = true
          finish_effective_input(outcome: fleet_dispatch? ? :origin_dispatch : :callable_invoked)
          @submitted_attempts = @submitted_attempts.to_i + 1
          # A retry can move the request to another instance or model.
          # Record the lane at submission even if it never reports usage.
          @submission_accounting = nil
          @submission_lanes ||= {}
          @submission_lanes[@submitted_attempts] = {
            provider: @resolved_provider, provider_instance: @resolved_instance,
            model: @resolved_model, tier: @resolved_tier, pricing_model: metering_model_id
          }.compact
          if @human_identity || @client_results
            # At submission, not preflight. Report only selected material
            # verified on this attempt, never the system or dialogue around it.
            log.unknown do
              handoff = @gaia_handoff
              projection = @gaia_projection
              rendered = @gaia_rendered && (handoff || projection)
              if rendered
                profile = handoff ? handoff.profile : projection[:content]
                turn = (handoff ? handoff.block : projection[:turn_block])&.text
              end
              profile_count = if profile
                                handoff ? 1 : projection[:profile_count]
                              else
                                0
                              end
              turn_count = if turn
                             handoff ? handoff.reference[:adjustment_ids].length : projection[:turn_count]
                           else
                             0
                           end
              exchange = handoff ? handoff.reference[:exchange_id] : @human_exchange_id
              reason = rendered ? :selected : @gaia_projection_reason || :not_rendered
              "[llm][gaia] action=projection status=submitted request_id=#{@request.id} conversation_id=#{@human_conversation_id || @request.conversation_id} " \
                "exchange_id=#{exchange} attempt=#{@submitted_attempts} tool_round=#{@native_tool_loop_round.to_i} continuation=#{!handoff.nil?} " \
                "reason=#{reason} profile_count=#{profile_count} turn_count=#{turn_count} replayed_turns=#{@gaia_replayed_count.to_i} " \
                "guidance=#{Legion::JSON.dump({ profile: profile, turn: turn }.compact)}"
            end
          end
          @submitted_attempts
        end

        def observe_stream_usage(consumer:)
          lambda do |chunk|
            remember_usage(usage: chunk.usage) if chunk.is_a?(Legion::Extensions::Llm::Canonical::Chunk) && chunk.usage
            consumer.call(chunk)
          end
        end

        def remember_usage(usage:)
          return unless usage

          # A provider can repeat cumulative counts on its usage and done
          # chunks. Retain its latest report once for each actual submission.
          counters = usage.to_h.slice(:input_tokens, :output_tokens, :thinking_tokens, :cache_read_tokens, :cache_write_tokens)
          return if counters.empty?

          @usage_by_submission ||= {}
          (@usage_by_submission[@submitted_attempts] ||= {}).merge!(counters)
        end

        def metering_model_id
          metadata = @resolved_offering_metadata
          return @resolved_model unless metadata.is_a?(Hash)

          metadata[:canonical_model_alias] || metadata['canonical_model_alias'] || @resolved_model
        end

        def submission_accounting
          return unless @submission_lanes

          @submission_accounting ||= reconcile_submissions
        end

        def reconcile_submissions
          attempts = @submission_lanes.map do |number, lane|
            tokens = @usage_by_submission&.fetch(number, nil)
            path = @route_attempts[number - 1]&.fetch(:dispatch_path, nil)
            row = lane.except(:pricing_model).merge(attempt_no: number, dispatch_path: path).compact
            next row unless tokens

            row.merge(tokens: tokens.dup, estimated_cost_usd: submission_cost(lane: lane, tokens: tokens)).compact
          end
          last = attempts.last.values_at(:provider, :provider_instance, :model)
          terminal = attempts.select { |row| row.values_at(:provider, :provider_instance, :model) == last }
          prices = attempts.filter_map { |row| row[:estimated_cost_usd] }
          total_cost = prices.sum.round(6) if prices.size == attempts.size
          context = {
            usage_by_submission: attempts, reported_usage: reported_usage(submissions: attempts),
            usage_complete: attempts.all? { |row| complete_usage?(tokens: row[:tokens]) },
            estimated_cost_usd: total_cost
          }.compact
          # Ledger's flat metric identifies the responding lane. A mixed
          # execution has no single provider to which its total can be billed.
          { tokens: reported_usage(submissions: terminal), context: context, cost_usd: (total_cost if terminal.size == attempts.size) }
        end

        def complete_usage?(tokens:)
          tokens&.key?(:input_tokens) && tokens.key?(:output_tokens)
        end

        def reported_usage(submissions:)
          reports = submissions.filter_map { |row| row[:tokens] }
          counts = {}
          reports.each do |report|
            report.each { |field, value| counts[field] = counts.fetch(field, 0) + value }
          end
          counts[:total_tokens] = counts[:input_tokens] + counts[:output_tokens] if reports.any? && reports.all? { |tokens| complete_usage?(tokens: tokens) }
          counts
        end

        def submission_cost(lane:, tokens:)
          return unless complete_usage?(tokens: tokens) && lane[:provider] && !lane[:pricing_model].to_s.empty?
          return if tokens[:input_tokens].negative? || tokens[:output_tokens].negative?

          if @submission_lanes.one?
            actual = @audit.dig(:'provider:response', :data, :estimated_cost_usd)
            return actual if actual.is_a?(Numeric) && actual.real? && actual.finite? && actual >= 0
          end

          Legion::LLM::Metering::Pricing.estimate(
            model_id: lane[:pricing_model], input_tokens: tokens[:input_tokens], output_tokens: tokens[:output_tokens],
            configured_only: true
          )
        rescue ArgumentError, TypeError, RangeError => e
          handle_exception(e, level: :warn, operation: :estimate_submission_cost)
          nil
        end

        # A normalized provider outcome already has an attempt. A rejected
        # budget, invalid invocation or stale lease has none.
        def record_unfinished_attempt(error:, dispatch_path:, operation:, idempotency_key:, selected_lane: nil)
          return unless @submitted_attempts.to_i > @route_attempts.length

          record_route_attempt(
            dispatch_path: dispatch_path, operation: operation, status: :failure,
            idempotency_key: idempotency_key, selected_lane: selected_lane, failure_reason: error.class.name
          )
        end

        # SSOT v3 §15 — dispatch through SelectionDispatch using the AttemptContext
        # set by run_provider_call_ssot_v3_single/stream. On SelectionDispatch success
        # returns the provider value; on failure re-raises as the appropriate Legion
        # error so the existing rescue clauses in run_provider_call_single /
        # step_provider_call_stream continue to work.
        def ssot_v3_direct_dispatch(operation:, messages:, dispatch_options:, idempotency_key:, stream_block:)
          arguments = dispatch_options.merge(messages: messages)
          # §15.2: reuse the streaming preflight lease when present (attempt one on
          # the exact selected callable). After a mid-stream failover the executor
          # has released it (@preflight_lease == nil) and SelectionDispatch acquires
          # its own lease for the re-selected callable.
          sd_result = Legion::LLM::Call::SelectionDispatch.call(
            attempt_context: @current_attempt_context,
            arguments:       arguments,
            dispatch_lease:  @preflight_lease,
            on_submit:       method(:mark_submission!),
            &stream_block
          )
          if sd_result.success?
            record_route_attempt(
              dispatch_path:   :direct,
              operation:       operation,
              status:          :success,
              idempotency_key: idempotency_key,
              selected_lane:   nil
            )
            # Dispatch-boundary contract (pre-SSOT Call::Dispatch.call): the
            # executor consumes a Canonical::Response, never the raw provider
            # value. SelectionDispatch returns the raw callable return (a
            # lex-llm Message for sync/stream chat), so normalize it here —
            # the native tool loop and response translation are written
            # against Canonical::Response.
            response = Legion::LLM::Call::Dispatch.normalize_response(sd_result.value)
            routing = response.routing.except(:model_revision, 'model_revision')
            routing[:model_revision] = sd_result.model_revision if sd_result.model_revision
            return response.with(routing: routing)
          end

          record_route_attempt(
            dispatch_path:   :direct,
            operation:       operation,
            status:          :failure,
            idempotency_key: idempotency_key,
            selected_lane:   nil,
            failure_reason:  sd_result.outcome.reason
          )
          # M3.3: the exact Phase 1 outcome rides ON the raised error (no
          # side-channel ivar) — the streaming failover classifier (§19) and the
          # sync rescue path both read the typed kind off the error itself.
          raise ssot_v3_provider_outcome_error(sd_result.outcome)
        end

        # M3.3: one authoritative outcome. The Legion error preserves its class
        # for the existing rescue logic AND carries the exact typed
        # ProviderOutcome so no consumer loses the normalized kind.
        def ssot_v3_provider_outcome_error(outcome)
          case outcome.kind
          when :overloaded, :rate_limited
            Legion::LLM::ProviderError.new("provider #{outcome.kind}: #{outcome.reason}", outcome: outcome)
          when :authentication, :authorization
            Legion::LLM::AuthError.new(outcome.reason, outcome: outcome)
          else
            Legion::LLM::ProviderError.new("provider error #{outcome.kind}: #{outcome.reason}", outcome: outcome)
          end
        end

        def dispatch_fleet_request(operation:, messages:, dispatch_options:, stream_block: nil)
          validate_ssot_v3_fleet_operation!(operation)
          idempotency_key = next_route_idempotency_key
          selected_lane = fleet_selected_lane(operation)
          log.info "[llm][route_attempts] action=fleet_dispatch provider=#{@resolved_provider} model=#{@resolved_model} lane=#{selected_lane} operation=#{operation}"
          payload = fleet_dispatch_request(messages, idempotency_key, dispatch_options: dispatch_options)
          if @effective_input_index
            current = @effective_inputs.fetch(@effective_input_index)
            @effective_inputs[@effective_input_index] = current.merge(idempotency_key: idempotency_key.dup.freeze, worker_input: :unknown).freeze
          end
          mark_submission!
          result = Fleet::Dispatcher.dispatch(
            operation:       operation,
            routing_key:     selected_lane,
            message_context: fleet_message_context,
            request:         payload
          )
          if result[:success] == false || result['success'] == false
            failure_reason = result[:error] || result['error'] || 'fleet_error'
            log.warn "[llm][route_attempts] action=fleet_failed provider=#{@resolved_provider} model=#{@resolved_model} lane=#{selected_lane} reason=#{failure_reason}"
            record_route_attempt(
              dispatch_path:   :fleet,
              operation:       operation,
              status:          :failure,
              idempotency_key: idempotency_key,
              selected_lane:   selected_lane,
              failure_reason:  failure_reason
            )
            raise Legion::LLM::ProviderError, failure_reason.to_s
          end

          response = normalize_fleet_result(result)
          # Fleet returns a complete response before client delivery starts.
          # A consumer failure cannot erase that submission or its usage.
          remember_usage(usage: response.usage) if stream_block
          record_route_attempt(
            dispatch_path:   :fleet,
            operation:       operation,
            status:          :success,
            idempotency_key: idempotency_key,
            selected_lane:   selected_lane
          )
          stream_fleet_response(stream_block, response) if stream_block
          response
        rescue StandardError => e
          record_unfinished_attempt(error: e, dispatch_path: :fleet, operation: operation, idempotency_key: idempotency_key, selected_lane: selected_lane)
          raise
        end

        # The v3 worker returns one collected Canonical::Response per fleet
        # request (no per-chunk wire). Surface it to the client stream as the
        # canonical chunk pair the assembler already consumes: a text delta
        # (when there is text) followed by the done chunk with usage and
        # stop_reason.
        def stream_fleet_response(stream_block, response)
          request_id = @request.id
          unless response.text.to_s.empty?
            stream_block.call(Legion::Extensions::Llm::Canonical::Chunk.text_delta(
                                delta: response.text, request_id: request_id, block_index: 0
                              ))
          end
          stream_block.call(Legion::Extensions::Llm::Canonical::Chunk.done(
                              request_id: request_id, usage: response.usage, stop_reason: response.stop_reason
                            ))
        end

        # Coarse-lane-type comparison, mirroring the lex-llm fleet worker's
        # require_matching_operation!: the operation is a request property, the
        # lane constrains type/model/instance — the lane's operation member is
        # its type's representative, not the identity.
        def ssot_v3_fleet_operation(requested_operation)
          return requested_operation unless @current_attempt_context

          selection_operation = @current_attempt_context.selection.operation
          lane_operation = @current_attempt_context.lane.operation
          unless Legion::Extensions::Llm::Taxonomies.lane_type_for(operation: selection_operation) ==
                 Legion::Extensions::Llm::Taxonomies.lane_type_for(operation: lane_operation)
            raise ArgumentError,
                  "SSOT fleet selection/lane operation mismatch: #{selection_operation.inspect} != #{lane_operation.inspect}"
          end

          selection_operation
        end

        def validate_ssot_v3_fleet_operation!(operation)
          return unless @current_attempt_context

          selection_operation = @current_attempt_context.selection.operation
          return if Legion::Extensions::Llm::Taxonomies.lane_type_for(operation: operation) ==
                    Legion::Extensions::Llm::Taxonomies.lane_type_for(operation: selection_operation)

          raise ArgumentError,
                "SSOT fleet envelope operation mismatch: #{operation.inspect} != " \
                "#{selection_operation.inspect}"
        end

        def enforce_final_context_budget!(messages, dispatch_options)
          context_window = final_context_window
          return unless context_window.positive?

          threshold = (context_window * @request.routing_settings_snapshot.context_headroom_ppm) / 1_000_000
          estimated_tokens = final_dispatch_token_estimate(messages, dispatch_options)
          return if estimated_tokens <= threshold

          raise Legion::LLM::ContextOverflow,
                "#{@resolved_provider}:#{@resolved_model} - final payload estimate #{estimated_tokens} " \
                "tokens exceeds dispatch threshold #{threshold} for context window #{context_window}"
        end

        def final_dispatch_token_estimate(messages, dispatch_options)
          estimated = Legion::LLM::Inference::ContextAccounting.estimate_message_tokens(messages)
          estimated += Legion::LLM::Inference::ContextAccounting.estimate_text_tokens(dispatch_options[:system]) if
            dispatch_options[:system]
          estimated += Legion::LLM::Inference::ContextAccounting.estimate_json_tokens(dispatch_options[:tools]) if
            dispatch_options[:tools]
          estimated += Legion::LLM::Inference::ContextAccounting.estimate_json_tokens(dispatch_options[:tool_prefs]) if
            dispatch_options[:tool_prefs]
          estimated += Legion::LLM::Inference::ContextAccounting.estimate_json_tokens(dispatch_options[:thinking]) if
            dispatch_options[:thinking]
          estimated
        end

        def final_context_window
          metadata = @resolved_offering_metadata || {}
          limits = metadata[:limits] || metadata['limits'] || {}
          limits = normalize_offering_metadata(limits) if limits.is_a?(Hash)
          (metadata[:context_window] || metadata['context_window'] || limits[:context_window]).to_i
        end

        def fleet_dispatch_request(messages, idempotency_key, dispatch_options:)
          {
            provider:          @resolved_provider,
            # L10: no synthesized identity — the Selection-derived instance is
            # authoritative. A missing instance is a routing fault: the
            # dispatcher's exact-value check raises, it never executes as
            # :default.
            provider_instance: @resolved_instance,
            model:             @resolved_model,
            idempotency_key:   idempotency_key,
            # The wire carries serialized Canonical::Message (the worker's
            # rehydrate_wire_messages is the rehydration boundary). L10:
            # canonicalize at the boundary exactly as the direct path does —
            # no non-canonical element passes through unraised.
            messages:          Legion::LLM::Inference::Request.canonicalize_messages(messages).map(&:to_h),
            caller:            @request.caller,
            trace_context:     @tracing || {},
            timeout:           @request.ttl
          }.merge(dispatch_options).merge(exact_execution_envelope_fields).compact
        end

        def exact_execution_envelope_fields
          return {} unless @current_attempt_context

          raise ArgumentError, 'SSOT fleet dispatch requires a nonempty String resolved offering_id' unless @resolved_offering_id.is_a?(String) && !@resolved_offering_id.strip.empty?

          {
            execution_contract: ::Legion::Extensions::Llm::Fleet::Protocol::EXACT_EXECUTION_CONTRACT,
            offering_id:        @resolved_offering_id
          }
        end

        def dispatch_context_fits?(messages:, options:, **)
          # At this point the system text has already been folded, and the
          # effective tool catalogue reflects this exact selection.
          projected = @request.with(system: nil, messages: messages, tools: options.fetch(:tools, {}).values)
          state = @router.check_dispatch_context!(lane: @current_attempt_context.lane, request: projected)
          %i[fits not_applicable].include?(state)
        end

        def enforce_projected_context!(messages:, options:, **)
          return messages unless @router

          if @active_json_results&.any?
            complete = messages.map { |row| @active_json_results.fetch(row, row) }
            return complete if dispatch_context_fits?(messages: complete, options: options)
          end
          return messages if dispatch_context_fits?(messages: messages, options: options)

          outcome = Legion::Extensions::Llm::Routing::ProviderOutcome.new(
            kind: :context_rejected, reason: 'projected request and reserved output exceed the selected context'
          )
          raise ssot_v3_provider_outcome_error(outcome)
        end

        def project_dispatch_arguments(messages:, options:)
          system_text = options[:system].to_s
          # SSOT dispatch boundary: every SSOT message is canonical before it
          # reaches either dispatch branch (direct callable or fleet wire).
          canonical_messages = Legion::LLM::Inference::Request.canonicalize_messages(messages)
          canonical_messages = gaia_turn_messages(messages: canonical_messages) if @human_identity || @gaia_handoff
          folded = fold_system_into_messages(messages: canonical_messages, system: system_text)
          folded = enforce_projected_context!(messages: folded, options: options)
          # A budget preview, echoed user text or historical note cannot
          # establish that this attempt carried the selected projection.
          if @gaia_projection || @gaia_handoff
            profile = @gaia_handoff ? @gaia_handoff.profile : @gaia_projection[:content]
            block = @gaia_handoff ? @gaia_handoff.block : @gaia_projection[:turn_block]
            user = block ? folded.reverse_each.find { |row| row.role == :user } : nil
            @gaia_rendered = (!profile || (folded.first&.role == :system && system_text.include?(profile) && folded.first.text.include?(profile))) &&
                             (!block || (user&.content.is_a?(Array) && user.content.last.equal?(block)))
            # A later tool round can lose permission to use the guidance, but
            # its input still contains results from this protected round.
            @protected_conversation_context = true if @gaia_rendered
          end
          projected = options.slice(*CONTRACT_OPTION_KEYS)
          params = projected[:params]
          params_class = Legion::Extensions::Llm::Canonical::Params
          raise ArgumentError, "dispatch params must be Canonical::Params or a Hash, got #{params.class}" unless params.nil? || params.is_a?(Hash) || params.is_a?(params_class)

          params = params_class.from_hash(params || {}) unless params.is_a?(params_class)

          extras = NONCONTRACT_GENERATION_KEYS.each_with_object({}) do |key, acc|
            acc[key] = options[key] if options.key?(key) && !options[key].nil?
          end
          params = params.with(**extras) unless extras.empty?
          projected[:params] = effective_dispatch_params(params: params)
          [folded, projected]
        end

        def fold_system_into_messages(messages:, system:)
          # Every round projects the unmodified loop input. Keep one system
          # message without flattening blocks that a provider may reject.
          systems, dialogue = messages.partition { |message| message.role == :system }
          contents = systems.map(&:content).compact
          contents.unshift(system) unless system.strip.empty?
          return messages if contents.empty?

          content = if contents.all?(String)
                      contents.join("\n\n")
                    else
                      contents.each_with_index.with_object([]) do |(part, index), blocks|
                        blocks << Legion::Extensions::Llm::Canonical::ContentBlock.text("\n\n") unless index.zero?
                        case part
                        when String then blocks << Legion::Extensions::Llm::Canonical::ContentBlock.text(part)
                        when Array then blocks.concat(part)
                        else blocks << part
                        end
                      end
                    end
          first = systems.first
          merged = first ? first.with(content: content) : Legion::Extensions::Llm::Canonical::Message.build(role: :system, content: content)
          [merged, *dialogue]
        end

        # The request's output allowance remains the routing reservation. Each
        # dispatch derives its executable ceiling from that allowance and the
        # exact selected lane, before direct execution or fleet serialization.
        def effective_dispatch_params(params:)
          requested = params.max_tokens
          return params if requested.nil?

          attempt = @current_attempt_context
          evidence = attempt.lane.max_output_evidence
          effective = evidence.known? ? [requested, evidence.value].min : requested
          @timeline.record(
            category: :routing, key: 'provider:output_limit', direction: :internal,
            from: 'request', to: 'provider',
            detail: "output ceiling requested=#{requested} effective=#{effective}",
            data: {
              requested_max_tokens: requested, effective_max_tokens: effective,
              native_max_tokens: evidence.value, source: evidence.source, evidence_status: evidence.status,
              lane_id: attempt.lane.lane_id, inventory_generation: attempt.inventory_generation,
              attempt_number: attempt.attempt_number, tool_round: @native_tool_loop_round.to_i
            }
          )
          effective == requested ? params : params.with(max_tokens: effective)
        end

        # Fleet response rehydration (0.8.0 E3): the v3 response envelope
        # carries the serialized Canonical::Response under :response — the
        # requestor-side mirror of the worker's rehydrate_wire_messages.
        # The v2 raw projection fields (content/tool_calls/usage/finish_reason)
        # are gone; a wrong-shape payload raises, never a half-translated hash.
        def normalize_fleet_result(result)
          normalized = if result.respond_to?(:transform_keys)
                         result.transform_keys { |key| key.respond_to?(:to_sym) ? key.to_sym : key }
                       else
                         {}
                       end
          payload = normalized[:response]
          unless payload.is_a?(Hash)
            raise ArgumentError,
                  'fleet response envelope missing the canonical response payload (protocol v3 E3)'
          end

          Legion::Extensions::Llm::Canonical::Response.from_hash(payload)
        end

        def fleet_selected_lane(operation)
          @resolved_offering_metadata[:fleet_lane] ||
            @resolved_offering_metadata['fleet_lane'] ||
            @resolved_offering_metadata[:fleet_offering_lane] ||
            @resolved_offering_metadata['fleet_offering_lane'] ||
            Fleet::Lane.routing_key(
              operation:      operation,
              model:          @resolved_model,
              context_window: fleet_context_window
            )
        end

        def fleet_context_window
          limits = @resolved_offering_metadata[:limits] || @resolved_offering_metadata['limits'] || {}
          limits = normalize_offering_metadata(limits) if limits.is_a?(Hash)
          @resolved_offering_metadata[:context_window] ||
            @resolved_offering_metadata['context_window'] ||
            limits[:context_window]
        end

        def fleet_message_context
          return { request_id: @request.id, conversation_id: @request.conversation_id }.compact unless @execution_request_id

          Legion::LLM::Inference::AuditPublisher.execution_references(request: @request, execution_id: @execution_request_id).fetch(:message_context)
        end

        def next_route_idempotency_key
          @request.idempotency_key || "idem_#{SecureRandom.uuid}"
        end

        def record_route_attempt(dispatch_path:, operation:, status:, idempotency_key:, selected_lane:, failure_reason: nil)
          log.debug "[llm][route_attempts] action=route_attempt provider=#{@resolved_provider} " \
                    "instance=#{@resolved_instance} model=#{@resolved_model} operation=#{operation} " \
                    "dispatch_path=#{dispatch_path} status=#{status} " \
                    "failure_reason=#{failure_reason.to_s[0, 200] if failure_reason}"
          attempt = {
            provider:          @resolved_provider,
            provider_instance: @resolved_instance || :default,
            tier:              @resolved_tier,
            model:             @resolved_model,
            offering_id:       @resolved_offering_id,
            operation:         operation,
            dispatch_path:     dispatch_path,
            status:            status,
            idempotency_key:   idempotency_key,
            failure_reason:    failure_reason,
            escalation:        @current_escalation_context
          }.compact
          attempt[:selected_lane] = selected_lane
          @route_attempts << attempt
          @timeline.record(
            category:    :provider,
            key:         'provider:route_attempt',
            exchange_id: @exchange_id,
            direction:   :internal,
            detail:      "#{dispatch_path} #{operation} #{status}",
            from:        'pipeline',
            to:          "provider:#{@resolved_provider}",
            data:        attempt
          )
          attempt
        end
      end
    end
  end
end
