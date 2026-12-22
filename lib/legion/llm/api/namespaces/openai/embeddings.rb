# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/llm/api/namespaces/helpers'
require 'legion/llm/api/openai/embeddings'
require 'legion/llm/api/translators/openai_response'

module Legion
  module LLM
    module API
      module Namespaces
        module OpenAI
          module Embeddings
            extend Legion::Logging::Helper

            def self.registered(app)
              log.debug('[llm][api][namespaces][openai][embeddings] registering routes')

              app.post '/v1/embeddings' do
                require_llm!
                body  = parse_request_body
                input = body[:input]

                if input.nil? || (input.respond_to?(:empty?) && input.empty?)
                  return openai_error('input is required', type: 'invalid_request_error',
                                                          param: 'input', code: nil, status_code: 400)
                end

                first_result, response_body = Legion::LLM::API::OpenAI::Embeddings.response(body: body, env: env)
                selected_model = first_result.fetch(:model)
                set_routing_response_headers(routing: first_result)
                log.info("[llm][api][namespaces][openai][embeddings] action=complete model=#{selected_model} entries=#{response_body[:data].size}")

                Legion::LLM::Audit.emit_prompt(
                  request_id:   SecureRandom.uuid,
                  caller:       build_server_caller(source: 'openai_embeddings', path: request.path, env: env),
                  routing:      { model: selected_model, provider: first_result.fetch(:provider).to_s },
                  tokens:       { input_tokens: response_body.dig(:usage, :prompt_tokens), output_tokens: 0 },
                  request_type: 'embedding',
                  timestamp:    Time.now
                )

                content_type :json
                Legion::JSON.dump(response_body)
              rescue Legion::LLM::Errors::InvalidHeader => e
                translate_invalid_header(e, operation: 'llm.api.namespaces.openai.embeddings.invalid_header')
              rescue Legion::LLM::Errors::InvalidRequest => e
                translate_invalid_request(e, dialect: :openai, operation: 'llm.api.namespaces.openai.embeddings.invalid_request')
              rescue Legion::LLM::AuthError => e
                handle_exception(e, level: :error, handled: true, operation: 'llm.api.namespaces.openai.embeddings.auth')
                openai_error(e.message, type: 'authentication_error', status_code: 401)
              rescue Legion::LLM::ProviderDown, Legion::LLM::ProviderError => e
                handle_exception(e, level: :error, handled: true, operation: 'llm.api.namespaces.openai.embeddings.provider')
                openai_error(e.message, type: 'server_error', status_code: 502)
              rescue Legion::LLM::Errors::RoutingRejected => e
                translate_routing_rejected(e, dialect: :openai, operation: 'llm.api.namespaces.openai.embeddings.routing_rejected')
              rescue StandardError => e
                handle_exception(e, level: :error, handled: false, operation: 'llm.api.namespaces.openai.embeddings')
                openai_error(e.message, type: 'server_error', status_code: 500)
              end

              log.debug('[llm][api][namespaces][openai][embeddings] routes registered')
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: 'llm.api.namespaces.openai.embeddings.register')
            end
          end
        end
      end
    end
  end
end
