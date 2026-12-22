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
            module Items
              extend Legion::Logging::Helper

              def self.registered(app) # rubocop:disable Metrics/AbcSize
                log.debug('[llm][api][namespaces][openai][items] registering routes')

                # POST /v1/conversations/:id/items
                app.post '/v1/conversations/:id/items' do
                  require_llm!
                  conv_id = params[:id]
                  history_key = Legion::LLM::Inference::Conversation.history_key(conversation_id: conv_id, requested_by: identity_caller_hash(env)[:requested_by])
                  body = parse_request_body
                  validate_required!(body, :role, :content)

                  unless Legion::LLM::Inference::Conversation.conversation_exists?(history_key)
                    halt 404, { 'Content-Type' => 'application/json' },
                         Legion::JSON.dump({ error: { message: "Conversation '#{conv_id}' not found.",
                                                      type: 'invalid_request_error', code: 'conversation_not_found' } })
                  end

                  role    = body[:role].to_sym
                  content = body[:content]

                  msg = Legion::LLM::Inference::Conversation.append(history_key, role: role, content: content)
                  log.debug("[llm][api][openai][items] action=create conv_id=#{conv_id} item_id=#{msg[:id]} role=#{role}")

                  content_type :json
                  status 200
                  Legion::JSON.dump({
                                      id:         msg[:id],
                                      object:     'conversation.item',
                                      conv_id:    conv_id,
                                      role:       role.to_s,
                                      content:    content,
                                      created_at: msg[:created_at].to_i
                                    })
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.items.create')
                  openai_error(e.message, type: 'server_error', code: 'internal_error', status_code: 500)
                end

                # GET /v1/conversations/:id/items (list)
                app.get '/v1/conversations/:id/items' do
                  require_llm!
                  conv_id = params[:id]
                  history_key = Legion::LLM::Inference::Conversation.history_key(conversation_id: conv_id, requested_by: identity_caller_hash(env)[:requested_by])
                  limit   = params[:limit]&.to_i || 100
                  after   = params[:after]

                  unless Legion::LLM::Inference::Conversation.conversation_exists?(history_key)
                    halt 404, { 'Content-Type' => 'application/json' },
                         Legion::JSON.dump({ error: { message: "Conversation '#{conv_id}' not found.",
                                                      type: 'invalid_request_error', code: 'conversation_not_found' } })
                  end

                  # Check conversation tombstone
                  conv_meta = Legion::LLM::Inference::Conversation.read_metadata(history_key) || {}
                  if conv_meta[:title] == '__deleted__'
                    halt 404, { 'Content-Type' => 'application/json' },
                         Legion::JSON.dump({ error: { message: "Conversation '#{conv_id}' not found.",
                                                      type: 'invalid_request_error', code: 'conversation_not_found' } })
                  end

                  msgs = Legion::LLM::Inference::Conversation.messages(history_key)
                  msgs = msgs.reject { |m| m[:__deleted__] }

                  if after
                    idx = msgs.index { |m| m[:id] == after }
                    msgs = msgs[(idx + 1)..] if idx
                  end

                  msgs = msgs.first(limit)
                  log.debug("[llm][api][openai][items] action=list conv_id=#{conv_id} count=#{msgs.size}")

                  content_type :json
                  status 200
                  Legion::JSON.dump({
                                      object:   'list',
                                      data:     msgs.map { |m| Items.serialize_item(m, conv_id) },
                                      has_more: false,
                                      first_id: msgs.first&.dig(:id),
                                      last_id:  msgs.last&.dig(:id)
                                    })
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.items.list')
                  openai_error(e.message, type: 'server_error', code: 'internal_error', status_code: 500)
                end

                # GET /v1/conversations/:id/items/:item_id
                app.get '/v1/conversations/:id/items/:item_id' do
                  require_llm!
                  conv_id = params[:id]
                  history_key = Legion::LLM::Inference::Conversation.history_key(conversation_id: conv_id, requested_by: identity_caller_hash(env)[:requested_by])
                  item_id = params[:item_id]

                  unless Legion::LLM::Inference::Conversation.conversation_exists?(history_key)
                    halt 404, { 'Content-Type' => 'application/json' },
                         Legion::JSON.dump({ error: { message: "Conversation '#{conv_id}' not found.",
                                                      type: 'invalid_request_error', code: 'conversation_not_found' } })
                  end

                  msgs = Legion::LLM::Inference::Conversation.raw_messages(history_key)
                  msg  = msgs.find { |m| m[:id] == item_id }

                  unless msg
                    halt 404, { 'Content-Type' => 'application/json' },
                         Legion::JSON.dump({ error: { message: "Item '#{item_id}' not found.",
                                                      type: 'invalid_request_error', code: 'item_not_found' } })
                  end

                  log.debug("[llm][api][openai][items] action=get item_id=#{item_id}")
                  content_type :json
                  status 200
                  Legion::JSON.dump(Items.serialize_item(msg, conv_id))
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.items.get')
                  openai_error(e.message, type: 'server_error', code: 'internal_error', status_code: 500)
                end

                # DELETE /v1/conversations/:id/items/:item_id
                app.delete '/v1/conversations/:id/items/:item_id' do
                  require_llm!
                  conv_id = params[:id]
                  history_key = Legion::LLM::Inference::Conversation.history_key(conversation_id: conv_id, requested_by: identity_caller_hash(env)[:requested_by])
                  item_id = params[:item_id]

                  unless Legion::LLM::Inference::Conversation.conversation_exists?(history_key)
                    halt 404, { 'Content-Type' => 'application/json' },
                         Legion::JSON.dump({ error: { message: "Conversation '#{conv_id}' not found.",
                                                      type: 'invalid_request_error', code: 'conversation_not_found' } })
                  end

                  msg = Legion::LLM::Inference::Conversation.tombstone_item(conversation_id: history_key, item_id: item_id)

                  unless msg
                    halt 404, { 'Content-Type' => 'application/json' },
                         Legion::JSON.dump({ error: { message: "Item '#{item_id}' not found.",
                                                      type: 'invalid_request_error', code: 'item_not_found' } })
                  end

                  log.debug("[llm][api][openai][items] action=delete item_id=#{item_id}")

                  content_type :json
                  status 200
                  Legion::JSON.dump({ id: item_id, object: 'conversation.item', deleted: true })
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.items.delete')
                  openai_error(e.message, type: 'server_error', code: 'internal_error', status_code: 500)
                end

                log.debug('[llm][api][namespaces][openai][items] routes registered')
              rescue StandardError => e
                handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.items.register')
              end

              def self.serialize_item(msg, conv_id)
                base = {
                  id:         msg[:id],
                  object:     'conversation.item',
                  conv_id:    conv_id,
                  role:       msg[:role].to_s,
                  content:    msg[:content],
                  created_at: msg[:created_at]&.to_i
                }

                # Tool result messages: role :tool → type "tool_result" with tool_use_id
                return serialize_tool_result(msg, base) if msg[:role].to_s == 'tool'

                # Assistant messages with tool_calls → structured content_blocks
                return serialize_assistant_with_tools(msg, base) if msg[:tool_calls]

                # Everything else: plain message item (backward-compatible)
                base.merge(type: 'message')
              end

              def self.serialize_tool_result(msg, base)
                # Convert { role: :tool, content: ..., tool_call_id: ..., name: ... }
                # → { type: "tool_result", tool_use_id: ..., content: [{ type: "text", text: ... }] }
                content = serialize_to_content_blocks(msg[:content])

                base.merge(
                  type:        'tool_result',
                  tool_use_id: msg[:tool_call_id],
                  name:        msg[:name],
                  content:     content
                )
              end

              def self.serialize_assistant_with_tools(msg, base)
                # Convert { role: :assistant, content: ..., tool_calls: [...] }
                # → { type: "message", content: [{ type: "text", ... }, { type: "tool_use", ... }] }
                blocks = []
                blocks << { type: 'text', text: msg[:content].to_s } unless msg[:content].to_s.empty?

                msg[:tool_calls].each do |tc|
                  tc = tc.to_h
                  blocks << {
                    type:  'tool_use',
                    id:    tc[:id] || tc['id'],
                    name:  tc[:name] || tc['name'],
                    input: tc[:arguments] || tc['arguments'] || {}
                  }
                end

                base.merge(
                  type:    'message',
                  content: blocks
                )
              end

              def self.serialize_to_content_blocks(content)
                return [{ type: 'text', text: content }] if content.is_a?(String)

                content.is_a?(Array) ? content.map { |block| serialize_to_content_blocks(block) }.flatten : [{ type: 'text', text: content.to_s }]
              end
            end
          end
        end
      end
    end
  end
end
