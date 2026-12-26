# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'

RSpec.describe '[matrix] generation controls across client routes', type: :request do
  include Rack::Test::Methods

  let(:schema) { { type: 'object', properties: { color: { type: 'string' } }, required: ['color'], additionalProperties: false } }
  let(:definition) { { name: 'answer', strict: false, schema: schema } }
  let(:response_format) { { type: 'json_schema', json_schema: definition } }
  let(:routers) { [] }
  let(:messages) { [{ role: 'user', content: 'Pick a color.' }] }

  before do
    MatrixHelper.configure_for_fake!
    allow(Legion::LLM::Router).to receive(:new).and_wrap_original do |original, **arguments|
      original.call(**arguments).tap { |router| routers << router }
    end
  end

  after { MatrixHelper.restore_started_state! }

  def publish_lane(structured_output:)
    Legion::Extensions::Llm::Inventory::Registry.reset!
    draft = SsotV3SnapshotFactory.offering_draft(
      model: MatrixHelper::FAKE_MODEL, tier: :local, supported: %i[chat stream_chat],
      capabilities: { streaming: :supported, tools: :supported, structured_output: structured_output },
      context: 200_000, max_output: 128
    )
    SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: 'test', drafts: [draft], callable: FakeProvider.adapter)
  end

  def client_payload(path:)
    case path
    when '/v1/chat/completions'
      { messages: messages, max_completion_tokens: 137, temperature: 0, response_format: response_format, stop: 'END' }
    when '/v1/responses'
      { input: messages, max_output_tokens: 137, temperature: 0, text: { format: definition.merge(type: 'json_schema') } }
    when '/v1/messages'
      { messages: messages, max_tokens: 137, temperature: 0, output_config: { format: { type: 'json_schema', schema: schema } }, stop_sequences: ['END'] }
    when '/api/llm/inference'
      { messages: messages, tokens: { max: 137 }, generation: { temperature: 0 }, response_format: response_format, stop: { sequences: ['END'] } }
    end
  end

  def publish_candidate(provider:, id:, tier:, weight:, unavailable: false, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: "#{id}-model", tier: tier, supported: %i[chat stream_chat],
      capabilities: { streaming: :supported, tools: :supported, structured_output: :supported },
      context: 200_000, max_output: 8192,
      weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }, base_weight: weight
    )
    callable = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |op, args, options, block|
      raise Legion::Extensions::Llm::OverloadedError, 'busy' if unavailable

      FakeProvider.adapter.public_send(op, *args, **options, &block)
    end)
    SsotV3SnapshotFactory.activate(provider_family: provider, instance_id: id, drafts: [draft], callable: callable)
    callable
  end

  def submit(path:, stream:, routing: {}, **overrides)
    request = client_payload(path: path).merge(model: MatrixHelper::FAKE_MODEL, stream: stream, **overrides)
    headers = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json' }
    routing.each { |key, value| headers["HTTP_X_LEGION_#{key.to_s.upcase}"] = value }
    FakeProvider.with_scenario(stream ? :stream_text : :text) { post path, Legion::JSON.dump(request), headers }
  end

  %i[namespaces legacy].each do |tree|
    context "with #{tree} routes" do
      let(:app) do
        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          helpers Legion::Logging::Helper
          if tree == :namespaces
            register Sinatra::Namespace
            helpers Legion::LLM::API::Namespaces::Helpers
            namespace('/v1/messages') { register Legion::LLM::API::Namespaces::Anthropic::Messages }
            namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
            register Legion::LLM::API::Namespaces::OpenAI::Responses
            register Legion::LLM::API::Namespaces::OpenAI::Chat::Completions
          else
            register Legion::LLM::API::Native::Helpers
            register Legion::LLM::API::Native::Inference
            register Legion::LLM::API::Anthropic::Messages
            register Legion::LLM::API::OpenAI::Responses
            register Legion::LLM::API::OpenAI::ChatCompletions
          end
        end
      end

      %w[/v1/chat/completions /v1/responses /v1/messages /api/llm/inference].each do |path|
        [false, true].each do |stream|
          it "uses all five trusted headers to select the callable for #{path} stream=#{stream}" do
            SsotV3SnapshotFactory.reset!
            local = publish_candidate(provider: 'fake', id: 'local', tier: :direct, weight: 150)
            remote = publish_candidate(provider: 'other', id: 'remote', tier: :cloud, weight: 75)
            pins = { provider: 'other', instance: 'remote', model: 'remote-model', tier: 'cloud', max_attempts: '1' }
            submit(path: path, stream: stream, routing: pins, model: 'local-model')
            expect(last_response.status).to eq(200)
            expect([local.inference_calls, remote.inference_calls]).to eq([0, 1])
            expect(routers.size).to eq(1)
            expect(routers.first).to have_attributes(
              tier_pin: :cloud, maximum_attempts: 1, provider_pin: :other, instance_pin: 'remote', model_pin: 'remote-model'
            )
          end

          it "respects the attempt limit on provider failure for #{path} stream=#{stream}" do
            SsotV3SnapshotFactory.reset!
            busy = publish_candidate(provider: 'fake', id: 'primary', tier: :direct, weight: 150, unavailable: true)
            spare = publish_candidate(provider: 'fake', id: 'spare', tier: :direct, weight: 110)
            submit(path: path, stream: stream, routing: { max_attempts: '1' }, model: 'auto')
            expect([busy.inference_calls, spare.inference_calls]).to eq([1, 0])
            expect(routers.first.maximum_attempts).to eq(1)
            rejection_status = path == '/v1/messages' ? 529 : 503
            expect(last_response.status).to eq(stream ? 200 : rejection_status)
            expect(last_response.body).to include('error')
          end

          it "reserves the client budget and dispatches the selected ceiling for #{path} stream=#{stream}" do
            publish_lane(structured_output: :supported)
            dispatches = []
            operation = stream ? :stream_chat : :chat
            allow(FakeProvider.adapter).to receive(operation).and_wrap_original do |original, input, **options, &block|
              dispatches << options.fetch(:params)
              original.call(input, **options, &block)
            end

            submit(path: path, stream: stream)
            expect(last_response.status).to eq(200)
            expect(routers.map(&:required_output_tokens).uniq).to eq([137])
            expect(routers.map(&:required_capabilities)).to all(include(:structured_output))
            expect(dispatches.size).to eq(1)
            params = dispatches.first
            expect(params).to be_a(Legion::Extensions::Llm::Canonical::Params)
            expect(params.max_tokens).to eq(128)
            expect(params.temperature).to eq(0)
            expect(params.stop_sequences).to eq(['END']) unless path == '/v1/responses'
            expected = path == '/v1/messages' ? { type: 'json_schema', json_schema: { schema: schema } } : response_format
            expect(params.response_format).to eq(expected)
          end
        end

        it "rejects malformed headers before an event stream for #{path}" do
          [{ max_attempts: '0' }, { max_attempts: 'abc' }, { tier: 'invalid' }, { model: 'one,two' }].each do |routing|
            submit(path: path, stream: true, routing: routing)
            expect(last_response.status).to eq(400)
            expect(Legion::JSON.load(last_response.body).dig(:error, :type)).to eq('invalid_header')
          end
          expect(FakeProvider.calls).to be_empty
        end

        it "does not dispatch #{path} to a lane lacking structured output" do
          publish_lane(structured_output: :unsupported)
          submit(path: path, stream: false)
          expect(routers.last.required_capabilities).to include(:structured_output)
          expect(FakeProvider.calls).to be_empty
          expect(last_response.status).to eq(424)
        end

        it "returns 400 before streaming for invalid #{path} sampling controls" do
          submit(path: path, stream: true, temperature: 'warm')
          expect(last_response.status).to eq(400)
          expect(FakeProvider.calls).to be_empty
        end
      end
    end
  end
end
