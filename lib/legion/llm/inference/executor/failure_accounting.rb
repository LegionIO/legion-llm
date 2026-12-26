# frozen_string_literal: true

require 'time'
require 'legion/logging/helper'
require 'legion/llm/audit'
require 'legion/llm/inference/audit_publisher'
require 'legion/llm/inference/profile'
require 'legion/llm/inference/steps/metering'

module Legion
  module LLM
    module Inference
      class Executor
        # Record a terminal exit after the routing engine finishes. A failed
        # attempt followed by a successful retry uses the normal publishers.
        module FailureAccounting
          include Legion::Logging::Helper

          private

          def account_failed_execution(error:)
            return if @failure_accounted || (@meter_publication_started && @audit_publication_started)

            @failure_accounted = true
            submitted = @submitted_attempts.to_i.positive?
            details = failure_details(error: error, submitted: submitted)
            accounting = submission_accounting
            details[:context_accounting] = accounting[:context] if accounting
            usage = accounting ? accounting[:tokens] : {}
            emit_failed_prompt(details: details, usage: usage) unless @audit_publication_started || Legion::LLM::Inference::Profile.skip?(@profile, :post_response)
            emit_failed_meter(details: details.merge(usage)) unless @meter_publication_started
            flush_deferred_tool_audits if submitted && @deferred_tool_audits.any?
          end

          def failure_details(error:, submitted:)
            now = Time.now.utc
            fields = {
              request_id:         @execution_request_id || @request.id,
              conversation_id:    @request.conversation_id || @response_conversation_id,
              request_type:       'chat',
              status:             submitted ? 'failed' : 'rejected',
              provider_submitted: submitted,
              error:              { category: submitted ? 'execution' : 'preflight', code: error.class.name, provider_submitted: submitted },
              wall_clock_ms:      ((now - @timestamps.fetch(:received)) * 1000).round,
              recorded_at:        now.iso8601
            }.compact
            fields.merge!(Legion::LLM::Inference::AuditPublisher.execution_references(request: @request, execution_id: @execution_request_id))
            return fields unless submitted

            # Provider exception messages and tool arguments may contain input.
            # Persist only the routing facts required for reconciliation.
            attempts = @route_attempts.map { |attempt| attempt.slice(:provider, :provider_instance, :model, :tier, :operation, :dispatch_path, :status) }
            # A later selection can fail the final context check before it
            # reaches a provider. Attribute work only to actual submissions.
            lane = @submission_lanes.fetch(@submitted_attempts)
            fields.merge(
              provider: lane[:provider], provider_instance: lane[:provider_instance], model_id: lane[:model], tier: lane[:tier],
              dispatch_path: attempts.last&.dig(:dispatch_path), route_attempts: attempts.length, route_attempt_details: attempts,
              caller: @request.caller, identity: metering_identity, classification: @request.classification
            ).compact
          end

          def emit_failed_prompt(details:, usage:)
            @audit_publication_started = true
            event = details.merge(timestamp: Time.now.utc, finish_reason: 'error', message_context: details[:message_context] || details.slice(:request_id, :conversation_id))
            event[:tokens] = usage unless usage.empty?
            if details[:provider_submitted] && !metering_capture_privacy_blocked?
              capture = Legion::LLM::AuditProjection.capture_metadata(message_count: @request.messages.size)
              messages = Legion::LLM::Inference::AuditPublisher.audit_messages(messages: @request.messages, capture: capture)
              event[:messages] = Legion::LLM::AuditProjection.project_value(
                value: messages, binary_limit: Legion::LLM::AuditProjection.audit_max_binary_data_bytes, capture: capture, fingerprints: {}.compare_by_identity
              )
              event[:capture] = capture
            end
            Legion::LLM::Audit.emit_prompt(event)
          rescue IOError, SystemCallError, RuntimeError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :publish_failed_prompt)
          end

          def emit_failed_meter(details:)
            @meter_publication_started = true
            # Unknown usage is absent. Never turn a failed call into a zero
            # token response or calculate a charge from an estimated prompt.
            Legion::LLM::Inference::Steps::Metering.publish_or_spool(details)
          rescue IOError, SystemCallError, RuntimeError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :publish_failed_meter)
          end
        end
      end
    end
  end
end
