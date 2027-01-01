# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Tool inventory through the execution proxy', type: :request do
  let(:special) { Legion::LLM::Tools::Special }
  let(:prefix) { 'a' * Legion::LLM::Types::TOOL_NAME_MAX_LENGTH }
  let(:entries) do
    %w[first second third].map do |suffix|
      { name: "#{prefix}_#{suffix}", extension: 'lex-probe', runner: 'jobs', tool_class: Class.new, deferred: true }
    end + [{ name: 'other', extension: 'lex-other', runner: 'ops', function: 'inspect', deferred: false }]
  end
  let(:arguments) { { extension: '*' } }
  let(:tool) { 'legion_list_all_tools' }
  let(:window) { 1_010_000 }

  before do
    MatrixHelper.configure_for_fake!
    Legion::Settings[:llm][:system_baseline] = nil
    SsotV3SnapshotFactory.reset!
    draft = SsotV3SnapshotFactory.offering_draft(
      model: MatrixHelper::FAKE_MODEL, tier: :direct, supported: %i[chat stream_chat],
      capabilities: { streaming: :supported, tools: :supported }, context: window, max_output: 128_000
    )
    SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: 'primary', drafts: [draft], callable: FakeProvider.adapter)
    allow(Legion::Settings::Extensions).to receive(:tools).and_return(entries)
    allow(special).to receive(:runtime_inventory).and_return({})
    allow(special).to receive(:dispatch).and_call_original
    allow(FakeProvider::Fixtures).to receive(:server_tool_legion_response).and_wrap_original do |original, model|
      reply = original.call(model)
      next reply if reply.tool_calls.empty?

      reply.with(tool_calls: [reply.tool_calls.first.with(name: tool, arguments: arguments)])
    end
  end

  after { MatrixHelper.restore_started_state! }

  def send_request(messages:, stream:, **)
    payload = if messages
                { max_tokens: 128_000, messages: [{ role: 'user', content: 'Call the inventory once.' }], tool_choice: { type: 'tool', name: tool } }
              else
                { max_output_tokens: 64_000, input: 'Call the inventory once.', tool_choice: { type: 'function', name: tool } }
              end
    input = Legion::JSON.dump(payload.merge(model: MatrixHelper::FAKE_MODEL, stream: stream, temperature: 0))
    headers = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json',
                'HTTP_X_LEGION_INSTANCE' => 'primary' }
    path = messages ? '/v1/messages' : '/v1/responses'
    FakeProvider.with_scenario(:server_tool_legion) do
      Rack::MockRequest.new(MatrixHelper.app_class).post(path, headers.merge(input: input))
    end
  end

  def tool_payload(reply:, messages:, stream:, **)
    expect(reply.status).to eq(200)
    frames = stream ? MatrixHelper.parse_sse(reply.body).map(&:last) : []
    if messages
      blocks = stream ? frames.filter_map { |frame| frame[:content_block] } : Legion::JSON.load(reply.body).fetch(:content)
      results = blocks.select { |item| item[:type] == 'server_tool_result' }
      expect(results.size).to eq(1)
      results.first.dig(:content, 0, :text)
    else
      response = stream ? frames.last.fetch(:response) : Legion::JSON.load(reply.body)
      results = response.fetch(:output).select { |item| item[:type] == 'mcp_call' }
      expect(results).to contain_exactly(include(name: tool, status: 'completed'))
      results.first.fetch(:output)
    end
  end

  [false, true].product([false, true]).each do |messages, stream|
    it "retains every registry name and one server receipt, Messages=#{messages}, stream=#{stream}" do
      reply = send_request(messages: messages, stream: stream)
      payload = tool_payload(reply: reply, messages: messages, stream: stream)
      result = Legion::JSON.load(payload)
      tools = result.fetch(:extensions).values.flat_map { |group| group.values.flatten }
      expect(result[:total]).to eq(entries.size)
      expect(tools.map { |item| item.fetch(:name) }).to eq(entries.map { |item| item.fetch(:name) })
      expect(special).to have_received(:dispatch).once
      expect(FakeProvider.calls.size).to eq(2)
      expect(FakeProvider.calls.last.fetch(:messages).last.text).to eq(payload)
    end
  end

  it 'treats only an exact wildcard as an omitted extension while retaining deferred and substring filters' do
    all = special.all_tools_inventory
    expect(special.all_tools_inventory(extension: '*')).to eq(all)
    expect(special.all_tools_inventory('extension' => '*', 'deferred' => false)).to eq(special.all_tools_inventory(deferred: false))
    expect(special.all_tools_inventory(extension: 'lex-pro')).to include(total: 3)
    expect(special.all_tools_inventory(extension: 'probe', deferred: false)).to include(total: 0)
    expect(special.all_tools_inventory(extension: 'pro*')).to include(total: 0)
    expect(special.all_tools_inventory(extension: ' * ')).to include(total: 0)
  end

  context 'with a structured server result' do
    let(:output) do
      record = { history_available: true, run_id: 'live-lookup', transcript: '', answer: 'Check the second result.' }
      record[:transcript] = 'x' * (8_912 - Legion::JSON.dump(record).length)
      Legion::JSON.dump(record)
    end

    before { allow(special).to receive(:dispatch).and_return(status: :success, result: output) }

    def continuation(stream:, **)
      reply = send_request(messages: false, stream: stream)
      expect(tool_payload(reply: reply, messages: false, stream: stream)).to eq(output)
      expect(special).to have_received(:dispatch).once
      expect(FakeProvider.calls.size).to eq(2)
      FakeProvider.calls.last.fetch(:messages).last.text
    end

    [false, true].each do |stream|
      [1, 2].each do |limit|
        it "fails before another submission if the JSON marker cannot fit a strict #{limit}-character limit, stream=#{stream}" do
          Legion::Settings[:llm][:tools].merge!(result_max_dispatch_chars: limit, preserve_active_json: false)
          reply = send_request(messages: false, stream: stream)
          if stream
            frames = MatrixHelper.parse_sse(reply.body).map(&:last)
            expect(frames.count { |frame| frame[:type] == 'response.mcp_call.completed' }).to eq(1)
            expect(frames.map { |frame| frame[:type] }).not_to include('response.completed')
            expect(frames.last).to(satisfy { |frame| frame[:error] || frame[:type] == 'server_error' })
          else
            expect(reply.status).to eq(500)
            expect(Legion::JSON.load(reply.body)).to have_key(:error)
          end
          expect(special).to have_received(:dispatch).once
          expect(FakeProvider.calls.size).to eq(1)
        end
      end

      it "preserves a fitting active result even with no room for a preview, stream=#{stream}" do
        Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 1
        expect(continuation(stream: stream)).to eq(output)
      end

      it "fits the smallest marked JSON string in three characters, stream=#{stream}" do
        Legion::Settings[:llm][:tools].merge!(result_max_dispatch_chars: 3, preserve_active_json: false)
        preview = continuation(stream: stream)
        expect(preview.length).to eq(3)
        expect(Legion::JSON.load(preview)).to eq('…')
      end

      it "keeps the complete active JSON when the folded request fits, stream=#{stream}" do
        expect(output.length).to eq(8_912)
        expect(continuation(stream: stream)).to eq(output)
      end

      it "honors strict clipping at the explicit 5,000-character limit, stream=#{stream}" do
        Legion::Settings[:llm][:tools].merge!(result_max_dispatch_chars: 5_000, preserve_active_json: false)
        preview = continuation(stream: stream)
        expect(preview.length).to be <= 5_000
        text = Legion::JSON.load(preview)
        expect(text).to start_with('[TRUNCATED:')
        expect(text).to include('live-lookup', 'Check the second result.')
      end
    end

    context 'with a JSON array containing escaped and multibyte text' do
      let(:output) { Legion::JSON.dump(["🌒\n\"\\界" * 1_500, 'complete-array']) }

      it 'preserves exact bytes on an active request with an explicitly configured preview length' do
        Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 5_000
        expect(continuation(stream: true)).to eq(output)
      end

      it 'measures the encoded length of the incomplete preview' do
        Legion::Settings[:llm][:tools].merge!(result_max_dispatch_chars: 256, preserve_active_json: false)
        preview = continuation(stream: false)
        expect(preview.length).to be <= 256
        expect(Legion::JSON.load(preview)).to include('[TRUNCATED:', '🌒', 'complete-array')
      end
    end

    context 'with malformed JSON' do
      let(:output) { "{\"incomplete\":\"#{'x' * 9_000}" }

      it 'keeps the existing text cap' do
        expect(continuation(stream: false)).to start_with("#{output[0, 5_000]}\n\n[TRUNCATED:")
      end
    end
  end

  context 'with a large special inventory' do
    let(:tool) { 'legion_list_special_tools' }
    let(:arguments) { {} }
    let(:entries) do
      Array.new(400) do |index|
        { name: "sample_#{index}", description: 'ø界🌒' * 110, extension: 'lex-probe', runner: 'jobs',
          function: "call_#{index}", deferred: true }
      end
    end

    it 'retains the complete result on both sides when the configured dispatch limit is disabled' do
      Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 0
      reply = send_request(messages: false, stream: true)
      payload = tool_payload(reply: reply, messages: false, stream: true)
      catalog = Legion::JSON.load(payload)
      expect(catalog.fetch(:settings_extensions_tools).size).to eq(entries.size)
      expect(special).to have_received(:dispatch).once
      expect(FakeProvider.calls.size).to eq(2)
      expect(FakeProvider.calls.last.fetch(:messages).last.text).to eq(payload)
    end

    context 'when the result exceeds the remaining pinned context' do
      # Reserve room for the tool schemas, continuation instruction, preview
      # and Messages' 128k output budget. The complete inventory cannot fit.
      let(:window) { 200_000 }

      [false, true].product([false, true]).each do |messages, stream|
        it "preserves the complete client result but bounds the tool continuation, Messages=#{messages}, stream=#{stream}" do
          limit = 600
          Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = limit
          reply = send_request(messages: messages, stream: stream)
          payload = tool_payload(reply: reply, messages: messages, stream: stream)
          expect(payload.bytesize).to be > window
          catalog = Legion::JSON.load(payload)
          expect(catalog.fetch(:settings_extensions_tools).map { |row| row[:name] }).to eq(entries.map { |entry| entry[:name] })
          expect(catalog[:settings_extensions_tools].last[:description]).to eq(entries.last[:description])
          expect(special).to have_received(:dispatch).once
          expect(FakeProvider.calls.size).to eq(2)
          call, result = FakeProvider.calls.last.fetch(:messages).last(2)
          expect(result.tool_call_id).to eq(call.tool_calls.first.id)
          expect(result.text.length).to be <= limit
          preview = Legion::JSON.load(result.text)
          expect(preview).to start_with('[TRUNCATED:')
          expect(preview).to include(payload[0, 80])
          expect(preview).not_to include(entries[200][:name])
          expect(result.text).not_to include(entries.last[:name])
          expect(result.text).to be_valid_encoding
        end
      end

      it 'still rejects an oversized follow-up with the limit disabled' do
        Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 0
        reply = send_request(messages: false, stream: true)
        frames = MatrixHelper.parse_sse(reply.body).map(&:last)
        expect(frames.count { |frame| frame[:type] == 'response.mcp_call.completed' }).to eq(1)
        expect(frames.last).to(satisfy { |frame| frame[:error] || frame[:type] == 'server_error' })
        expect(frames.map { |frame| frame[:type] }).not_to include('response.completed')
        expect(special).to have_received(:dispatch).once
        expect(FakeProvider.calls.size).to eq(1)
      end

      it 'requires a fitting lane if there is no room for a marked preview' do
        Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 2
        reply = send_request(messages: false, stream: false)
        expect(reply.status).to eq(400)
        expect(Legion::JSON.load(reply.body)).to have_key(:error)
        expect(special).to have_received(:dispatch).once
        expect(FakeProvider.calls.size).to eq(1)
      end
    end
  end
end
