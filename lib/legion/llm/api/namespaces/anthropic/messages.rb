# frozen_string_literal: true

require 'sinatra/base'
require 'sinatra/extension'
require 'sinatra/namespace'
require 'legion/logging/helper'
require 'legion/llm/api/anthropic/reply'
require 'legion/llm/api/client_translators/anthropic_messages'
require 'legion/llm/api/stream_assembler'
require 'legion/llm/api/routing_error_mapper'
require 'legion/llm/api/debug_formats'
require 'legion/llm/inference/steps/human_turn'

module Legion
  module LLM
    module API
      module Namespaces
        module Anthropic
          # Sinatra extension for /v1/messages — parse → translate → execute → respond.
          # All translation lives in API::ClientTranslators::AnthropicMessages.
          module Messages
            extend Sinatra::Extension

            post '' do
              require_llm!
              validate_legion_routing_headers!(env)
              request_started_at = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              body = parse_request_body
              validate_anthropic_required!(body)

              translator = Legion::LLM::API::ClientTranslators::AnthropicMessages.new
              canonical_request = translator.parse_request(body, env)
              request_id = canonical_request.id
              model = body[:model]
              streaming = canonical_request.stream
              canonical_format = Legion::LLM::API::DebugFormats.canonical_format?(env)
              echo_request = Legion::LLM::API::DebugFormats.echo_request?(env)

              # Translation splits a user block around tool results. Only the
              # original final message can establish a new human action.
              current = body[:messages].last unless canonical_format || echo_request
              conversation = Legion::LLM::API::ClientTranslators::AnthropicMessages.conversation_id(body: body, env: env)
              server_caller = build_server_caller(source: 'anthropic_compat', path: request.path, env: env)
              require_current_history!(conversation_id: conversation, requested_by: server_caller[:requested_by], input: body[:messages], dialect: :anthropic)
              origin = Legion::LLM::Inference::Steps::HumanTurn.origin(body: body, env: env, current: current, conversation: conversation)

              inference_request = translator.build_inference_request(
                canonical_request,
                request_id:    request_id,
                origin:        origin,
                server_caller: server_caller,
                modality:      detect_modality(canonical_request.messages.map { |m| m.respond_to?(:to_h) ? m.to_h : m })
              )

              log.info("[llm][api][anthropic] action=request request_id=#{request_id} " \
                       "messages=#{canonical_request.messages.size} tools=#{canonical_request.tools.size} stream=#{streaming}")

              executor = Legion::LLM::Inference::Executor.new(inference_request)
              executor.client_closed = env['puma.connection_closed?'] if env['puma.connection_closed?']
              conv_id = inference_request.conversation_id

              if streaming
                # SSOT v3 §19: select + acquire the exact lane BEFORE opening SSE.
                # A routing rejection raises Errors::RoutingRejected here (rescued
                # below → RoutingErrorMapper) instead of an SSE error after headers.
                preflight_lane = executor.stream_preflight!
                message_id = Legion::LLM::API::Anthropic::Reply.message_id(request: inference_request, client_id: env['HTTP_X_CLIENT_REQUEST_ID'], executor: executor)

                content_type 'text/event-stream'
                headers 'Cache-Control' => 'no-cache', 'Connection' => 'keep-alive',
                        'X-Accel-Buffering' => 'no', 'X-Legion-Conversation-Id' => conv_id

                rendered = stream do |out|
                  emitter = if canonical_format
                              Legion::LLM::API::DebugFormats.canonical_event_emitter(out)
                            else
                              translator.events_emitter(out, request_id: message_id || request_id, model: model, conv_id: conv_id)
                            end
                  Legion::LLM::API::DebugFormats.emit_echo_request_sse(out, canonical_request) if echo_request

                  assembler = Legion::LLM::API::StreamAssembler.new(
                    emitter:      emitter,
                    request_id:   request_id,
                    model:        model,
                    input_tokens: estimate_input_tokens(inference_request.messages),
                    initial_lane: preflight_lane || { id: 'unknown:pending' }
                  )
                  pipeline_response = executor.call_stream(stream_observer: assembler) do |chunk|
                    assembler.push(chunk)
                  end
                  assembler.finalize(pipeline_response)
                  log_api_completion_summary(
                    namespace:         'anthropic',
                    request_id:        request_id,
                    pipeline_response: pipeline_response,
                    stream:            true,
                    started_at:        request_started_at
                  )
                  if message_id && assembler.reply_rendered? && emitter.completed_response_id == message_id
                    Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: emitter.completed_response_id) do
                      assembler.safe_replay_snapshot[:emitted_text]
                    end
                    digest = emitter.progress_digest
                    Legion::LLM::API::ResponseDelivery.rendered_transcript!(env: env, executor: executor) { digest } if digest
                  end
                rescue Legion::LLM::API::StreamAssembler::StreamClosed
                  # Client disconnected — assembler logged the disconnect; treat as cancellation (G10).
                rescue IOError, Errno::EPIPE
                  # Client disconnected mid-write before assembler caught it.
                rescue Legion::LLM::LLMError => e
                  handle_exception(e, level: :error, operation: 'llm.ns.anthropic.messages.stream', request_id: request_id)
                  Legion::LLM::API::Anthropic::Reply.stream_error!(assembler: assembler, error: e)
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false,
                                      operation: 'llm.ns.anthropic.messages.stream', request_id: request_id)
                end
                Legion::LLM::API::ResponseDelivery.wrap(env: env, body: rendered)
              else
                pipeline_response = executor.call
                message_id = Legion::LLM::API::Anthropic::Reply.message_id(request: inference_request, client_id: env['HTTP_X_CLIENT_REQUEST_ID'], executor: executor)
                log_api_completion_summary(
                  namespace:         'anthropic',
                  request_id:        request_id,
                  pipeline_response: pipeline_response,
                  stream:            false,
                  started_at:        request_started_at
                )
                set_routing_response_headers(pipeline_response: pipeline_response)

                if canonical_format
                  status_code, response_headers, body_string = Legion::LLM::API::DebugFormats.render_canonical_response(
                    pipeline_response, canonical_request: canonical_request, env: env
                  )
                  status status_code
                  response_headers.each { |k, v| headers k => v }
                  headers 'X-Legion-Conversation-Id' => conv_id
                  body_string
                else
                  formatted = translator.format_response(pipeline_response, model: model, request_id: message_id || request_id)
                  formatted = Legion::LLM::API::DebugFormats.attach_echo_request(formatted, canonical_request) if echo_request

                  headers 'X-Legion-Conversation-Id' => conv_id
                  content_type :json
                  status 200
                  Legion::LLM::API::Anthropic::Reply.serialize(body: formatted, response: pipeline_response, message_id: message_id, executor: executor, env: env)
                end
              end
            rescue Legion::LLM::Errors::InvalidRequest => e
              handle_exception(e, level: :warn, handled: true, operation: 'llm.ns.anthropic.messages.invalid_request')
              anthropic_error('invalid_request_error', e.message, status_code: 400)
            rescue Legion::LLM::Errors::NoLaneAvailable => e
              translate_no_lane_available(e, operation: 'llm.ns.anthropic.messages.no_lane', client: :anthropic)
            rescue Legion::LLM::Errors::EscalationExhausted => e
              translate_escalation_exhausted(e, operation: 'llm.ns.anthropic.messages.exhausted', client: :anthropic)
            rescue Legion::LLM::Errors::InvalidHeader => e
              translate_invalid_header(e, operation: 'llm.ns.anthropic.messages.invalid_header', client: :anthropic)
            rescue Legion::LLM::Errors::RoutingRejected => e
              translate_routing_rejected(e, dialect: :anthropic, operation: 'llm.ns.anthropic.messages.routing_rejected')
            rescue Legion::LLM::AuthError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.ns.anthropic.messages.auth')
              anthropic_error('authentication_error', e.message, status_code: 401)
            rescue Legion::LLM::RateLimitError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.ns.anthropic.messages.rate_limit')
              anthropic_error('rate_limit_error', e.message, status_code: 429)
            rescue Legion::LLM::ContextOverflow => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.ns.anthropic.messages.context')
              anthropic_error('invalid_request_error', e.message, status_code: 400)
            rescue Legion::LLM::ProviderDown, Legion::LLM::ProviderError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.ns.anthropic.messages.provider')
              anthropic_error('overloaded_error', e.message, status_code: 529)
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: 'llm.ns.anthropic.messages')
              anthropic_error('api_error', e.message, status_code: 500)
            end

            helpers do
              def validate_anthropic_required!(body)
                missing = []
                missing << 'messages' if body[:messages].nil? || !body[:messages].is_a?(Array) || body[:messages].empty?
                missing << 'max_tokens' if body[:max_tokens].nil?
                return if missing.empty?

                halt 400, { 'Content-Type' => 'application/json' },
                     Legion::JSON.dump({ type:  'error',
                                         error: { type: 'invalid_request_error', message: "missing required fields: #{missing.join(', ')}" } })
              end

              def estimate_input_tokens(messages)
                # @request.messages is Array<Canonical::Message>; legacy Hash
                # entries (test doubles) still count by content.
                chars = messages.sum do |m|
                  content = m.is_a?(Hash) ? (m[:content] || m['content']) : m.text
                  content.to_s.length
                end
                (chars / 4.0).ceil
              end
            end
          end
        end
      end
    end
  end
end
