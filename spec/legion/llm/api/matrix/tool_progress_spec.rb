# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Canonical server tool progress across client streams', type: :request do
  let(:meters) { [] }
  let(:audits) { [] }
  let(:receipts) { Queue.new }
  let(:receipt) { receipts.pop(timeout: 5) }
  let(:frames) { +'' }
  let(:during) { [] }
  let(:messages) { [{ role: 'user', content: 'list legionio tools' }] }
  let(:status_text) { "Checking sources\n" }

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    allow(Legion::LLM::Audit).to receive(:emit_prompt) { |event| audits << event }
    allow(Legion::LLM::Audit).to receive(:emit_tools) { |event| receipts << event }
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_wrap_original do |original, **args|
      Legion::LLM::Tools::Progress.report(message: status_text, metadata: { turn: 1 })
      during << frames.dup
      original.call(**args)
    end
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def request(path:, canonical: false, stream: true, client_id: nil, **)
    payload = { model: MatrixHelper::FAKE_MODEL, stream: stream }
    payload.merge!(path == '/v1/responses' ? { input: 'list legionio tools' } : { messages: messages, max_tokens: 1024 })
    payload[path == '/v1/responses' ? :conversation : :conversation_id] = client_id if client_id
    env = Rack::MockRequest.env_for(path, method: 'POST', input: Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json')
    env['HTTP_X_CLIENT_REQUEST_ID'] = client_id if client_id
    env['HTTP_X_LEGION_FORMAT'] = 'canonical' if canonical
    body = nil
    FakeProvider.with_scenario(:server_tool_legion) do
      status, _, body = MatrixHelper.app_class.call(env)
      expect(status).to eq(200)
      body.each { |frame| frames << frame }
    ensure
      body.close if body.respond_to?(:close)
    end
    expect(FakeProvider.calls.length).to eq(2)
    expect(FakeProvider.calls.first.fetch(:tools)).to have_key(:legion_list_llm_offerings)
    expect(audits.size).to eq(1)
    expect(meters.size).to eq(1)
    execution = audits.first.fetch(:request_id)
    expect(meters.first).to include(request_id: execution, input_tokens: 13, output_tokens: 8, total_tokens: 21)
    usage = meters.first.fetch(:context_accounting).fetch(:usage_by_submission)
    expect(usage.map { |row| row[:tokens].values_at(:input_tokens, :output_tokens) }).to eq([[5, 3], [8, 5]])
    expect(receipt).to include(request_id: execution, exchange_id: match(/\Aexch_[0-9a-f]{24}\z/),
                               tool_call: include(id: 'call_fake_legion', name: 'fake_legion_echo', status: :success))
    expect(receipts).to be_empty
    tools = FakeProvider.calls.last[:messages].select { |message| message.role == :tool }
    expect(tools).to contain_exactly(have_attributes(tool_call_id: 'call_fake_legion', content: 'echo:ping'))
    expect(FakeProvider.calls.last[:messages].map(&:content).join).not_to include('Checking sources')
    expect(during.length).to eq(1)
    expect(during.first).not_to include('echo:ping', 'tool result observed')
    expect(frames).to include('tool result observed: ping')
    MatrixHelper.parse_sse(frames).filter_map(&:last) if stream
  end

  %w[/v1/messages /v1/responses /v1/chat/completions].each do |path|
    it "carries one intermediate canonical chunk and one result through #{path}" do
      events = request(path: path, canonical: true)
      expect(during.first).to include('Checking sources')
      progress = events.select { |event| event[:type] == 'tool_progress' }
      expect(progress).to contain_exactly(include(request_id: events.first[:request_id], exchange_id: receipt[:exchange_id], item_id: 'call_fake_legion',
                                                  delta: status_text, metadata: { turn: 1 }, index: 0))
      expect(events.count { |event| event[:type] == 'server_tool_result' }).to eq(1)
      expect(events.count { |event| event[:type] == 'done' }).to eq(1)
    end
  end

  %w[/v1/responses /v1/chat/completions].each do |path|
    it "keeps the public reply and execution IDs separate for progress on #{path}" do
      stub_const('Legion::Identity::Request', Class.new)
      person = { type: :human, identity: 'reader', principal_id: 'reader-id' }
      allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: { requested_by: person }))
      stub_const('Legion::Gaia', Module.new)
      allow(Legion::Gaia).to receive(:started?).and_return(true)
      allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
      allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: true, context_key: 'global')
      allow(Legion::Gaia).to receive(:advise).and_return({})
      client = SecureRandom.uuid
      events = request(path: path, client_id: client)
      ids = events.filter_map { |item| path == '/v1/responses' ? item.dig(:response, :id) : item[:id] }
      expect(ids.uniq.size).to eq(1)
      expect(ids.first).not_to eq(client)
      expect(during.first).to include('Checking sources')
      expect(events.filter_map { |item| item[:error] }).to be_empty
    end
  end

  it 'shows a complete text block before the server result on Messages' do
    events = request(path: '/v1/messages')
    expect(during.first).to include('Checking sources', 'content_block_stop')
    blocks = events.select { |event| event[:type] == 'content_block_start' }
    expect(blocks.map { |event| event.dig(:content_block, :type) }).to eq(%w[server_tool_use text server_tool_result text])
    expect(blocks.map { |event| event[:index] }).to eq([0, 1, 2, 3])
    expect(events.filter_map { |event| event.dig(:delta, :text) }).to eq([status_text, 'tool result observed: ping'])
    expect(events.last[:type]).to eq('message_stop')
  end

  it 'keeps interim commentary separate from the MCP result and final Responses message' do
    events = request(path: '/v1/responses')
    expect(during.first).to include('Checking sources', 'response.mcp_call.in_progress')
    expect(during.first).not_to include('response.mcp_call.completed')
    expect(events.count { |event| event[:type] == 'response.mcp_call.completed' }).to eq(1)
    expect(events.map { |event| event[:sequence_number] }).to eq((1..events.length).to_a)
    output = events.last.dig(:response, :output)
    expect(output.map { |item| item[:type] }).to eq(%w[mcp_call message message])
    expect(output[0]).to include(id: 'call_fake_legion', output: 'echo:ping', status: 'completed')
    expect(output[1][:phase]).to eq('commentary')
    expect(output[1].dig(:content, 0, :text)).to eq(status_text)
    expect(output[2].dig(:content, 0, :text)).to eq('tool result observed: ping')
    expect(output[2][:id]).not_to eq(output[1][:id])
  end

  it 'sends visible Chat Completions progress without requesting client execution' do
    events = request(path: '/v1/chat/completions')
    expect(during.first).to include('Checking sources')
    expect(events.filter_map { |event| event.dig(:choices, 0, :delta, :tool_calls) }).to be_empty
    deltas = events.filter_map { |event| event.dig(:choices, 0, :delta, :content) }
    expect(deltas).to match([include('fake_legion_echo'), status_text, include('echo:ping'), 'tool result observed: ping'])
    expect(frames.scan('data: [DONE]').length).to eq(1)
  end

  it 'shares a batch only inside one provider reply and scopes history to its caller and conversation' do
    batches = []
    scopes = []
    allow(FakeProvider::Fixtures).to receive(:server_tool_legion_response).and_wrap_original do |original, model|
      result = original.call(model)
      next result if result.tool_calls.empty?

      second = result.tool_calls.first.with(id: 'another_call', arguments: { value: 'other' })
      result.with(tool_calls: [result.tool_calls.first, second])
    end
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_wrap_original do |original, **args|
      batches << Thread.current[:legion_current_tool_batch]
      scopes << Thread.current[:legion_current_tool_scope]
      original.call(**args)
    end

    outer_batch = Thread.current[:legion_current_tool_batch]
    outer_scope = Thread.current[:legion_current_tool_scope]
    [%w[speaker first], %w[speaker first], %w[reviewer first], %w[speaker second]].each do |who, chat|
      input = Legion::LLM::Inference::Request.build(
        messages: messages, conversation_id: chat, caller: { requested_by: { type: :worker, identity: who } }
      )
      result = FakeProvider.with_scenario(:server_tool_legion) { Legion::LLM::Inference::Executor.new(input).call }
      expect(result.tools.map(&:id)).to eq(%w[call_fake_legion another_call])
      expect(Thread.current[:legion_current_tool_batch]).to equal(outer_batch)
      expect(Thread.current[:legion_current_tool_scope]).to equal(outer_scope)
    end
    expect(batches.size).to eq(8)
    batches.each_slice(2) { |left, right| expect(left).to equal(right) }
    expect(batches.map(&:object_id).uniq.size).to eq(4)
    expect(scopes).to all(match(/\A[a-f0-9]{64}\z/))
    expect(scopes.take(4).uniq.size).to eq(1)
    expect(scopes.uniq.size).to eq(3)
  end

  it 'does not dispatch a tool again after a progress write fails' do
    request = Legion::LLM::Inference::Request.from_chat_args(message: 'list legionio tools', stream: true, maximum_attempts: 2)
    executor = Legion::LLM::Inference::Executor.new(request)
    executor.stream_preflight!
    failure = IOError.new('disconnected')
    expect do
      FakeProvider.with_scenario(:server_tool_legion) do
        executor.call_stream { |chunk| raise failure if chunk.tool_progress? }
      end
    end.to raise_error(IOError) { |error| expect(error).to equal(failure) }
    expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
    expect(FakeProvider.calls.size).to eq(1)
    expect(meters.size).to eq(1)
    expect(audits.size).to eq(1)
    expect(meters.first).to include(request_id: audits.first.fetch(:request_id), input_tokens: 5, output_tokens: 3)
    expect(Legion::LLM::Tools::Progress.report(message: 'late')).to be_nil
  end

  it 'rejects progress generated by a provider before reaching any client' do
    request = Legion::LLM::Inference::Request.from_chat_args(message: 'Read the sample.', stream: true)
    executor = Legion::LLM::Inference::Executor.new(request)
    executor.stream_preflight!
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, **, &emit|
      emit.call(Legion::Extensions::Llm::Canonical::Chunk.tool_progress(request_id: request.id, tool_call_id: 'fake', delta: 'unowned'))
    end
    received = []
    expect { executor.call_stream { |chunk| received << chunk } }.to raise_error(Legion::LLM::PipelineError, /Only server tool execution/) do |error|
      expect(error.step).to eq(:tool_calls)
    end
    expect(received).to be_empty
    expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
  end

  it 'preserves non-streaming results and clears the reporter after a call' do
    request(path: '/v1/messages', stream: false)
    expect(frames).not_to include('Checking sources')
    expect(Legion::LLM::Tools::Progress.report(message: 'late')).to be_nil
  end
end
