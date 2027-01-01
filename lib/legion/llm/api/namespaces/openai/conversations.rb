# frozen_string_literal: true

require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/namespaces/helpers'
require 'legion/llm/inference/conversation'

module Legion
  module LLM
    module API
      module Namespaces
        module OpenAI
          module Conversations
            extend Legion::Logging::Helper

            def self.update_metadata(history_key:, body:, **)
              changes = body[:metadata] || {}
              previous = Legion::LLM::Inference::Conversation.read_metadata(history_key) || {}
              title = changes.fetch(:title, previous[:title])
              model = changes.fetch(:model) { body.fetch(:model, previous[:model]) }
              Legion::LLM::Inference::Conversation.store_metadata(history_key, title: title, model: model)
            end

            def self.registered(app)
              log.debug('[llm][api][namespaces][openai][conversations] registering routes')

              app.post '/v1/conversations' do
                require_llm!
                body = parse_request_body
                conv_id = "conv_#{SecureRandom.hex(16)}"
                history_key = Legion::LLM::Inference::Conversation.history_key(conversation_id: conv_id, requested_by: identity_caller_hash(env)[:requested_by])

                model = body[:model].to_s
                title = body.dig(:metadata, :title)
                meta  = body[:metadata] || {}

                Legion::LLM::Inference::Conversation.create_conversation(history_key)
                Legion::LLM::Inference::Conversation.store_metadata(history_key, title: title, model: model.empty? ? nil : model)

                log.debug("[llm][api][openai][conversations] action=create conv_id=#{conv_id} model=#{model}")

                content_type :json
                status 200
                Legion::JSON.dump({
                  id:         conv_id,
                  object:     'conversation',
                  created_at: Time.now.to_i,
                  model:      model.empty? ? nil : model,
                  metadata:   meta
                }.compact)
              rescue StandardError => e
                handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.conversations.create')
                openai_error(e.message, type: 'server_error', code: 'internal_error', status_code: 500)
              end

              app.get '/v1/conversations/:id' do
                require_llm!
                conv_id = params[:id]
                history_key = Legion::LLM::Inference::Conversation.history_key(conversation_id: conv_id, requested_by: identity_caller_hash(env)[:requested_by])

                unless Legion::LLM::Inference::Conversation.conversation_exists?(history_key)
                  halt 404, { 'Content-Type' => 'application/json' },
                       Legion::JSON.dump({ error: { message: "Conversation '#{conv_id}' not found.",
                                                    type: 'invalid_request_error', code: 'conversation_not_found' } })
                end

                meta = Legion::LLM::Inference::Conversation.read_metadata(history_key) || {}

                msg_count = Legion::LLM::Inference::Conversation.messages(history_key, visible_only: true).size

                log.debug("[llm][api][openai][conversations] action=get conv_id=#{conv_id} messages=#{msg_count}")

                content_type :json
                status 200
                Legion::JSON.dump({
                  id:            conv_id,
                  object:        'conversation',
                  created_at:    nil,
                  model:         meta[:model],
                  title:         meta[:title],
                  message_count: msg_count
                }.compact)
              rescue StandardError => e
                handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.conversations.get')
                openai_error(e.message, type: 'server_error', code: 'internal_error', status_code: 500)
              end

              app.post '/v1/conversations/:id' do
                require_llm!
                conv_id = params[:id]
                history_key = Legion::LLM::Inference::Conversation.history_key(conversation_id: conv_id, requested_by: identity_caller_hash(env)[:requested_by])
                body = parse_request_body

                unless Legion::LLM::Inference::Conversation.conversation_exists?(history_key)
                  halt 404, { 'Content-Type' => 'application/json' },
                       Legion::JSON.dump({ error: { message: "Conversation '#{conv_id}' not found.",
                                                    type: 'invalid_request_error', code: 'conversation_not_found' } })
                end

                saved = Legion::LLM::API::Namespaces::OpenAI::Conversations.update_metadata(history_key: history_key, body: body)
                halt 404, openai_error('Conversation not found.', type: 'invalid_request_error', code: 'conversation_not_found', status_code: 404) unless saved
                log.debug("[llm][api][openai][conversations] action=update conv_id=#{conv_id}")

                content_type :json
                status 200
                Legion::JSON.dump(
                  {
                    id:       conv_id,
                    object:   'conversation',
                    metadata: body[:metadata] || {}
                  }
                )
              rescue StandardError => e
                handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.conversations.update')
                openai_error(e.message, type: 'server_error', code: 'internal_error', status_code: 500)
              end

              app.delete '/v1/conversations/:id' do
                require_llm!
                conv_id = params[:id]
                history_key = Legion::LLM::Inference::Conversation.history_key(conversation_id: conv_id, requested_by: identity_caller_hash(env)[:requested_by])

                unless Legion::LLM::Inference::Conversation.tombstone_conversation(conversation_id: history_key)
                  halt 404, { 'Content-Type' => 'application/json' },
                       Legion::JSON.dump({ error: { message: "Conversation '#{conv_id}' not found.",
                                                    type: 'invalid_request_error', code: 'conversation_not_found' } })
                end

                log.debug("[llm][api][openai][conversations] action=delete conv_id=#{conv_id}")

                content_type :json
                status 200
                Legion::JSON.dump({ id: conv_id, object: 'conversation', deleted: true })
              rescue StandardError => e
                handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.conversations.delete')
                openai_error(e.message, type: 'server_error', code: 'internal_error', status_code: 500)
              end

              log.debug('[llm][api][namespaces][openai][conversations] routes registered')
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.conversations.register')
            end
          end
        end
      end
    end
  end
end
