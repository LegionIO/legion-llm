# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Canonical tool stream ownership', type: :request do
  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_call_original
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def submit(path:, **)
    request = { model: MatrixHelper::FAKE_MODEL, stream: true, max_tokens: 256 }
    if path == '/v1/responses'
      request[:input] = 'list legionio tools'
    else
      request[:messages] = [{ role: 'user', content: 'list legionio tools' }]
    end
    response = FakeProvider.with_scenario(:server_tool_legion) do
      Rack::MockRequest.new(MatrixHelper.app_class).post(
        path, input: Legion::JSON.dump(request), 'CONTENT_TYPE' => 'application/json',
        'HTTP_ACCEPT' => 'text/event-stream', 'HTTP_X_LEGION_FORMAT' => 'canonical'
      )
    end
    expect(response.status).to eq(200), response.body
    MatrixHelper.parse_sse(response.body).filter_map(&:last)
  end

  %w[/v1/chat/completions /v1/messages /v1/responses].product(%i[buffered unbuffered], [false, true]).each do |path, buffering, failed|
    it "keeps #{path} server-owned through the next provider round, #{buffering}, failed=#{failed}" do
      Legion::Settings[:llm][:streaming][:tool_call_buffering] = buffering
      allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_raise(ArgumentError, 'fixture failed') if failed
      events = submit(path: path)
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      expect(FakeProvider.calls.size).to eq(2)
      expect(events.select { |e| e[:type] == 'tool_call_open' }).to contain_exactly(include(server_tool: true))
      results = events.select { |e| e[:type] == 'server_tool_result' }
      expect(results).to contain_exactly(include(tool_call_id: 'call_fake_legion'))
      expect(results.first[:result]).to include(failed ? 'fixture failed' : 'echo:ping')
      expect(results.first[:error].nil?).to eq(!failed)
      expect(events.last[:type]).to eq('done')
    end
  end
end
