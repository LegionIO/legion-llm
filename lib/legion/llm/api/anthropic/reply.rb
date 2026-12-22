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
          def self.message_id(request:, client_id:, **)
            return unless request.metadata[:human_turn]
            return unless request.caller.dig(:requested_by, :type).to_s == 'human'
            return if request.caller.dig(:requested_by, :principal_id).to_s.strip.empty?

            client_id ? "msg_#{SecureRandom.hex(12)}" : request.id
          end

          def self.serialize(body:, response:, message_id:, executor:, env:, **)
            rendered = Legion::JSON.dump(body)
            if message_id && message_id == body[:id] && terminal?(response: response, stop_reason: body[:stop_reason]) &&
               body[:content].any? { |block| block[:type] == 'text' && !block[:text].to_s.strip.empty? }
              Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: body[:id])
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

            Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: message_id)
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
