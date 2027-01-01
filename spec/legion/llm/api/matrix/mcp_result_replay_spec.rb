# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Bounded replay of a complete MCP result', type: :request do
  let(:question) { { role: 'user', content: 'Inspect this report.' } }
  let(:follow_up) { { role: 'user', content: 'Now check the other report.' } }
  let(:thread) { SecureRandom.uuid }
  let(:events) { [] }
  let(:meters) { [] }

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 600
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
    allow(Legion::LLM::Audit).to receive(:emit_prompt) do |event|
      events << event
      :published
    end
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def submit(path:, messages:, scenario:, **)
    body = path == '/v1/messages' ? { messages: messages, max_tokens: 512 } : { input: messages, max_output_tokens: 512 }
    body[:model] = MatrixHelper::FAKE_MODEL
    headers = { 'CONTENT_TYPE' => 'application/json', 'HTTP_THREAD_ID' => thread, 'HTTP_X_LEGION_CONVERSATION_ID' => thread }
    reply = FakeProvider.with_scenario(scenario) do
      Rack::MockRequest.new(MatrixHelper.app_class).post(path, headers.merge(input: Legion::JSON.dump(body)))
    end
    expect(reply.status).to eq(200)
    Legion::JSON.load(reply.body)
  end

  %w[/v1/responses /v1/messages].product([false, true], [12, 80_000]).each do |path, failure, size|
    it "counts the tool result only once on the next #{path} turn, failure=#{failure}, size=#{size}" do
      result = { report: '界' * size, ending: 'End of report.' }
      result[:error] = 'Incomplete report.' if failure
      payload = Legion::JSON.dump(result)
      allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return(result)
      response = submit(path: path, messages: [question], scenario: :server_tool_legion)
      expect(events.first.fetch(:tools_used)).to contain_exactly(include(result: payload, status: failure ? :error : :success))

      if path == '/v1/responses'
        items = response.fetch(:output)
        action = items.find { |item| item[:type] == 'mcp_call' }
        expect(action).to include(output: payload, status: failure ? 'failed' : 'completed')
        expect(action.dig(:error, :content)).to eq(payload) if failure
      else
        blocks = response.fetch(:content)
        result_block = blocks.find { |block| block[:type] == 'server_tool_result' }
        expect(result_block.dig(:content, 0, :text)).to eq(payload)
        expect(result_block[:is_error]).to be(true) if failure
        items = [{ role: 'assistant', content: blocks }]
      end

      submit(path: path, messages: [question, *items, follow_up], scenario: :text)
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      expect(FakeProvider.calls.size).to eq(3)
      expect(events.map { |event| event[:request_id] }).to eq(meters.map { |event| event[:request_id] })
      expect(meters.map { |event| event[:total_tokens] }).to eq([21, 7])
      expect(events.map { |event| event.dig(:tokens, :total_tokens) }).to eq([21, 7])
      expect(meters.flat_map { |event| event[:route_attempt_details].map { |attempt| attempt[:status] } }).to eq(%i[success success success])
      sent = FakeProvider.calls.last.fetch(:messages)
      calls = sent.flat_map { |message| Array(message.tool_calls) }
      expect(calls).to contain_exactly(have_attributes(id: 'call_fake_legion', name: 'fake_legion_echo', result: nil))
      expect(Legion::JSON.dump(calls).bytesize).to be < 1024
      results = sent.select { |message| message.role == :tool }
      expect(results).to contain_exactly(have_attributes(tool_call_id: 'call_fake_legion'))
      expect(results.first.text.length).to be <= 600
      if payload.length > 600
        expect(Legion::JSON.load(results.first.text)).to start_with('[TRUNCATED:')
      else
        expect(results.first.text).to eq(payload)
      end
      expect(sent.last.text).to eq(follow_up[:content])
    end
  end
end
