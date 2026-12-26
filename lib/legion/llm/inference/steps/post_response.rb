# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/llm/inference/profile'
require_relative 'logging'

module Legion
  module LLM
    module Inference
      module Steps
        module PostResponse
          include Legion::Logging::Helper
          include Steps::Logging

          def step_post_response
            response = current_response
            # The public envelope retains the client's request ID. Ledger
            # joins prompt, metering and tool events by execution instead.
            response = response.with(request_id: @execution_request_id) if @execution_request_id
            response = audit_usage(response: response) if @submission_lanes
            log_step_debug(:post_response, :publish_audit, provider: @resolved_provider || 'none', model: @resolved_model || 'none')

            @audit_publication_started = true
            publication = AuditPublisher.publish(request: @request, response: response)
            audit_event = publication[:event]
            status = publication[:status]
            @timeline.record(
              category: :audit, key: 'audit:publish',
              direction: :outbound, detail: "#{status} prompt audit",
              from: 'pipeline', to: 'llm.audit', data: { status: status }
            )

            # A model's route and tool choices are operational facts. They
            # cannot establish personal preferences before or after delivery.
            if Legion::LLM::Inference::Profile.derive(@request.caller) == :human
              log_step_debug(:post_response, :gaia_audit_observer_skipped, reason: :human_turn)
            elsif defined?(Legion::Gaia::AuditObserver) && audit_event
              log_step_debug(:post_response, :notify_gaia_audit_observer)
              Legion::Gaia::AuditObserver.instance.process_event(event: audit_event)
            else
              log_step_debug(:post_response, :gaia_audit_observer_skipped, reason: audit_event ? :observer_unavailable : :no_audit_event)
            end

            log_step_debug(:post_response, :complete, audit_event_present: !audit_event.nil?, audit_status: status)
          rescue StandardError => e
            @warnings << "post_response error: #{e.message}"
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.post_response')
          end

          private

          # The client and context-window estimates keep the terminal
          # response. The two accounting publications share measured usage.
          def audit_usage(response:)
            accounting = submission_accounting
            counts = accounting.fetch(:tokens)
            aliases = { input: counts[:input_tokens], output: counts[:output_tokens], total: counts[:total_tokens] }.compact
            context = (response.audit[:context_accounting] || {}).merge(accounting[:context])
            cost = { estimated_usd: accounting[:cost_usd] }.compact
            window = response.tokens.is_a?(Hash) ? response.tokens.slice(:context_window, :utilization, :headroom) : {}
            response.with(tokens: window.merge(counts, aliases), cost: cost, audit: response.audit.merge(context_accounting: context))
          end

          def extract_tokens
            usage_source = if @raw_response.respond_to?(:usage) && @raw_response.usage.respond_to?(:input_tokens)
                             @raw_response.usage
                           elsif @raw_response.respond_to?(:input_tokens)
                             @raw_response
                           end

            unless usage_source
              log_step_debug(:post_response, :token_extraction_skipped, reason: :no_token_accessors)
              return {}
            end

            input  = usage_source.input_tokens.to_i
            output = usage_source.output_tokens.to_i

            cache_read  = usage_source.respond_to?(:cache_read_tokens) ? usage_source.cache_read_tokens.to_i : 0
            cache_write = usage_source.respond_to?(:cache_write_tokens) ? usage_source.cache_write_tokens.to_i : 0

            thinking = usage_source.thinking_tokens if usage_source.respond_to?(:thinking_tokens)

            log_step_debug(:post_response, :tokens_extracted, input: input, output: output,
                                                              cache_read: cache_read, cache_write: cache_write)
            log_zero_token_usage(input, output)

            Legion::Extensions::Llm::Canonical::Usage.build(
              input_tokens:       input,
              output_tokens:      output,
              cache_read_tokens:  cache_read,
              cache_write_tokens: cache_write,
              thinking_tokens:    thinking
            )
          end

          # Audit the SAME rich envelope the pipeline returns (routing with
          # instance/tier/route_attempts/escalation_chain/latency, stop reason,
          # thinking, cache, cost). The previous local rebuild dropped all of
          # those fields, which is why the ledger showed them as null at scale.
          def current_response
            @extracted_tokens ||= extract_tokens
            build_response
          end

          def log_zero_token_usage(input, output)
            return unless input.zero? && output.zero? && @resolved_model
            return if @zero_token_warning_logged

            @zero_token_warning_logged = true
            log.warn(
              "[llm][post_response] zero_tokens request_id=#{@request&.id || 'none'} " \
              "provider=#{@resolved_provider || 'none'} model=#{@resolved_model}"
            )
          end
        end
      end
    end
  end
end
