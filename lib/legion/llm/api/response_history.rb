# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'legion/llm/inference/conversation'

module Legion
  module LLM
    module API
      module ResponseHistory
        include Legion::Logging::Helper

        private

        # Use the executor's owner scope before sending any response headers.
        # Unknown IDs can start a new conversation.
        def require_current_history!(conversation_id:, requested_by:, input:, dialect: :openai, **)
          return unless conversation_id

          history = Legion::LLM::Inference::Conversation
          key = history.history_key(conversation_id: conversation_id, requested_by: requested_by)
          ids = input.is_a?(Array) ? input.filter_map { |item| item[:id] if item.is_a?(Hash) } : []
          return unless history.tombstoned?(conversation_id: key, item_ids: ids)

          message = 'Conversation or item not found.'
          body = case dialect
                 when :native then { error: { code: 'conversation_not_found', message: message } }
                 when :anthropic then { type: 'error', error: { type: 'not_found_error', message: message } }
                 else { error: { message: message, type: 'invalid_request_error', code: 'conversation_not_found', param: nil } }
                 end
          halt 404, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(body)
        end
      end
    end
  end
end
