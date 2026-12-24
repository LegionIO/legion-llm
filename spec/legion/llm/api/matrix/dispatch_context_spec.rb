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

  def publish(id:, weight:, context:, tools:, provider: 'fake', overloaded: false, max_output: 512, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: MatrixHelper::FAKE_MODEL, tier: :direct, supported: %i[chat stream_chat],
      capabilities: { streaming: :supported, tools: tools },
      context: context, max_output: max_output,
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

  context 'when preferred bands differ from physical capacity' do
    before do
      Legion::Settings[:llm][:rag][:enabled] = false
      Legion::Settings[:llm][:router].merge!(input_framing_overhead_tokens: 1024, context_headroom_ppm: 900_000)
      Legion::Settings[:extensions][:llm] ||= {}
      Legion::Settings[:extensions][:llm][:fake] = {
        instances: {
          'small' => { preferred_max_context_tokens: 4096 },
          'wide'  => { preferred_min_context_tokens: 4096, preferred_max_context_tokens: 220_000 }
        }
      }
      Legion::LLM::Routing::SettingsState.reset!
      publish(id: 'small', weight: 80, context: 8192, tools: :unsupported, max_output: 4096)
      publish(id: 'wide', weight: 180, context: 1_010_000, tools: :supported, max_output: 128_000)
    end

    after { Legion::LLM::Routing::SettingsState.reset! }

    def routed_reply(stream:, baseline_size:, prompt: 'What is 2+2?', output: 1024, instructions: nil, pin: nil, **)
      Legion::Settings[:llm][:system_baseline] = 'b' * baseline_size
      body = { input: [{ role: 'user', content: prompt }], stream: stream, max_output_tokens: output, instructions: instructions }.compact
      headers = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json',
                  'HTTP_X_LEGION_PROVIDER' => 'fake', 'HTTP_X_LEGION_MAX_ATTEMPTS' => '1' }
      headers['HTTP_X_LEGION_INSTANCE'] = pin if pin
      Rack::MockRequest.new(app).post('/v1/responses', headers.merge(input: Legion::JSON.dump(body)))
    end

    [false, true].each do |stream|
      it "keeps injected turn bytes out of the preference band and inside the actual dispatch limit, stream=#{stream}" do
        principal = { type: :human, principal_id: 'fixture-owner' }
        stub_const('Legion::Identity::Request', Class.new)
        allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: { requested_by: principal }))
        stub_const('Legion::Gaia', Module.new)
        allow(Legion::Gaia).to receive(:started?).and_return(true)
        allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
        allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: true, context_key: 'project')
        allow(Legion::Gaia).to receive(:advisory_current?).and_return(true)
        allow(Legion::Gaia).to receive(:observe_from_pipeline)
        Legion::Settings[:llm][:gaia][:advisory_enabled] = true
        note = '界' * 400
        adjustment = { adjustment_id: 'note', field: 'context', kind: 'fact', lifetime: :turn, scope: 'project' }
        allow(Legion::Gaia).to receive(:advise).and_return(
          advisory_id: 'review', selected: { context_key: 'project', adjustment_ids: ['note'], adjustments: [adjustment] },
          partner_context_items: [{ id: 'note', kind: 'fact', text: note }]
        )

        [1982, 1983].each do |size|
          response = routed_reply(stream: stream, baseline_size: 1024, instructions: 'c' * size)
          expect(response.status).to eq(200), response.body
          expect(calls.last[:messages].last.text).to include('What is 2+2?', note)
        end
        expect(calls.map { |row| row[:instance] }).to eq(%w[small wide])
        expect(routed_reply(stream: stream, baseline_size: 5259).status).to eq(200)
        expect(calls.last[:instance]).to eq('wide')
        expect(routed_reply(stream: stream, baseline_size: 5259, pin: 'small').status).to eq(400)
        expect(calls.size).to eq(3)
      end

      it "ranks by caller size while retaining server instructions, stream=#{stream}" do
        expect(routed_reply(stream: stream, baseline_size: 4465).status).to eq(200)
        expect(calls.map { |call| call[:instance] }).to eq(['small'])
        expect(calls.first[:messages].first.text).to eq('b' * 4465)
        expect(calls.first[:tools]).to be_empty
        large = routed_reply(stream: stream, baseline_size: 4465, prompt: 'm' * 13_507, output: 128_000)
        expect(large.status).to eq(200)
        expect(calls.last[:instance]).to eq('wide')
      end

      it "counts caller instructions on either side of the exclusive preference boundary, stream=#{stream}" do
        # The typed request reserves 2,113 bytes and output tokens before instructions.
        [1982, 1983].each do |size|
          response = routed_reply(stream: stream, baseline_size: 1024, instructions: 'c' * size)
          expect(response.status).to eq(200)
          expect(calls.last[:messages].first.text).to eq("#{'b' * 1024}\n\n#{'c' * size}")
        end
        expect(calls.map { |call| call[:instance] }).to eq(%w[small wide])
      end

      it "respects 7,372 units of usable context before spending the only attempt, stream=#{stream}" do
        expect(routed_reply(stream: stream, baseline_size: 5259).status).to eq(200)
        expect(routed_reply(stream: stream, baseline_size: 5260).status).to eq(200)
        expect(calls.map { |call| call[:instance] }).to eq(%w[small wide])
        expect(routed_reply(stream: stream, baseline_size: 5260, pin: 'small').status).to eq(400)
        expect(calls.size).to eq(2)
      end
    end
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
