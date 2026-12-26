# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/call/daemon_client'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'

RSpec.describe Legion::LLM::Call::DaemonClient, 'native inference controls' do
  let(:calls) { [] }
  let(:requests) { [] }
  let(:thought_controls) { [] }
  let(:posts) { [] }
  let(:messages) { [{ role: 'user', content: 'Choose one.' }] }
  let(:schema) { { type: 'object', properties: { ready: { type: 'boolean' } } } }
  let(:busy) { false }

  before do
    MatrixHelper.configure_for_fake!
    SsotV3SnapshotFactory.reset!
    publish(instance: 'strong', weight: 180)
    publish(instance: 'requested', weight: 80)
    allow(described_class).to receive(:daemon_url).and_return('http://daemon.example.test')
    allow(Legion::LLM::Inference::Executor).to receive(:new).and_wrap_original do |constructor, request|
      requests << request
      constructor.call(request)
    end
    http = instance_double(Net::HTTP)
    allow(Net::HTTP).to receive(:new).with('daemon.example.test', 80).and_return(http)
    allow(http).to receive(:use_ssl=)
    allow(http).to receive(:open_timeout=)
    allow(http).to receive(:read_timeout=)
    allow(http).to receive(:request) do |wire|
      posts << wire
      env = { input: wire.body, 'CONTENT_TYPE' => wire.content_type }
      env['HTTP_X_LEGION_MAX_ATTEMPTS'] = wire['X-Legion-Max-Attempts'] if wire['X-Legion-Max-Attempts']
      reply = Rack::MockRequest.new(app).post(wire.path, env)
      double('daemon response', code: reply.status.to_s, body: reply.body)
    end
  end

  after { MatrixHelper.restore_started_state! }

  def publish(instance:, weight:, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: MatrixHelper::FAKE_MODEL, tier: :direct, supported: [:chat],
      capabilities: { structured_output: :supported, thinking: :supported }, context: 200_000, max_output: 8192,
      weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }, base_weight: weight
    )
    callable = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |operation, args, options, emit|
      calls << [instance, options.fetch(:params)]
      thought_controls << options[:thinking]
      raise Legion::Extensions::Llm::OverloadedError.new(nil, 'fixture overloaded') if busy && instance == 'strong'

      FakeProvider.adapter.public_send(operation, *args, **options, &emit)
    end)
    SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: instance, drafts: [draft], callable: callable)
  end

  %i[current legacy].each do |tree|
    context "with #{tree} routes" do
      let(:app) do
        if tree == :current
          Class.new(MatrixHelper.app_class) do
            namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
          end
        else
          Class.new(Sinatra::Base) do
            set :host_authorization, permitted: :any
            helpers Legion::Logging::Helper
            register Legion::LLM::API::Native::Helpers
            register Legion::LLM::API::Native::Inference
          end
        end
      end

      %i[instance instance_id provider_instance].each do |field|
        it "routes #{field} to the exact instance with the requested schema and history mode" do
          options = { field => 'requested', schema: schema, history_mode: :delta, tier: :cloud, max_tokens: 137 }
          result = described_class.inference(messages: messages, model: 'auto', **options)
          expect(result[:status]).to eq(:ok)
          expect(requests.first.history_mode).to eq(:delta)
          expect(requests.first.extra[:tier]).to eq(:cloud)
          expect(requests.first.trusted_constraints.tier).to be_nil
          expect(calls.map(&:first)).to eq(['requested'])
          expect(calls.first.last.response_format).to eq(type: 'json_schema', json_schema: { schema: schema })
          expect(calls.first.last.max_tokens).to eq(137)
        end
      end

      it 'keeps thinking request-local across enabled, disabled and omitted calls' do
        options = [{}, { thinking: { enabled: true, budget: 1024 } }, { thinking: { enabled: false } }, {}, { thinking: nil }]
        options.each do |fields|
          result = described_class.inference(messages: messages, schema: schema, max_tokens: 4096, **fields)
          expect(result[:status]).to eq(:ok)
        end
        expect(posts.map { |wire| Legion::JSON.load(wire.body).slice(:thinking) }).to eq(options.map(&:compact))
        expect(thought_controls.map { |item| item&.to_h&.slice(:enabled, :budget) }).to eq(
          [nil, { enabled: true, budget: 1024 }, { enabled: false }, nil, nil]
        )
        expect(requests.map(&:thinking)).to eq(thought_controls)
        expect(calls.map { |_, params| params.max_tokens }.uniq).to eq([4096])
      end

      it 'serializes a canonical config without inventing a budget' do
        config = Legion::Extensions::Llm::Canonical::Thinking::Config.build(effort: :low)
        result = described_class.inference(messages: messages, thinking: config)
        expect(result[:status]).to eq(:ok)
        expect(Legion::JSON.load(posts.first.body)[:thinking]).to include(enabled: true, effort: 'low')
        expect(thought_controls).to eq([config])
        expect(requests.first.thinking.budget).to be_nil
      end

      it 'treats include_thinking as output-only' do
        input = Legion::JSON.dump({ messages: messages, include_thinking: true })
        reply = Rack::MockRequest.new(app).post('/api/llm/inference', input: input, 'CONTENT_TYPE' => 'application/json')
        expect(reply.status).to eq(200)
        expect(requests.first.thinking).to be_nil
        expect(thought_controls).to eq([nil])
      end

      it 'rejects empty or malformed thinking on both native paths before any provider runs' do
        [false, 'high', [], {}, { metadata: {} }, { enabled: 'false' }, { budget: 0 }, { budget: '1024' },
         { effort: 'invalid' }, { summary: 'invalid' }, { enabled: true, unsupported: 1 }].each do |value|
          result = described_class.inference(messages: messages, thinking: value)
          expect(result).to include(status: :error, code: 400)
          expect(result.dig(:body, :error, :code)).to eq('invalid_request')
        end
        expect(requests).to be_empty
        expect(calls).to be_empty
      end

      it 'rejects a missing instance before any fallback can run' do
        result = described_class.inference(messages: messages, instance: 'unavailable')
        expect(result[:status]).not_to eq(:ok)
        expect(posts.size).to eq(1)
        expect(calls).to be_empty
      end

      context 'with a saturated primary instance' do
        let(:busy) { true }

        it 'constrains the server attempt count with the standard header' do
          result = described_class.inference(messages: messages, maximum_attempts: 1)
          expect(result[:status]).not_to eq(:ok)
          expect(posts.first['X-Legion-Max-Attempts']).to eq('1')
          expect(Legion::JSON.load(posts.first.body)).not_to have_key(:maximum_attempts)
          expect(requests.first.trusted_constraints.maximum_attempts).to eq(1)
          expect(calls.map(&:first)).to eq(['strong'])
        end

        it 'allows the next eligible lane when the request permits two attempts' do
          result = described_class.inference(messages: messages, max_attempts: 2)
          expect(result[:status]).to eq(:ok)
          expect(calls.map(&:first)).to eq(%w[strong requested])
        end
      end
    end
  end

  it 'rejects unsupported and conflicting routing controls before transport' do
    [
      { instance: 'left', instance_id: 'right' }, { provider_instance: ' ' },
      { max_attempts: 0 }, { maximum_attempts: 2, max_attempts: 1 }, { history_mode: 'invalid' },
      { routing: { instance: 'left' } }, { headers: { 'X-Legion-Instance' => 'left' } },
      { tier_pin: :cloud }, { stream: true }, { stream_observer: Object.new }
    ].each do |controls|
      expect { described_class.inference(messages: messages, **controls) }.to raise_error(ArgumentError)
    end
    expect { described_class.inference(messages: messages) { |_chunk| nil } }.to raise_error(ArgumentError)
    expect(posts).to be_empty
    expect(calls).to be_empty
  end
end
