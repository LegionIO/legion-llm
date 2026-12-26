# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/helper'
require 'legion/llm/api/stream_assembler'

RSpec.describe 'Stream consumer failures through the LLM helper' do
  let(:helper) { Object.new.extend(Legion::LLM::Helper) }

  before do
    MatrixHelper.configure_for_fake!
    draft = SsotV3SnapshotFactory.offering_draft(
      model: MatrixHelper::FAKE_MODEL, tier: :local, supported: %i[chat stream_chat],
      capabilities: { streaming: :supported, tools: :supported }, context: 200_000, max_output: 16_384
    )
    SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: 'alternate', drafts: [draft], callable: FakeProvider.adapter)
  end

  after { MatrixHelper.restore_started_state! }

  context 'when delivering server tool activity' do
    before do
      MatrixHelper.register_legion_tool!
      allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_call_original
    end

    after { MatrixHelper.unregister_legion_tool! }

    %i[provider_round_started server_tool_started server_tool_completed tool_call tool_result].product([IOError, RuntimeError]).each do |stage, kind|
      it "propagates #{stage} #{kind} once without resubmitting an action" do
        failure = kind.new('delivery stopped')
        request = Legion::LLM::Inference::Request.from_chat_args(message: 'list legionio tools', stream: true, maximum_attempts: 2)
        executor = Legion::LLM::Inference::Executor.new(request)
        lane = executor.stream_preflight!
        observer = Legion::LLM::API::StreamAssembler.new(
          emitter: double('events').as_null_object, request_id: request.id, model: MatrixHelper::FAKE_MODEL, initial_lane: lane
        )
        tools = Queue.new
        allow(Legion::LLM::Audit).to receive(:emit_tools) { |event| tools << event }
        if %i[tool_call tool_result].include?(stage)
          executor.tool_event_handler = ->(event) { raise failure if event[:type] == stage }
        else
          expect(observer).to receive(stage).once.and_raise(failure)
        end

        lease = executor.instance_variable_get(:@preflight_lease)
        expect do
          FakeProvider.with_scenario(:server_tool_legion) { executor.call_stream(stream_observer: observer) { |_chunk| nil } }
        end.to raise_error(kind) { |error| expect(error).to equal(failure) }
        expect(lease).to be_released
        expect(FakeProvider.calls.size).to eq(stage == :provider_round_started ? 0 : 1)
        if %i[server_tool_completed tool_result].include?(stage)
          expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
          expect(tools.pop(timeout: 5).dig(:tool_call, :status)).to eq(:success)
        else
          expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
        end
      end
    end
  end

  it 'releases the real preflight lease once when the first chunk is refused' do
    leases = []
    allow(Legion::Extensions::Llm::Inventory::Registry).to receive(:acquire).and_wrap_original do |acquire, **options|
      acquire.call(**options).tap do |lease|
        leases << lease
        allow(lease).to receive(:release).and_call_original
      end
    end
    request = Legion::LLM::Inference::Request.from_chat_args(message: 'Echo the sample.', stream: true, maximum_attempts: 2)
    executor = Legion::LLM::Inference::Executor.new(request)
    executor.stream_preflight!
    expect(leases.size).to eq(1)
    expect(leases.first).not_to be_released
    failure = IOError.new('consumer has stopped')
    chunks = []
    expect do
      executor.call_stream do |chunk|
        chunks << chunk
        raise failure
      end
    end.to raise_error(IOError) { |error| expect(error).to equal(failure) }

    expect(chunks.size).to eq(1)
    expect(FakeProvider.calls.size).to eq(1)
    expect(leases.size).to eq(1)
    expect(leases.first).to be_released
    expect(leases.first).to have_received(:release).once
  end

  [IOError, RuntimeError].each do |kind|
    it "keeps a completed fleet submission when the consumer raises #{kind}" do
      Legion::Settings[:llm][:fleet][:dispatch][:enabled] = true
      SsotV3SnapshotFactory.reset!
      draft = SsotV3SnapshotFactory.offering_draft(
        model: MatrixHelper::FAKE_MODEL, tier: :fleet, supported: %i[chat stream_chat],
        capabilities: { streaming: :supported, tools: :supported }, context: 200_000, max_output: 16_384,
        metadata: { fleet_execution_contract: 'exact_offering_v1' }
      )
      %w[primary alternate].each do |name|
        SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: name, callable: FakeProvider.adapter, drafts: [draft])
      end
      meters = []
      allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
      reply = FakeProvider::Fixtures.text_response(MatrixHelper::FAKE_MODEL)
      expect(Legion::LLM::Fleet::Dispatcher).to receive(:dispatch).once.and_return(success: true, response: reply.to_h)
      failure = kind.new('consumer stopped')
      chunks = []
      expect do
        helper.llm_chat('Choose.', stream: true, maximum_attempts: 2) do |chunk|
          chunks << chunk
          raise failure
        end
      end.to raise_error(kind) { |error| expect(error).to equal(failure) }
      expect(chunks.size).to eq(1)
      expect(meters).to contain_exactly(include(status: 'failed', route_attempts: 1, dispatch_path: :fleet, total_tokens: 7))
      expect(meters.first[:route_attempt_details]).to contain_exactly(include(status: :success))
    end

    it "propagates the original #{kind} from a consumer without a second call" do
      failure = kind.new('stopped receiving chunks')
      chunks = []
      expect do
        helper.llm_chat(message: 'Echo the sample.', stream: true, maximum_attempts: 2) do |chunk|
          chunks << chunk
          raise failure
        end
      end.to raise_error(kind) { |error| expect(error).to equal(failure) }
      expect(chunks.size).to eq(1)
      expect(FakeProvider.calls.size).to eq(1)
    end

    it "retains normal failover for a provider #{kind}" do
      calls = 0
      allow(FakeProvider.adapter).to receive(:stream_chat).and_wrap_original do |invoke, messages, **options, &emit|
        calls += 1
        raise kind, 'provider unavailable' if calls == 1

        invoke.call(messages, **options, &emit)
      end
      chunks = []
      result = helper.llm_chat(message: 'Echo the sample.', stream: true, maximum_attempts: 2) { |chunk| chunks << chunk }
      expect(calls).to eq(2)
      expect(chunks).not_to be_empty
      expect(result).to be_a(Legion::LLM::Inference::Response)
    end
  end
end
