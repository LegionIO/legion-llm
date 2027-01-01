# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/namespaces/native/inference'

RSpec.describe 'Canonical server-tool continuation on provider retry', type: :request do
  include Rack::Test::Methods

  let(:app) { MatrixHelper.app_class }
  let(:rounds) { [] }
  let(:choices) { [] }
  let(:fail_before_tool) { false }
  let(:repeat_call) { false }
  let(:primary_context) { 200_000 }
  let(:saturate) { true }
  let(:second_provider) { 'alternate' }

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    Legion::Extensions::Llm::Inventory::Registry.reset!
    publish(provider: 'fake', instance: 'primary', weight: 200, ceiling: 64, fail_after_result: saturate, context: primary_context)
    publish(provider: 'other', instance: 'text-only', weight: 150, ceiling: 64, fail_after_result: false, tools: :unsupported)
    publish(provider: second_provider, instance: 'secondary', weight: 100, ceiling: 128, fail_after_result: false)
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_call_original
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
    Thread.current[:fake_server_tool_round] = 0
  end

  def publish(provider:, instance:, weight:, ceiling:, fail_after_result:, context: 200_000, tools: :supported, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: MatrixHelper::FAKE_MODEL, tier: :direct, supported: %i[chat stream_chat],
      capabilities: { streaming: :supported, tools: tools, thinking: :supported },
      context: context, max_output: ceiling,
      weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }, base_weight: weight
    )
    adapter = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |operation, args, options, emit|
      messages = args.fetch(0)
      rounds << [instance, options.fetch(:params).max_tokens, messages]
      choices << options.dig(:tool_prefs, :choice)
      raise Legion::Extensions::Llm::OverloadedError.new(nil, 'busy before tool execution') if fail_before_tool && rounds.one?

      completed = messages.any? { |message| message.role == :tool }
      raise Legion::Extensions::Llm::OverloadedError.new(nil, 'busy after tool execution') if completed && fail_after_result

      Thread.current[:fake_server_tool_round] = completed && !repeat_call ? 1 : 0
      response = FakeProvider.adapter.public_send(operation, *args, **options, &emit)
      next response if completed

      calls = response.tool_calls.map { |call| call.with(metadata: { signature: 'first-lane-only', label: 'echo' }) }
      response.with(text: '<think>first-lane-only</think>Visible', tool_calls: calls)
    end)
    SsotV3SnapshotFactory.activate(provider_family: provider, instance_id: instance, drafts: [draft], callable: adapter)
  end

  def request_rounds(stream:, headers: {}, choice: nil, **)
    payload = { model: MatrixHelper::FAKE_MODEL, max_tokens: 256, stream: stream,
                messages: [{ role: 'user', content: 'Echo the sample.' }] }
    payload[:tool_choice] = choice unless choice.nil?
    FakeProvider.with_scenario(:server_tool_legion) do
      post '/v1/chat/completions', Legion::JSON.dump(payload), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
    end
  end

  [false, true].each do |stream|
    it "releases a required choice on the receipt and retains it across later lane changes, stream=#{stream}" do
      request_rounds(stream: stream, choice: 'required')
      expect(last_response.status).to eq(200)
      expect(choices).to eq(%i[required auto auto])
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
    end

    context "when the first submission fails before a required tool, stream=#{stream}" do
      let(:fail_before_tool) { true }

      it 'keeps the constraint on the replacement until the first server receipt' do
        request_rounds(stream: stream, choice: 'required')
        expect(last_response.status).to eq(200)
        expect(choices).to eq(%i[required required auto])
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      end
    end

    it "compares prior assistant blocks with their own originating provider, stream=#{stream}" do
      history = [
        { role: 'user', content: 'Read this.' },
        { role: 'assistant', provider: 'alternate', metadata: { signature: 'alternate-only', label: 'keep' },
          content: [{ type: 'thinking', text: 'alternate-only' }, { type: 'text', text: 'Visible' }] },
        { role: 'user', content: 'Echo the sample.' }
      ]
      native = Class.new(MatrixHelper.app_class) do
        namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
      end
      body = { messages: history, max_tokens: 256, stream: stream, model: MatrixHelper::FAKE_MODEL }
      response = FakeProvider.with_scenario(:server_tool_legion) do
        Rack::MockRequest.new(native).post(
          '/api/llm/inference', input: Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json',
          'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
        )
      end
      expect(response.status).to eq(200)
      first, _, retry_round = rounds
      before = first.last.find { |message| message.role == :assistant }
      after = retry_round.last.find { |message| message.role == :assistant }
      expect(before.content.map(&:type)).to eq([:text])
      expect(before.metadata).to eq(label: 'keep')
      expect(after.content.map(&:type)).to eq(%i[thinking text])
      expect(after.metadata).to include(signature: 'alternate-only', label: 'keep')
    end

    context "when a completed tool fills the selected context, stream=#{stream}" do
      let(:primary_context) { 16_384 }
      let(:saturate) { false }

      before do
        Legion::Settings[:llm][:system_baseline] = nil
        # The configured preview itself must exceed both narrower lanes.
        Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 18_000
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return('x' * 18_000)
      end

      it 'continues on an eligible wider provider without submitting the oversized request or repeating the tool' do
        publish(provider: 'fake', instance: 'medium', weight: 175, ceiling: 128, fail_after_result: false, context: 18_000)
        request_rounds(stream: stream, headers: { 'HTTP_X_LEGION_MAX_ATTEMPTS' => '2' })
        expect(last_response.status).to eq(200)
        expect(rounds.map(&:first)).to eq(%w[primary secondary])
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
        expect(rounds.last.last.last.text).to eq('x' * 18_000)
      end

      it 'does not switch providers when the client pinned an instance' do
        request_rounds(stream: stream, headers: { 'HTTP_X_LEGION_INSTANCE' => 'primary' })
        expect(last_response.status).to eq(stream ? 200 : 400)
        expect(last_response.body).to include('error')
        expect(rounds.map(&:first)).to eq(['primary'])
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      end
    end

    context "when the completed JSON result fits only the replacement, stream=#{stream}" do
      let(:primary_context) { 40_000 }

      it 'checks each folded continuation and reuses the original receipt without another tool execution' do
        result = Legion::JSON.dump({ run_id: 'lookup-id', findings: 'z' * 80_000, completed: true })
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return(result)
        request_rounds(stream: stream)
        expect(last_response.status).to eq(200)
        expect(rounds.map(&:first)).to eq(%w[primary primary secondary])
        first = rounds[1].last.last
        second = rounds.last.last.last
        expect(first.text.length).to be <= 5_000
        expect(Legion::JSON.load(first.text)).to start_with('[TRUNCATED:')
        expect(second.text).to eq(result)
        expect(second.tool_call_id).to eq(first.tool_call_id)
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      end
    end

    context "with a second instance of the originating provider, stream=#{stream}" do
      let(:second_provider) { 'fake' }

      it 'retains the provider-specific signature and visible result' do
        request_rounds(stream: stream)
        expect(last_response.status).to eq(200)
        expect(rounds.map(&:first)).to eq(%w[primary primary secondary])
        expect(rounds.last.last[-2].tool_calls.first.metadata).to include(signature: 'first-lane-only')
        expect(rounds.last.last.last.text).to eq('echo:ping')
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      end
    end

    it "continues with one completed tool and the newly selected output cap, stream=#{stream}" do
      conversation_id = SecureRandom.uuid
      owner = { type: :human, identity: 'reader', principal_id: 'reader-id' }
      allow(Legion::LLM::PublisherIdentity).to receive(:requested_by).and_return(owner)
      request_rounds(stream: stream, headers: { 'HTTP_X_LEGION_CONVERSATION_ID' => conversation_id })
      expect(last_response.status).to eq(200)
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      expect(rounds.map { |row| row.first(2) }).to eq([['primary', 64], ['primary', 64], ['secondary', 128]])
      first = rounds.fetch(1).last
      replay = rounds.fetch(2).last
      expect(replay).to all(be_a(Legion::Extensions::Llm::Canonical::Message))
      expect(replay.map(&:role)).to eq(%i[system user assistant tool])
      expect(replay.first.text).to eq(first.first.text)
      expect(replay[1].text).to eq('Echo the sample.')
      expect(replay[2].text).to eq('Visible')
      expect(first[2].tool_calls.first.metadata).to include(signature: 'first-lane-only')
      expect(replay[2].tool_calls.first.metadata).to eq(label: 'echo')
      expect(replay.last.tool_call_id).to eq(replay[2].tool_calls.first.id)
      expect(replay.last.text).to eq('echo:ping')

      # The next user may send only the new question. Keep the exact pair
      # delivered to the replacement lane, without its predecessor's signature.
      follow_up = Legion::LLM::Inference::Request.build(
        messages: [{ role: :user, content: 'What result did the tool return?' }], history_mode: :delta,
        conversation_id: conversation_id, caller: { requested_by: owner }, client_model: MatrixHelper::FAKE_MODEL,
        tokens: { max: 64 }, tool_choice: { mode: :none }
      )
      key = Legion::LLM::Inference::Conversation.history_key(request: follow_up)
      stored = Legion::LLM::Inference::Conversation.messages(key)
      expect(stored.map { |row| row[:role] }).to eq(%i[user assistant tool assistant])
      expect(stored[1][:tool_calls].first.metadata).to eq(label: 'echo')
      expect(stored[2]).to include(tool_call_id: replay.last.tool_call_id, content: 'echo:ping')

      FakeProvider.with_scenario(:text) { Legion::LLM::Inference::Executor.new(follow_up).call }
      sent = rounds.last.last
      expect(sent.select { |row| row.role == :system }.map(&:text).join).not_to include('echo:ping')
      expect(sent.reject { |row| row.role == :system }.map(&:role)).to eq(%i[user assistant tool assistant user])
      expect(sent.select { |row| row.role == :tool }.map(&:text)).to eq(['echo:ping'])
      expect(sent.find { |row| row.role == :tool }.tool_call_id).to eq(replay.last.tool_call_id)
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
    end

    context "when another lane requests the same completed call, stream=#{stream}" do
      let(:repeat_call) { true }

      it 'recognizes an equivalent call with reordered nested arguments across providers' do
        primary = { value: 'ping', details: { start: 1, finish: 2 } }
        alternate = { 'details' => { 'finish' => 2, 'start' => 1 }, 'value' => 'ping' }
        allow(FakeProvider::Fixtures).to receive(:tool_call).and_wrap_original do |build, **options|
          build.call(**options, args: rounds.one? ? primary : alternate)
        end
        request_rounds(stream: stream)
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
        expect(rounds.map(&:first)).to eq(%w[primary primary secondary])
      end

      it 'keeps repeat detection local to the request across attempts' do
        request_rounds(stream: stream)
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
        expect(rounds.map(&:first)).to eq(%w[primary primary secondary])
      end
    end
  end
end
