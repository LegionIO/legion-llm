# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/namespaces/native/inference'

RSpec.describe 'Canonical context and optional tools through the native endpoint' do
  let(:calls) { [] }
  let(:app) do
    Class.new(MatrixHelper.app_class) do
      namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
    end
  end

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    Legion::Settings[:llm][:system_baseline] = nil
    SsotV3SnapshotFactory.reset!
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def publish(id:, weight:, context:, tools:, provider: 'fake', overloaded: false, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: MatrixHelper::FAKE_MODEL, tier: :direct, supported: %i[chat stream_chat],
      capabilities: { streaming: :supported, tools: tools },
      context: context, max_output: 512,
      weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }, base_weight: weight
    )
    callable = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |operation, args, options, block|
      calls << { instance: id, messages: args.first, tools: options.fetch(:tools, {}).values, preferences: options[:tool_prefs] }
      raise Legion::Extensions::Llm::OverloadedError.new(nil, 'busy') if overloaded

      FakeProvider.adapter.public_send(operation, *args, **options, &block)
    end)
    SsotV3SnapshotFactory.activate(provider_family: provider, instance_id: id, drafts: [draft], callable: callable)
  end

  def send_native(stream:, **options)
    body = { model: 'auto', messages: [{ role: 'user', content: 'Review this.' }], stream: stream, max_tokens: 128, **options }
    response = Rack::MockRequest.new(app).post(
      '/api/llm/inference', input: Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json',
      'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
    )
    expect(response.status).to eq(200), response.body
  end

  [false, true].each do |stream|
    it "rebuilds the catalogue for the replacement provider's local tool limit, stream=#{stream}" do
      MatrixHelper.register_legion_failure_tool!
      Legion::Settings[:llm][:tools][:trigger][:local_tool_limit] = 1
      publish(id: 'primary', weight: 150, context: 100_000, tools: :supported, overloaded: true)
      publish(id: 'local', weight: 100, context: 100_000, tools: :supported, provider: 'vllm')
      send_native(stream: stream)
      expect(calls.map { |row| row[:instance] }).to eq(%w[primary local])
      registered = %w[fake_legion_echo fake_legion_failure]
      expect(calls.first[:tools].map(&:name)).to include(*registered)
      expect((calls.last[:tools].map(&:name) & registered).size).to be <= 1
    ensure
      MatrixHelper.unregister_legion_failure_tool!
    end

    it "reserves the unguided system before choosing a lane, stream=#{stream}" do
      Legion::Settings[:llm][:system_baseline] = 'x' * 12_000
      publish(id: 'short', weight: 150, context: 8_192, tools: :supported)
      publish(id: 'wide', weight: 100, context: 100_000, tools: :supported)
      send_native(stream: stream)
      expect(calls.map { |row| row[:instance] }).to eq(['wide'])
      expect(calls.first[:messages].first.text).to eq('x' * 12_000)
      expect(calls.first[:tools].map(&:name)).to include('fake_legion_echo')
    end

    %i[unsupported unknown].each do |evidence|
      it "omits optional definitions on a #{evidence} tools lane, stream=#{stream}" do
        publish(id: 'text', weight: 150, context: 100_000, tools: evidence)
        send_native(stream: stream)
        expect(calls).to contain_exactly(include(instance: 'text', tools: [], preferences: nil))
      end
    end

    it "honors an explicit no-tools choice even with registered tools, stream=#{stream}" do
      publish(id: 'ordinary', weight: 100, context: 100_000, tools: :supported)
      send_native(stream: stream, tool_choice: { mode: 'none' }, tools: [{ name: 'lookup', parameters: {} }])
      expect(calls).to contain_exactly(include(instance: 'ordinary', tools: [], preferences: nil))
    end
  end
end
