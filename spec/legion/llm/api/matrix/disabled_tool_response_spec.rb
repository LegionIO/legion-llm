# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Tool-free replies and incomplete stream trailers' do
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:usage) { FakeProvider::Fixtures.usage(input: 10, output: 5) }
  let(:events) { [] }
  let(:chunks) { [] }
  let(:call) { FakeProvider::Fixtures.tool_call(name: 'inert_fixture', args: {}, id: 'sample') }

  before do
    MatrixHelper.configure_for_fake!
    draft = SsotV3SnapshotFactory.offering_draft(
      model: MatrixHelper::FAKE_MODEL, tier: :local, supported: %i[chat stream_chat],
      capabilities: { streaming: :supported, tools: :supported }, context: 200_000, max_output: 16_384
    )
    SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: 'secondary', drafts: [draft], callable: FakeProvider.adapter)
  end

  after { MatrixHelper.restore_started_state! }

  def execute(stream:, mode: :none, **)
    request = Legion::LLM::Inference::Request.from_chat_args(
      message: 'Read this sample.', tools: [], tool_choice: { mode: mode }, stream: stream, maximum_attempts: 2
    )
    executor = Legion::LLM::Inference::Executor.new(request)
    executor.tool_event_handler = ->(event) { events << event }
    return executor.call unless stream

    executor.stream_preflight!
    executor.call_stream { |chunk| chunks << chunk }
  end

  def reply(calls:, stop:, text: '', **)
    canonical::Response.build(model: MatrixHelper::FAKE_MODEL, text: text, tool_calls: calls, stop_reason: stop, usage: usage)
  end

  [nil, :client, :registry].product(%i[tool_use end_turn], [true, false]).each do |source, reason, stream|
    it "rejects unsolicited #{source || 'unattributed'} calls before any effect, stop=#{reason}, stream=#{stream}" do
      response = reply(calls: [call.with(source: source)], stop: reason)
      allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(response)
      allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, **, &emit|
        emit.call(canonical::Chunk.tool_call_delta(request_id: 'sample', tool_call: response.tool_calls.first))
        emit.call(canonical::Chunk.done(request_id: 'sample', stop_reason: reason, usage: usage))
        response
      end

      expect { execute(stream: stream) }.to raise_error(Legion::LLM::PipelineError) { |error| expect(error.step).to eq(:tool_calls) }
      expect(FakeProvider.calls.size).to eq(1)
      expect(events).to be_empty
      expect(chunks).to be_empty
    end
  end

  it 'never retries after a disabled tool fragment even if the provider fails' do
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, **, &emit|
      emit.call(canonical::Chunk.tool_call_delta(request_id: 'sample', tool_call: call))
      raise Legion::Extensions::Llm::OverloadedError.new(nil, 'fixture overload')
    end

    expect { execute(stream: true) }.to raise_error(Legion::LLM::ProviderError) { |error| expect(error.outcome.kind).to eq(:overloaded) }
    expect(FakeProvider.calls.size).to eq(1)
    expect(events).to be_empty
    expect(chunks).to be_empty
  end

  it 'preserves literal examples as text' do
    text = '<tool_use_name>inert_fixture</tool_use_name>'
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(reply(calls: [], stop: :end_turn, text: text))
    expect(execute(stream: false).message.fetch(:content)).to eq(text)
    expect(FakeProvider.calls.size).to eq(1)
    expect(events).to be_empty
  end

  %i[auto none].product(%i[max_tokens content_filter], %i[thinking_delta tool_call_delta]).each do |mode, reason, type|
    it "keeps usage and a single #{reason} trailer after #{type} with mode=#{mode}" do
      allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, **, &emit|
        contents = type == :tool_call_delta ? { tool_call: call } : { delta: 'partial' }
        emit.call(canonical::Chunk.build(type: type, request_id: 'sample', stop_reason: reason, **contents))
        emit.call(canonical::Chunk.usage_chunk(request_id: 'sample', usage: usage))
        emit.call(canonical::Chunk.done(request_id: 'sample', stop_reason: reason, usage: usage))
        emit.call(canonical::Chunk.done(request_id: 'sample', stop_reason: :end_turn))
        reply(calls: [call], stop: :end_turn)
      end

      answer = execute(stream: true, mode: mode)
      expect(answer.stop.fetch(:reason)).to eq(reason)
      expect(chunks.map(&:type)).to eq(type == :tool_call_delta ? %i[usage done] : %i[thinking_delta usage done])
      expect(chunks.last).to have_attributes(stop_reason: reason, usage: usage)
      expect(events).to be_empty
      expect(FakeProvider.calls.size).to eq(1)
    end
  end

  it 'honors a truncation reported after a tool fragment' do
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, **, &emit|
      emit.call(canonical::Chunk.tool_call_delta(request_id: 'sample', tool_call: call))
      emit.call(canonical::Chunk.done(request_id: 'sample', stop_reason: :max_tokens, usage: usage))
      reply(calls: [call], stop: :max_tokens)
    end
    expect(execute(stream: true).stop[:reason]).to eq(:max_tokens)
    expect(chunks).to contain_exactly(have_attributes(type: :done, stop_reason: :max_tokens, usage: usage))
    expect(events).to be_empty
    expect(FakeProvider.calls.size).to eq(1)
  end
end
