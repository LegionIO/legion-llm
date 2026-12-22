# frozen_string_literal: true

require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/anthropic/reply'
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
              streaming  = normalized[:stream] == true && request.preferred_type.to_s.include?('text/event-stream')
              log.debug("[llm][api][anthropic][messages] action=normalized stream=#{streaming} messages=#{normalized[:messages].size}")

              require 'legion/llm/inference/request'  unless defined?(Legion::LLM::Inference::Request)
              require 'legion/llm/inference/executor' unless defined?(Legion::LLM::Inference::Executor)

              conversation = Legion::LLM::API::ClientTranslators::AnthropicMessages.conversation_id(body: body, env: env)
              server_caller = build_server_caller(source: 'anthropic_compat', path: request.path, env: env)
              require_current_history!(conversation_id: conversation, requested_by: server_caller[:requested_by], input: body[:messages], dialect: :anthropic)
              origin = Legion::LLM::Inference::Steps::HumanTurn.origin(body: body, env: env, current: body[:messages].last, conversation: conversation)
              pipeline_request = Legion::LLM::Inference::Request.build(
                history_mode:    body.fetch(:history_mode, :replay),
                id:              request_id,
                conversation_id: conversation,
                metadata:        origin,
                messages:        normalized[:messages],
                system:          normalized[:system],
                routing:         normalized[:routing],
                tools:           Legion::LLM::API::Anthropic::Messages.build_tool_classes(tool_specs: normalized[:tools] || []),
                caller:          server_caller,
                stream:          streaming,
                thinking:        body[:thinking],
                cache:           { strategy: :default, cacheable: true },
                **Legion::LLM::API::ClientTranslators::SharedExtractors.inference_controls(body: body, env: env)
              )

              executor = Legion::LLM::Inference::Executor.new(pipeline_request)
              model = body[:model]

              if streaming
                executor.stream_preflight!
                message_id = Legion::LLM::API::Anthropic::Reply.message_id(request: pipeline_request, client_id: body[:request_id], executor: executor)
                content_type 'text/event-stream'
                headers 'Cache-Control'     => 'no-cache',
                        'Connection'        => 'keep-alive',
                        'X-Accel-Buffering' => 'no'

                rendered = stream do |out|
                  full_text = +''
                  text_delta_lines = [] # buffer in-stream deltas until we know if tool calls exist
                  evidence = Legion::LLM::API::StreamAssembler::DeliveryEvidence.new

                  pipeline_response = executor.call_stream do |chunk|
                    text = evidence.text_delta(chunk: chunk)
                    next if text.empty?

                    full_text << text
                    delta_event = Legion::LLM::API::Translators::AnthropicResponse.format_chunk(text)
                    text_delta_lines << "event: content_block_delta\ndata: #{Legion::JSON.dump(delta_event)}\n\n"
                  end

                  events = Legion::LLM::API::Translators::AnthropicResponse.streaming_events(
                    pipeline_response,
                    model:      model,
                    request_id: message_id || request_id,
                    full_text:  full_text
                  )

                  events.each do |event_name, payload|
                    # Keep the original deltas inside the renderer's text block.
                    # It omits this block for tool arguments and tool-only turns.
                    if event_name == 'content_block_delta'
                      text_delta_lines.each { |line| out << line } if payload.dig(:delta, :type) == 'text_delta'
                      next
                    end

                    out << "event: #{event_name}\ndata: #{Legion::JSON.dump(payload)}\n\n"
                  end

                  routing = pipeline_response.respond_to?(:routing) ? (pipeline_response.routing || {}) : {}
                  log.info(
                    "[llm][api][anthropic][messages] action=stream_complete request_id=#{request_id} " \
                    "model=#{routing[:model] || routing['model'] || model} stream=true"
                  )
                  if message_id && evidence.reply_rendered?(response: pipeline_response)
                    Legion::LLM::API::Anthropic::Reply.stream_finished!(events: events, message_id: message_id, executor: executor, env: env)
                  end
                rescue StandardError => e
                  handle_exception(e, level: :error, handled: false, operation: 'llm.api.anthropic.messages.stream', request_id: request_id)
                  out << "event: error\ndata: #{Legion::JSON.dump({ type: 'error', error: { type: 'api_error', message: e.message } })}\n\n"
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
