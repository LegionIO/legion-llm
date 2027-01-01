# frozen_string_literal: true

require 'securerandom'
require 'time'
require 'legion/logging/helper'
require 'legion/llm/audit'
require 'legion/llm/call/embeddings'
require 'legion/llm/metering'

module Legion
  module LLM
    module Inference
      # Slim governed entry for embedding requests (SSOT v3 §21). Selection,
      # dispatch, and the content-addressed cache are all owned by the migrated
      # `Call::Embeddings` (which selects the exact lane BEFORE any cache lookup,
      # per §21.2). This pipeline no longer reads embedding provider/model/instance
      # defaults and no longer keys a cache ahead of selection — it normalizes the
      # caller input, routes through `Call::Embeddings.generate`, and emits the
      # existing metering event. Typed routing errors propagate to the caller.
      #
      #   normalize -> Call::Embeddings.generate (select -> cache -> dispatch)
      #     -> Metering.emit(cache_hit:) -> return
      module EmbedPipeline
        extend Legion::Logging::Helper

        # Each call owns one record. Only lane metadata and measured counts
        # cross the accounting boundary. HTTP calls also receive a prompt audit.
        class Accounting
          include Legion::Logging::Helper

          attr_reader :input_tokens

          def initialize(caller:, **)
            @caller = caller
            @context = { request_id: SecureRandom.uuid, conversation_id: SecureRandom.uuid }
            @attempts = []
          end

          def record(attempt: nil, input_tokens: nil, cache_hit: false, **)
            @input_tokens = input_tokens
            unless attempt
              @attempts.last[:tokens] = usage(input_tokens) if input_tokens && !cache_hit
              return
            end

            selected = attempt.selection
            @attempts << {
              attempt_no: @attempts.size + 1, provider: selected.provider_family, provider_instance: selected.instance_id,
              model: selected.model, tier: attempt.lane.tier, operation: :embed, dispatch_path: :direct, status: :failure
            }
          end

          def publish(result: nil, error: nil, **)
            submitted = @attempts.any?
            hit = result&.fetch(:cache_hit, false) == true
            @attempts.last[:status] = :success if submitted && !error && !hit
            lane = result ? selected_lane(result: result) : @attempts.last || {}
            status = if error
                       submitted ? 'failed' : 'rejected'
                     else
                       'success'
                     end
            event = {
              **@context, message_context: @context, caller: @caller || { requested_by: { type: :system, identity: 'legion:internal:embed' } }, request_type: 'embedding', operation: :embed,
              provider: lane[:provider], model_id: lane[:model], provider_instance: lane[:provider_instance], tier: lane[:tier],
              status: status, cache_hit: hit, provider_submitted: submitted, dispatch_path: lane[:dispatch_path],
              route_attempts: @attempts.size, route_attempt_details: @attempts.map { |row| row.except(:tokens) },
              context_accounting: context_accounting(cache_hit: hit)
            }.compact
            event[:cost_usd] = 0 if hit && !submitted
            event[:error] = { category: submitted ? 'execution' : 'preflight', code: error.class.name, provider_submitted: submitted } if error
            counts = usage(@input_tokens)
            if @caller
              audit = event.merge(timestamp: Time.now.utc, routing: lane.slice(:provider, :model))
              audit[:finish_reason] = 'error' if error
              audit[:tokens] = counts unless counts.empty?
              Legion::LLM::Audit.emit_prompt(audit)
            end
            Legion::LLM::Metering.emit(event.merge(counts, event_type: 'llm_embedding', recorded_at: Time.now.utc.iso8601))
          end

          private

          def selected_lane(result:)
            { provider: result[:provider].to_s, provider_instance: result[:instance], model: result[:model],
              tier: result[:tier], dispatch_path: result[:cache_hit] ? nil : :direct }
          end

          def usage(count)
            count ? { input_tokens: count, output_tokens: 0, total_tokens: count } : {}
          end

          def context_accounting(cache_hit:)
            measured = @attempts.filter_map { |row| row.dig(:tokens, :input_tokens) }
            { usage_by_submission: @attempts, reported_usage: measured.empty? ? {} : usage(measured.sum),
              usage_complete: measured.any? && measured.size == @attempts.size, cache_hit: cache_hit }
          end
        end
        private_constant :Accounting

        module_function

        # Both native APIs preserve their original response shape. The optional
        # block receives just the measured total, never a per-item estimate.
        def call(text:, model: nil, dimensions: nil, task: :document, caller: nil, **)
          result, tokens = measure(caller: caller) do |report|
            Legion::LLM::Call::Embeddings.generate(
              text: normalize_text(text), model: model, dimensions: dimensions, task: task, **, &report
            )
          end
          yield tokens if block_given?
          result
        end

        def call_batch(texts:, caller: nil, **)
          result, tokens = measure(caller: caller) do |report|
            Legion::LLM::Call::Embeddings.generate_batch(texts: texts, **, &report)
          end
          yield tokens if block_given?
          result
        end

        def measure(caller:, **)
          record = Accounting.new(caller: caller)
          begin
            result = yield record.method(:record)
          rescue StandardError => e
            record.publish(error: e) if caller
            handle_exception(e, level: :warn, operation: 'llm.embed_pipeline.call') unless e.is_a?(Legion::LLM::LLMError)
            raise
          end

          selected = result.is_a?(Array) ? result.first : result
          if caller || result.is_a?(Array)
            record.publish(result: selected) if selected.is_a?(Hash) && !selected[:error]
          else
            emit_metering(result: selected, cache_hit: selected.is_a?(Hash) && selected[:cache_hit] == true)
          end
          [result, record.input_tokens]
        end
        private_class_method :measure

        # Mirror Call::Embeddings#coerce_text so the value the provider sees (and
        # the digest the cache is keyed on) is exactly what the caller supplied.
        # Call::Embeddings re-normalises internally; the second pass is idempotent.
        def normalize_text(value)
          case value
          when String then value
          when Array
            value.filter_map { |e| e.is_a?(Hash) ? (e[:text] || e[:content]) : e.to_s }
                 .map(&:strip).reject(&:empty?).join("\n")
          when Hash
            (value[:text] || value[:content] || value.values.first).to_s
          else
            value.to_s
          end
        end

        def emit_metering(result:, cache_hit:)
          return unless result.is_a?(Hash) && !result[:error]

          tokens = result[:tokens].to_i
          # Tokens measure served request workload, including cache hits; cost
          # records actual spend so ledger retains the basis for savings.
          event = {
            provider:      result[:provider],
            model_id:      result[:model],
            request_type:  'embedding',
            tier:          (result[:tier] || 'direct').to_s,
            input_tokens:  tokens,
            output_tokens: 0,
            total_tokens:  tokens,
            event_type:    'llm_embedding',
            status:        'success',
            cache_hit:     cache_hit,
            cost_usd:      cache_hit ? 0 : nil,
            caller:        { requested_by: { type: :system, identity: 'legion:internal:embed' } }
          }.compact
          # `cost_usd: nil` is dropped by .compact on the miss path so downstream
          # pricing computes the real cost; on a hit we hard-pin 0.
          event[:cost_usd] = 0 if cache_hit
          Legion::LLM::Metering.emit(event)
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.embed_pipeline.metering')
        end
      end
    end
  end
end
