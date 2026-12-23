# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe Legion::LLM::Inference::Executor, 'nested inference context' do
  let(:keys) { %i[legion_llm_in_pipeline legion_log_request_id legion_log_conv_id legion_log_exchange_id legion_log_chain_id] }

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def execution_context
    keys.to_h { |key| [key, Thread.current[key]] }
  end

  def tool_request(model: MatrixHelper::FAKE_MODEL, stream: false, **)
    Legion::LLM::Inference::Request.build(
      id: 'nested-request', conversation_id: 'nested-conversation', stream: stream,
      messages: [{ role: :user, content: 'Summarize the document.' }],
      routing: { provider: :fake, model: model }, tokens: { max: 256 }, tool_choice: { mode: :none }
    )
  end

  # The server tool runs inference before the outer provider receives its result.
  # A second provider round must still be part of the outer request.
  it 'restores the original pipeline and identifiers on a real tool continuation' do
    before_call = execution_context
    samples = []
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_wrap_original do |original, **args|
      samples << execution_context
      FakeProvider.with_scenario(:text) { described_class.new(tool_request).call }
      samples << execution_context
      original.call(**args)
    end
    request = Legion::LLM::Inference::Request.build(
      id: 'outer-request', conversation_id: 'outer-conversation',
      messages: [{ role: :user, content: 'list legionio tools' }],
      routing: { provider: :fake, model: MatrixHelper::FAKE_MODEL }, tokens: { max: 256 }
    )
    reply = FakeProvider.with_scenario(:server_tool_legion) { described_class.new(request).call }

    expect(reply.message.fetch(:content)).to include('tool result observed: ping')
    expect(FakeProvider.calls.length).to eq(3)
    expect(samples.size).to eq(2)
    expect(samples.first).to include(legion_llm_in_pipeline: true, legion_log_request_id: request.id,
                                     legion_log_conv_id: request.conversation_id, legion_log_exchange_id: be_a(String))
    expect(samples.last).to eq(samples.first)
    expect(execution_context).to eq(before_call)
  end

  it 'keeps the enclosing scope across preflight, both streaming entry points and a non-streaming fallback' do
    original = execution_context
    Thread.current[:legion_llm_in_pipeline] = true
    Thread.current[:legion_log_request_id] = 'outer'
    Thread.current[:legion_log_chain_id] = 'workflow'
    outer = execution_context

    FakeProvider.with_scenario(:text) do
      child = described_class.new(tool_request(stream: true))
      child.stream_preflight!
      expect(execution_context).to eq(outer)
      frames = []
      child.call_stream { |part| frames << part }
      expect(frames).not_to be_empty
      expect(execution_context).to eq(outer)
      frames.clear
      described_class.new(tool_request(stream: true)).call_responses(stream: true) { |part| frames << part }
      expect(frames).not_to be_empty
      expect(execution_context).to eq(outer)
      described_class.new(tool_request).call_stream
      expect(execution_context).to eq(outer)
    end
  ensure
    original.each { |key, value| Thread.current[key] = value }
  end

  %i[call call_stream call_responses stream_preflight!].each do |method|
    it "restores the caller after a rejected #{method}" do
      original = execution_context
      keys.each { |key| Thread.current[key] = key == :legion_llm_in_pipeline ? true : "outer-#{key}" }
      outer = execution_context
      child = described_class.new(tool_request(model: 'missing-fixture', stream: %i[call_stream stream_preflight!].include?(method)))

      frames = []
      expect { child.public_send(method) { |part| frames << part } }.to raise_error(Legion::LLM::Errors::RoutingRejected)
      expect(frames).to be_empty
      expect(execution_context).to eq(outer)
    ensure
      original.each { |key, value| Thread.current[key] = value }
    end
  end
end
