# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/openai/embeddings'

RSpec.describe 'Embedding input and routing across API registrations' do
  let(:calls) { [] }
  let(:fault) { nil }
  let(:texts) { %w[first βeta first] }

  before do
    MatrixHelper.configure_for_fake!
    Legion::Settings[:llm][:default_model] = 'chat-only'
    Legion::Settings[:llm][:embedding][:cache][:enabled] = false
    SsotV3SnapshotFactory.reset!
    publish(id: 'primary', provider: 'fake', tier: :local, weight: 200)
    publish(id: 'secondary', provider: 'other', tier: :cloud, weight: 100)
    publish(id: 'disabled', provider: 'disabled', tier: :cloud, weight: 0)
  end

  after { MatrixHelper.restore_started_state! }

  def publish(id:, provider:, tier:, weight:, model: nil, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: model || "#{id}-embed", tier: tier, supported: %i[embed], capabilities: { embedding: :supported },
      embedding_dimensions: [2, 3], context: 200_000,
      weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }, base_weight: weight
    )
    callable = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |op, _args, options, _emit|
      calls << [id, op, options]
      raise Legion::Extensions::Llm::OverloadedError.new(nil, 'busy') if fault == :busy && id == 'primary'

      vectors = Array(options.fetch(:text)).map do |text|
        [text == 'βeta' ? 2.0 : 1.0, -2.5, 0.25].first(options.fetch(:dimensions, 2))
      end
      { embedding: fault == :partial ? vectors.first(1) : vectors, usage: { input_tokens: 5 } }
    end)
    SsotV3SnapshotFactory.activate(provider_family: provider, instance_id: id, drafts: [draft], callable: callable)
  end

  def submit(input:, routing: {}, **)
    headers = { 'CONTENT_TYPE' => 'application/json' }
    routing.each { |key, value| headers["HTTP_X_LEGION_#{key.to_s.upcase}"] = value }
    Rack::MockRequest.new(app).post(path, input: Legion::JSON.dump({ input: input, ** }), **headers)
  end

  %i[namespaces legacy alternate].each do |registration|
    context "using the #{registration} embedding path" do
      let(:path) { registration == :alternate ? '/api/llm/inference/v1/embeddings' : '/v1/embeddings' }
      let(:app) do
        next MatrixHelper.app_class if registration == :namespaces

        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          helpers Legion::Logging::Helper
          register Legion::LLM::API::Native::Helpers
          register Legion::LLM::API::OpenAI::Embeddings
        end
      end

      it 'uses the selected embedding model, one invocation and the requested width for the whole ordered batch' do
        result = submit(input: texts, dimensions: 3, encoding_format: 'float')
        expect(result.status).to eq(200), result.body
        expect(calls).to contain_exactly(['primary', :embed, include(text: texts, dimensions: 3)])
        expect(result['X-Legion-Model']).to eq('primary-embed')
        body = Legion::JSON.load(result.body)
        expect(body[:model]).to eq('primary-embed')
        expect(body[:data].map { |item| item[:index] }).to eq([0, 1, 2])
        expect(body[:data].map { |item| item[:embedding] }).to eq([[1.0, -2.5, 0.25], [2.0, -2.5, 0.25], [1.0, -2.5, 0.25]])
      end

      it 'honors the body model when only the attempt limit is present' do
        result = submit(input: 'first', model: 'secondary-embed', routing: { max_attempts: '1' })
        expect(result.status).to eq(200)
        expect(calls).to contain_exactly(['secondary', :embed, include(text: 'first')])
        expect(Legion::JSON.load(result.body).dig(:data, 0, :embedding)).to eq([1.0, -2.5])
      end

      it 'routes valid UTF-8 delivered in a binary-tagged header' do
        publish(id: 'unicode', provider: 'fake', tier: :local, weight: 50, model: 'modèle-雪')
        result = submit(input: 'first', routing: { model: 'modèle-雪'.b })
        expect(result.status).to eq(200), result.body
        expect(calls.map(&:first)).to eq(['unicode'])
        expect(Legion::JSON.load(result.body)[:model]).to eq('modèle-雪')
      end

      it 'honors trusted headers ahead of the body and uses standard float32 bytes for a single vector' do
        routing = { provider: 'other', instance: 'secondary', model: 'secondary-embed', tier: 'cloud', max_attempts: '1' }
        result = submit(input: 'first', model: 'primary-embed', dimensions: 3, routing: routing, encoding_format: 'base64')
        expect(result.status).to eq(200), result.body
        expect(calls).to contain_exactly(['secondary', :embed, include(text: 'first', dimensions: 3)])
        expect(result['X-Legion-Provider']).to eq('other')
        expect(result['X-Legion-Instance']).to eq('secondary')
        expect(result['X-Legion-Model']).to eq('secondary-embed')
        expect(Legion::JSON.load(result.body).dig(:data, 0, :embedding)).to eq('AACAPwAAIMAAAIA+')
      end

      it 'rejects malformed input, unsupported token IDs, invalid limits and disabled offerings before dispatch' do
        bad = [
          { input: [1, 2] }, { input: [[1, 2]] }, { input: ['text', 2] }, { input: ['text', ''] },
          { dimensions: 0 }, { dimensions: '3' }, { dimensions: 1.5 }, { dimensions: 4 },
          { encoding_format: 'binary' }, { routing: { max_attempts: '0' } }, { routing: { tier: 'invalid' } },
          { routing: { model: "\xFF".b } }
        ]
        bad.each do |options|
          response = submit(input: 'first', **options)
          expect(response.status).to eq(400), response.body
          expect(Legion::JSON.load(response.body)).to have_key(:error)
        end
        expect(submit(input: texts, routing: { instance: 'disabled' }).status).to eq(403)
        expect(calls).to be_empty
      end

      context 'with a malformed upstream result' do
        let(:fault) { :partial }

        it 'never renders partial batch data' do
          result = submit(input: texts, dimensions: 3)
          expect(result.status).to be >= 400
          expect(Legion::JSON.load(result.body)).not_to have_key(:data)
          expect(calls.map { |call| call.last.fetch(:text) }).to all(eq(texts))
        end
      end

      context 'with an overloaded first provider' do
        let(:fault) { :busy }

        it 'does not exceed the trusted attempt limit' do
          result = submit(input: texts, dimensions: 3, routing: { max_attempts: '1' })
          expect(result.status).to eq(503)
          expect(calls.map(&:first)).to eq(['primary'])
        end
      end
    end
  end
end
