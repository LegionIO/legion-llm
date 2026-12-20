# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Canonical server tool progress across client streams', type: :request do
  let(:frames) { +'' }
  let(:during) { [] }
  let(:messages) { [{ role: 'user', content: 'list legionio tools' }] }
  let(:status_text) { "Checking sources\n" }

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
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

  def request(path, canonical: false, stream: true)
    payload = { model: MatrixHelper::FAKE_MODEL, stream: stream }
    payload.merge!(path == '/v1/responses' ? { input: 'list legionio tools' } : { messages: messages, max_tokens: 1024 })
    env = Rack::MockRequest.env_for(path, method: 'POST', input: Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json')
    env['HTTP_X_LEGION_FORMAT'] = 'canonical' if canonical
    FakeProvider.with_scenario(:server_tool_legion) do
      status, _, body = MatrixHelper.app_class.call(env)
      expect(status).to eq(200)
      body.each { |frame| frames << frame }
    ensure
      body.close if body.respond_to?(:close)
    end
    expect(FakeProvider.calls.length).to eq(2)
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
      events = request(path, canonical: true)
      expect(during.first).to include('Checking sources')
      progress = events.select { |event| event[:type] == 'tool_progress' }
      expect(progress).to contain_exactly(include(request_id: events.first[:request_id], item_id: 'call_fake_legion',
                                                  delta: status_text, metadata: { turn: 1 }, index: 0))
      expect(events.count { |event| event[:type] == 'server_tool_result' }).to eq(1)
      expect(events.count { |event| event[:type] == 'done' }).to eq(1)
    end
  end

  it 'shows a complete text block before the server result on Messages' do
    events = request('/v1/messages')
    expect(during.first).to include('Checking sources', 'content_block_stop')
    blocks = events.select { |event| event[:type] == 'content_block_start' }
    expect(blocks.map { |event| event.dig(:content_block, :type) }).to eq(%w[server_tool_use text server_tool_result text])
    expect(blocks.map { |event| event[:index] }).to eq([0, 1, 2, 3])
    expect(events.filter_map { |event| event.dig(:delta, :text) }).to eq([status_text, 'tool result observed: ping'])
    expect(events.last[:type]).to eq('message_stop')
  end

  it 'keeps interim commentary separate from the MCP result and final Responses message' do
    events = request('/v1/responses')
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
    events = request('/v1/chat/completions')
    expect(during.first).to include('Checking sources')
    expect(events.filter_map { |event| event.dig(:choices, 0, :delta, :tool_calls) }).to be_empty
    deltas = events.filter_map { |event| event.dig(:choices, 0, :delta, :content) }
    expect(deltas).to match([include('fake_legion_echo'), status_text, include('echo:ping'), 'tool result observed: ping'])
    expect(frames.scan('data: [DONE]').length).to eq(1)
  end

  it 'preserves non-streaming results and clears the reporter after a call' do
    request('/v1/messages', stream: false)
    expect(frames).not_to include('Checking sources')
    expect(Legion::LLM::Tools::Progress.report(message: 'late')).to be_nil
  end
end
