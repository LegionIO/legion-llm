# frozen_string_literal: true

require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/response_delivery'

module Legion
  module LLM
    module API
      module Anthropic
        module Reply
          extend Legion::Logging::Helper

          # Keep the client's correlation ID on the request. An attributable
          # assistant message needs its own server-issued ID on the wire.
          def self.message_id(request:, client_id:, executor: nil, **)
            return unless request.metadata[:human_turn] || (request.metadata[:tool_return] && executor&.human_reply_reference?)
            if client_id && executor && !executor.human_reply_reference?(client_id: client_id)
              return executor.human_reply_reference? ? request.id : nil
            end
            return unless request.caller.dig(:requested_by, :type).to_s == 'human'
            return if request.caller.dig(:requested_by, :principal_id).to_s.strip.empty?

            client_id ? "msg_#{SecureRandom.hex(12)}" : request.id
          end

          def self.serialize(body:, response:, message_id:, executor:, env:, **)
            rendered = Legion::JSON.dump(body)
            if message_id && message_id == body[:id] && terminal?(response: response, stop_reason: body[:stop_reason]) &&
               body[:content].any? { |block| block[:type] == 'text' && !block[:text].to_s.strip.empty? }
              Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: body[:id]) do
                body[:content].reverse_each.find { |block| block[:type] == 'text' }[:text]
              end
            end
            Legion::LLM::API::ResponseDelivery.wrap(env: env, body: rendered)
          end

          def self.stream_finished!(events:, message_id:, executor:, env:, **)
            return unless events.last&.first == 'message_stop'
            return unless events.assoc('message_start')&.dig(1, :message, :id) == message_id
            return unless %w[end_turn stop_sequence].include?(events.assoc('message_delta')&.dig(1, :delta, :stop_reason))

            visible = events.any? do |name, payload|
              name == 'content_block_delta' && payload.dig(:delta, :type) == 'text_delta' && !payload.dig(:delta, :text).to_s.strip.empty?
            end
            return unless visible

            Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: message_id) do
              events.filter_map { |name, payload| payload.dig(:delta, :text) if name == 'content_block_delta' && payload.dig(:delta, :type) == 'text_delta' }.join
            end
          end

          # SSE headers have already been sent. End a writable response with
          # an error in the selected dialect, without disclosing provider text.
          def self.stream_error!(assembler:, error:, **)
            type, status = case error
                           when Legion::LLM::AuthError then ['authentication_error', 401]
                           when Legion::LLM::RateLimitError then ['rate_limit_error', 429]
                           when Legion::LLM::ContextOverflow then ['invalid_request_error', 400]
                           when Legion::LLM::ProviderError, Legion::LLM::ProviderDown, Legion::LLM::Errors::RoutingRejected then ['overloaded_error', 529]
                           else ['api_error', 500]
                           end
            assembler.on_failover_exhausted(error, type: type, status: status, message: 'The request could not be completed.')
          end

          # The legacy renderer can show end_turn for an unrecognized stop.
          # Require a successful provider stop as well as a completed message.
          def self.terminal?(response:, stop_reason:, **)
            %w[end_turn stop_sequence].include?(stop_reason) && %w[end_turn stop_sequence stop].include?(response.stop&.dig(:reason).to_s)
          end
        end
      end
    end
  end
end
