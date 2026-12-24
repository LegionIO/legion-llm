# frozen_string_literal: true

require 'digest/sha2'
require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/response_delivery'
require 'legion/llm/api/client_translators/shared_extractors'
require 'legion/llm/api/translators/openai_response'

module Legion
  module LLM
    module API
      module OpenAI
        # A wire reply is eligible only when its final assistant text reached the
        # renderer. Rack completion still owns confirmation of client delivery.
        class Reply
          include Legion::Logging::Helper
          include Legion::LLM::API::ClientTranslators::SharedExtractors

          # A client correlation ID can be a thread ID reused on every turn.
          # Keep it on the inference request, separate from the wire reply.
          def initialize(request_id:, client_id:, caller:, origin:, **)
            owner = caller[:requested_by]
            @request_id = request_id
            @eligible = (origin.key?(:human_turn) || origin.key?(:tool_return)) && owner.is_a?(Hash) && owner[:type].to_s == 'human' && !owner[:principal_id].to_s.strip.empty?
            @client_id = client_id
            @responses = caller[:source] == 'openai_responses'
          end

          def wire_id(executor: nil, **)
            return @request_id unless @eligible && @client_id

            @wire_id ||= if executor && !executor.human_reply_reference?(client_id: @client_id)
                           @request_id
                         elsif @responses
                           "resp_#{SecureRandom.hex(16)}"
                         else
                           SecureRandom.uuid
                         end
          end

          def serialize(body:, response:, executor:, env:, **)
            json = Legion::JSON.dump(body)
            text = @eligible && terminal?(response: response) ? rendered_answer(body: body) : nil
            unless text.to_s.strip.empty?
              Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: body[:id]) do
                next text unless body[:object] == 'chat.completion' && response.tools&.any?

                answer = extract_content_text(response.message)
                answer if text == Legion::LLM::API::Translators::OpenAIResponse.with_server_transcript(response: response, content: answer)
              end
              Legion::LLM::API::ResponseDelivery.rendered_transcript!(env: env, executor: executor) { Digest::SHA256.hexdigest(text) } if body[:object] == 'chat.completion'
            end
            Legion::LLM::API::ResponseDelivery.wrap(env: env, body: json)
          end

          def stream_finished!(assembler:, emitter:, executor:, env:, **, &)
            return unless @eligible && assembler.reply_rendered? && emitter.completed_response_id

            delivery = { env: env, executor: executor, response_id: emitter.completed_response_id }
            progress = emitter.completed_progress if @responses
            delivery[:progress] = progress if progress
            Legion::LLM::API::ResponseDelivery.rendered!(**delivery) do
              assembler.safe_replay_snapshot[:emitted_text]
            end
            Legion::LLM::API::ResponseDelivery.rendered_transcript!(env: env, executor: executor, &) if block_given?
          end

          def legacy_stream_finished!(evidence:, response:, executor:, response_id:, env:, transcript: nil, **)
            return unless @eligible

            text = yield
            return unless evidence.reply_rendered?(response: response, emitted: text)

            Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: response_id) { text }
            return if transcript.to_s.empty?

            Legion::LLM::API::ResponseDelivery.rendered_transcript!(env: env, executor: executor) do
              Digest::SHA256.new.update(transcript).update(text).hexdigest
            end
          end

          private

          def terminal?(response:)
            %w[end_turn stop_sequence stop].include?(response.stop&.dig(:reason).to_s) && !extract_content_text(response.message).strip.empty?
          end

          def rendered_answer(body:)
            case body[:object]
            when 'chat.completion'
              choice = body[:choices].first
              choice.dig(:message, :content) if choice[:finish_reason] == 'stop'
            when 'response'
              return unless body[:status] == 'completed'
              return if body[:output].any? { |item| item[:type] == 'function_call' }

              message = body[:output].reverse_each.find do |item|
                item[:type] == 'message' && item[:role] == 'assistant' && item[:status] == 'completed'
              end
              return unless message

              message[:content].reverse_each.find { |part| part[:type] == 'output_text' }&.dig(:text)
            end
          end
        end
      end
    end
  end
end
