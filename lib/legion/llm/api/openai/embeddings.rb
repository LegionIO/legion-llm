# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/llm/api/client_translators/shared_extractors'
require 'legion/llm/api/translators/openai_response'
require 'legion/llm/errors'
require 'legion/llm/inference/request'
require 'legion/llm/inference/embed_pipeline'

module Legion
  module LLM
    module API
      module OpenAI
        module Embeddings
          extend Legion::Logging::Helper

          def self.registered(app)
            log.debug('[llm][api][openai][embeddings] registering POST /v1/embeddings + /api/llm/inference/v1/embeddings')

            handler = build_handler

            app.post('/v1/embeddings') { instance_exec(&handler) }
            app.post('/api/llm/inference/v1/embeddings') { instance_exec(&handler) }

            log.debug('[llm][api][openai][embeddings] routes registered')
          end

          # Both registrations use the same native call. A complete batch
          # keeps its order, duplicate entries and the selected model.
          def self.response(body:, env:, caller:, **)
            input = body[:input]
            texts = input.is_a?(Array) ? input : [input]
            raise Legion::LLM::Errors::InvalidRequest, 'input must be a string or an array of nonempty strings' unless texts.all? { |text| text.is_a?(String) && !text.empty? }

            dimensions = body[:dimensions]
            raise Legion::LLM::Errors::InvalidRequest, 'dimensions must be a positive integer' unless dimensions.nil? || (dimensions.is_a?(Integer) && dimensions.positive?)

            encoding = body[:encoding_format]
            raise Legion::LLM::Errors::InvalidRequest, 'encoding_format must be float or base64' unless encoding.nil? || %w[float base64].include?(encoding)

            routing = Legion::LLM::API::ClientTranslators::SharedExtractors.routing_headers(env: env)
            options = { model: body[:model] }
            raise Legion::LLM::Errors::InvalidRequest, 'model must be a nonempty string' unless options[:model].nil? || (options[:model].is_a?(String) && !options[:model].strip.empty?)

            options[:dimensions] = dimensions if dimensions
            unless routing.empty?
              # An explicit embedding model is an existing client constraint.
              # Never substitute a configured chat model for omitted input.
              routing['HTTP_X_LEGION_MODEL'] ||= body[:model] if body[:model]
              options[:request] = Legion::LLM::Inference::Request.build(
                messages: [], routing_headers: routing, extra: { embedding_dimensions: dimensions }.compact
              )
              options[:model] = options[:request].trusted_constraints.model
            end

            input_tokens = nil
            capture = ->(count) { input_tokens = count }
            options[:caller] = caller
            results = input.is_a?(Array) ? Legion::LLM.embed_batch(texts, **options, &capture) : [Legion::LLM.embed(input, **options, &capture)]
            raise Legion::LLM::ProviderError, 'incomplete embedding batch' unless results.size == texts.size

            selected = results.first
            rendered = Legion::LLM::API::Translators::OpenAIResponse.format_embeddings(
              results, model: selected.fetch(:model), input_tokens: input_tokens || 0, encoding_format: encoding.to_s
            )
            [selected, rendered]
          end

          def self.build_handler
            proc do
              require_llm!
              body = parse_request_body

              input = body[:input] || body['input']

              if input.nil? || (input.respond_to?(:empty?) && input.empty?)
                halt 400, { 'Content-Type' => 'application/json' },
                     Legion::JSON.dump({ error: { message: 'input is required',
                                                  type: 'invalid_request_error', param: 'input', code: nil } })
              end

              caller = build_server_caller(source: 'openai_embeddings', path: request.path, env: env)
              selected, response_body = Legion::LLM::API::OpenAI::Embeddings.response(body: body, env: env, caller: caller)
              headers 'X-Legion-Provider' => selected.fetch(:provider).to_s,
                      'X-Legion-Instance' => selected.fetch(:instance).to_s,
                      'X-Legion-Model'    => selected.fetch(:model).to_s
              log.info("[llm][api][openai][embeddings] action=complete model=#{selected[:model]} entries=#{response_body[:data].size}")
              content_type :json
              Legion::JSON.dump(response_body)
            rescue Legion::LLM::Errors::InvalidHeader => e
              translate_invalid_header(e, operation: 'llm.api.openai.embeddings.invalid_header')
            rescue Legion::LLM::Errors::InvalidRequest => e
              translate_invalid_request(e, dialect: :openai, operation: 'llm.api.openai.embeddings.invalid_request')
            rescue Legion::LLM::Errors::RoutingRejected => e
              translate_routing_rejected(e, dialect: :openai, operation: 'llm.api.openai.embeddings.routing_rejected')
            rescue Legion::LLM::AuthError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.openai.embeddings.auth')
              halt 401, { 'Content-Type' => 'application/json' },
                   Legion::JSON.dump({ error: { message: e.message, type: 'authentication_error' } })
            rescue Legion::LLM::ProviderDown, Legion::LLM::ProviderError => e
              handle_exception(e, level: :error, handled: true, operation: 'llm.api.openai.embeddings.provider')
              halt 502, { 'Content-Type' => 'application/json' },
                   Legion::JSON.dump({ error: { message: e.message, type: 'server_error' } })
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: 'llm.api.openai.embeddings')
              halt 500, { 'Content-Type' => 'application/json' },
                   Legion::JSON.dump({ error: { message: e.message, type: 'server_error' } })
            end
          end
        end
      end
    end
  end
end
