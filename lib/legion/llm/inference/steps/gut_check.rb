# frozen_string_literal: true

require 'timeout'
require 'legion/json'
require 'legion/logging/helper'
require_relative 'logging'

module Legion
  module LLM
    module Inference
      module Steps
        module GutCheck
          include Legion::Logging::Helper
          include Steps::Logging

          def step_gut_check(**)
            # Optional host. A display name, caller metadata or a budget preview
            # cannot establish whose current guidance reached this attempt.
            return unless defined?(Legion::Gaia::Gut.check)
            return unless completed_human_response? && gaia_guidance_dispatched? && gaia_guidance_current?

            result = Legion::Gaia::Gut.check(identity: @human_identity, draft_stats: gut_draft_stats)
            return unless result.is_a?(Hash) && result[:conflict] == true

            confidence = result[:confidence]
            return unless confidence.is_a?(Numeric) && confidence.real? && confidence.finite?

            # Some stream bytes may already be visible. This is a diagnostic,
            # never a retry, a delivery acknowledgement or a change of route.
            log_step_info(:gut_check, :conflict_detected, confidence: confidence)
            @warnings << 'GAIA detected a conflict with a response preference.'
            @audit[:'delivery:gut_check'] = { outcome: :conflict, confidence: confidence, timestamp: Time.now }
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.gut_check')
          end

          private

          def gut_draft_stats
            usage = @raw_response.usage&.output_tokens
            stats = @gaia_projection.slice(:context_key, :adjustment_ids, :behavioral_synapse_ids, :trace_ids)
            stats[:conversation_id] = @human_conversation_id
            stats[:domain] = @human_observation[:task] if @human_observation[:task]
            stats[:length_tokens] = usage if usage&.positive?
            stats[:format] = measured_gut_format
            stats.compact
          end

          def measured_gut_format
            # A requested schema does not establish the actual output format.
            # Do not infer prose, Markdown or table styles from arbitrary text.
            text = @raw_response.text
            return unless text.lstrip.start_with?('{', '[')

            document = Legion::JSON.load(text)
            'json' if document.is_a?(Hash) || document.is_a?(Array)
          rescue Legion::JSON::ParseError => e
            # The parser error retains the answer. Never publish it.
            error = Legion::JSON::ParseError.new('Unverified response format')
            error.set_backtrace(e.backtrace)
            handle_exception(error, level: :warn, operation: 'llm.pipeline.steps.gut_check.format')
            nil
          end
        end
      end
    end
  end
end
