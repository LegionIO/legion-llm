# frozen_string_literal: true

require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/response_delivery'
require 'legion/llm/api/client_translators/shared_extractors'

module Legion
  module LLM
    module API
      module OpenAI
        # A wire reply is eligible only when its final assistant text reached the
        # renderer. Rack completion still owns confirmation of client delivery.
        class Reply
          include Legion::Logging::Helper
          include Legion::LLM::API::ClientTranslators::SharedExtractors

          attr_reader :wire_id

          # A client correlation ID can be a thread ID reused on every turn.
          # Keep it on the inference request, separate from the wire reply.
          def initialize(request_id:, client_id:, caller:, origin:, **)
            owner = caller[:requested_by]
            @eligible = origin.key?(:human_turn) && owner.is_a?(Hash) && owner[:type].to_s == 'human' && !owner[:principal_id].to_s.strip.empty?
            @wire_id = request_id
            return unless @eligible && client_id

            @wire_id = caller[:source] == 'openai_responses' ? "resp_#{SecureRandom.hex(16)}" : SecureRandom.uuid
          end

          def serialize(body:, response:, executor:, env:, **)
            json = Legion::JSON.dump(body)
            Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: body[:id]) if @eligible && visible?(body: body) && terminal?(response: response)
            Legion::LLM::API::ResponseDelivery.wrap(env: env, body: json)
          end

          def stream_finished!(assembler:, emitter:, executor:, env:, **)
            return unless @eligible && assembler.reply_rendered? && emitter.completed_response_id

            Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: emitter.completed_response_id)
          end

          def legacy_stream_finished!(evidence:, response:, executor:, response_id:, env:, **)
            return unless @eligible && evidence.reply_rendered?(response: response)

            Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: response_id)
          end

          private

          def terminal?(response:)
            %w[end_turn stop_sequence stop].include?(response.stop&.dig(:reason).to_s) && !extract_content_text(response.message).strip.empty?
          end

          def visible?(body:)
            case body[:object]
            when 'chat.completion'
              choice = body[:choices].first
              choice[:finish_reason] == 'stop' && !choice.dig(:message, :content).to_s.strip.empty?
            when 'response'
              return false unless body[:status] == 'completed'
              return false if body[:output].any? { |item| item[:type] == 'function_call' }

              body[:output].any? do |item|
                next unless item[:type] == 'message' && item[:role] == 'assistant' && item[:status] == 'completed'

                item[:content].any? { |part| part[:type] == 'output_text' && !part[:text].to_s.strip.empty? }
              end
            end
          end
        end
      end
    end
  end
end
