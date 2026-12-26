# frozen_string_literal: true

require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/anthropic/reply'
require 'legion/llm/api/debug_formats'
require 'legion/llm/api/client_translators/anthropic_messages'
require 'legion/llm/api/stream_assembler'
require 'legion/llm/inference/steps/human_turn'
require 'legion/llm/types'
require_relative '../translators/anthropic_request'
require_relative '../translators/anthropic_response'

module Legion
  module LLM
    module API
      module Anthropic
        module Messages
          extend Legion::Logging::Helper

          def self.registered(app) # rubocop:disable Metrics/AbcSize
            log.debug('[llm][api][anthropic][messages] registering POST /v1/messages')

            app.post '/v1/messages' do
              require_llm!

              body = parse_request_body
              validate_required!(body, :model, :messages, :max_tokens)

              request_id = body[:request_id] || "msg_#{SecureRandom.hex(12)}"
              log.debug("[llm][api][anthropic][messages] action=received request_id=#{request_id} model=#{body[:model]}")

              normalized = Legion::LLM::API::Translators::AnthropicRequest.normalize(body)
              translator = Legion::LLM::API::ClientTranslators::AnthropicMessages.new
              streaming  = normalized[:stream] == true && request.preferred_type.to_s.include?('text/event-stream')
              log.debug("[llm][api][anthropic][messages] action=normalized stream=#{streaming} messages=#{normalized[:messages].size}")

              require 'legion/llm/inference/request'  unless defined?(Legion::LLM::Inference::Request)
              require 'legion/llm/inference/executor' unless defined?(Legion::LLM::Inference::Executor)

              conversation = Legion::LLM::API::ClientTranslators::AnthropicMessages.conversation_id(body: body, env: env)
              server_caller = build_server_caller(source: 'anthropic_compat', path: request.path, env: env)
              require_current_history!(conversation_id: conversation, requested_by: server_caller[:requested_by], input: body[:messages], dialect: :anthropic)
              current = body[:messages].last unless Legion::LLM::API::DebugFormats.canonical_format?(env) || Legion::LLM::API::DebugFormats.echo_request?(env)
              origin = Legion::LLM::Inference::Steps::HumanTurn.origin(body: body, env: env, current: current, conversation: conversation)
              pipeline_request = Legion::LLM::Inference::Request.build(
                history_mode:    body.fetch(:history_mode, :replay),
                id:              request_id,
                conversation_id: conversation,
                metadata:        origin,
                messages:        normalized[:messages],
                system:          translator.extract_system_text(normalized[:system]),
                routing:         normalized[:routing],
                tools:           Legion::LLM::API::Anthropic::Messages.build_tool_classes(tool_specs: normalized[:tools] || []),
                caller:          server_caller,
                stream:          streaming,
                thinking:        body[:thinking],
                cache:           { strategy: :default, cacheable: true },
                **Legion::LLM::API::ClientTranslators::SharedExtractors.inference_controls(body: body, env: env)
              )

              executor = Legion::LLM::Inference::Executor.new(pipeline_request)
              executor.client_closed = env['puma.connection_closed?'] if env['puma.connection_closed?']
              model = body[:model]

              if streaming
                preflight_lane = executor.stream_preflight!
                message_id = Legion::LLM::API::Anthropic::Reply.message_id(request: pipeline_request, client_id: body[:request_id], executor: executor)
                content_type 'text/event-stream'
                headers 'Cache-Control'     => 'no-cache',
                        'Connection'        => 'keep-alive',
                        'X-Accel-Buffering' => 'no'

                rendered = stream do |out|
                  emitter = translator.events_emitter(out, request_id: message_id || request_id, model: model)
                  assembler = Legion::LLM::API::StreamAssembler.new(
                    emitter: emitter, request_id: request_id, model: model, initial_lane: preflight_lane || { id: 'unknown:pending' }
                  )
                  pipeline_response = executor.call_stream(stream_observer: assembler) { |chunk| assembler.push(chunk) }
                  assembler.finalize(pipeline_response)

                  routing = pipeline_response.respond_to?(:routing) ? (pipeline_response.routing || {}) : {}
                  log.info(
                    "[llm][api][anthropic][messages] action=stream_complete request_id=#{request_id} " \
                    "model=#{routing[:model] || routing['model'] || model} stream=true"
                  )
                  if message_id && assembler.reply_rendered? && emitter.completed_response_id == message_id
                    Legion::LLM::API::ResponseDelivery.rendered!(env: env, executor: executor, response_id: emitter.completed_response_id) do
                      assembler.safe_replay_snapshot[:emitted_text]
                    end
                    digest = emitter.progress_digest
                    Legion::LLM::API::ResponseDelivery.rendered_transcript!(env: env, executor: executor) { digest } if digest
                  end
                rescue Legion::LLM::API::StreamAssembler::StreamClosed, IOError, Errno::EPIPE => e
                  handle_exception(e, level: :warn, operation: 'llm.api.anthropic.messages.disconnect', request_id: request_id)
                rescue Legion::LLM::LLMError => e
                  handle_exception(e, level: :error, operation: 'llm.api.anthropic.messages.stream', request_id: request_id)
                  Legion::LLM::API::Anthropic::Reply.stream_error!(assembler: assembler, error: e)
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false, operation: 'llm.api.anthropic.messages.stream', request_id: request_id)
                end
                Legion::LLM::API::ResponseDelivery.wrap(env: env, body: rendered)
              else
                pipeline_response = executor.call
                message_id = Legion::LLM::API::Anthropic::Reply.message_id(request: pipeline_request, client_id: body[:request_id], executor: executor)
                formatted = Legion::LLM::API::Translators::AnthropicResponse.format(
                  pipeline_response,
                  model:      model,
                  request_id: message_id || request_id
                )

                routing = pipeline_response.respond_to?(:routing) ? (pipeline_response.routing || {}) : {}
                log.info(
                  "[llm][api][anthropic][messages] action=completed request_id=#{request_id} " \
                  "model=#{routing[:model] || routing['model'] || model} stream=false"
                )

                content_type :json
                status 200
                Legion::LLM::API::Anthropic::Reply.serialize(body: formatted, response: pipeline_response, message_id: message_id, executor: executor, env: env)
              end
            rescue Legion::LLM::Errors::InvalidRequest => e
              translate_invalid_request(e, dialect: :anthropic, operation: 'llm.api.anthropic.messages.invalid_request')
            rescue Legion::LLM::Errors::InvalidHeader => e
              translate_invalid_header(e, operation: 'llm.api.anthropic.messages.invalid_header')
            rescue Legion::LLM::Errors::NoLaneAvailable => e
              translate_no_lane_available(e, operation: 'llm.api.anthropic.messages.no_lane_available')
            rescue Legion::LLM::Errors::EscalationExhausted => e
              translate_escalation_exhausted(e, operation: 'llm.api.anthropic.messages.escalation_exhausted')
            rescue Legion::LLM::Errors::RoutingRejected => e
              translate_routing_rejected(e, dialect: :anthropic, operation: 'llm.api.anthropic.messages.routing_rejected')
            rescue Legion::LLM::AuthError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.anthropic.messages.auth')
              content_type :json
              status 401
              Legion::JSON.dump({ type: 'error', error: { type: 'authentication_error', message: e.message } })
            rescue Legion::LLM::RateLimitError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.anthropic.messages.rate_limit')
              content_type :json
              status 429
              Legion::JSON.dump({ type: 'error', error: { type: 'rate_limit_error', message: e.message } })
            rescue Legion::LLM::ContextOverflow => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.anthropic.messages.context')
              content_type :json
              status 400
              Legion::JSON.dump({ type: 'error', error: { type: 'invalid_request_error', message: e.message } })
            rescue Legion::LLM::ProviderDown, Legion::LLM::ProviderError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.anthropic.messages.provider')
              content_type :json
              status 529
              Legion::JSON.dump({ type: 'error', error: { type: 'overloaded_error', message: e.message } })
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: 'llm.api.anthropic.messages')
              content_type :json
              status 500
              Legion::JSON.dump({ type: 'error', error: { type: 'api_error', message: e.message } })
            end

            log.debug('[llm][api][anthropic][messages] POST /v1/messages registered')
          end

          def self.build_tool_classes(tool_specs:, **)
            return [] if tool_specs.empty?

            tool_specs.filter_map do |spec|
              next unless spec.is_a?(Hash) && spec[:name].to_s.length.positive?

              tname  = spec[:name].to_s
              tdesc  = spec[:description].to_s
              tschema = spec[:parameters] || {}

              begin
                Legion::LLM::Types::ToolDefinition.build(
                  name:        tname,
                  description: tdesc,
                  parameters:  tschema,
                  source:      { type: :client, executable: true }
                )
              rescue StandardError => e
                log.warn("[llm][api][anthropic][messages] build_tool_classes failed name=#{tname} error=#{e.message}")
                nil
              end
            end
          end
        end
      end
    end
  end
end
