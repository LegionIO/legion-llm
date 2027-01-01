# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/extensions/llm/stream_accumulator'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/anthropic/messages'

RSpec.describe 'Messages content block lifecycle', type: :request do
  include Rack::Test::Methods

  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:legacy) { Legion::LLM::API::Translators::AnthropicResponse }
  let(:translator) { Legion::LLM::API::ClientTranslators::AnthropicMessages.new }

  before { MatrixHelper.configure_for_fake! }
  after { MatrixHelper.restore_started_state! }

  def submit(scenario: :text, stream: true, headers: {}, **options)
    body = {
      model: MatrixHelper::FAKE_MODEL, max_tokens: 128, stream: stream,
      messages: [{ role: 'user', content: 'Help me.' }], **options
    }
    FakeProvider.with_scenario(scenario) do
      env = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json' }
      post '/v1/messages', Legion::JSON.dump(body), env.merge(headers)
    end
    expect(last_response.status).to eq(200)
    return Legion::JSON.load(last_response.body) unless stream

    MatrixHelper.parse_sse(last_response.body).map(&:last)
  end

  def replay(chunks:, **)
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      accumulator = Legion::Extensions::Llm::StreamAccumulator.new
      chunks.each { |chunk| accumulator.add(chunk).each(&emit) }
      accumulator.flush_pending_chunk.each(&emit)
      response = accumulator.to_response(model: MatrixHelper::FAKE_MODEL)
      emit.call(canonical::Chunk.done(request_id: 'fixture', stop_reason: response.stop_reason, usage: response.usage))
      response
    end
  end

  def block_boundaries(events:, **)
    events.filter_map do |event|
      [event[:type], event[:index]] if %w[content_block_start content_block_stop].include?(event[:type])
    end
  end

  %i[namespaces legacy].each do |tree|
    context "with #{tree} routes" do
      let(:app) do
        next MatrixHelper.app_class if tree == :namespaces

        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          register Legion::LLM::API::Native::Helpers
          register Legion::LLM::API::Anthropic::Messages
        end
      end

      it 'keeps enabled debug projections out of human admission' do
        admission = Legion::LLM::Inference::Steps::HumanTurn
        allow(admission).to receive(:origin).and_call_original
        submit(stream: false, headers: { 'HTTP_X_LEGION_FORMAT' => 'canonical' })
        submit(headers: { 'HTTP_X_LEGION_DEBUG' => 'echo-request' })
        expect(admission).to have_received(:origin).with(hash_including(current: nil)).twice
      end

      [true, false].each do |split|
        it "closes the thinking block with one signature before text, separate signature=#{split}" do
          chunks = [canonical::Chunk.thinking_delta(delta: 'Reason', request_id: 'fixture', signature: split ? nil : 'sig')]
          chunks << canonical::Chunk.thinking_delta(delta: '', signature: 'sig', request_id: 'fixture') if split
          chunks << canonical::Chunk.text_delta(delta: 'Visible answer.', request_id: 'fixture')
          chunks << canonical::Chunk.done(stop_reason: :end_turn, request_id: 'fixture')
          replay(chunks: chunks)
          events = submit
          expect(block_boundaries(events: events)).to eq([
                                                           ['content_block_start', 0], ['content_block_stop', 0], ['content_block_start', 1], ['content_block_stop', 1]
                                                         ])
          expect(events.filter_map { |event| event[:delta] if event[:type] == 'content_block_delta' }).to eq([
                                                                                                               { type: 'thinking_delta', thinking: 'Reason' },
                                                                                                               { type: 'signature_delta', signature: 'sig' },
                                                                                                               { type: 'text_delta', text: 'Visible answer.' }
                                                                                                             ])
          expect(events.last[:type]).to eq('message_stop')
        end
      end

      it 'sends an empty opening object and the complete client input exactly once' do
        events = submit(scenario: :tool_single, tools: [{ name: 'bash', description: 'fixture', input_schema: { type: 'object' } }])
        blocks = events.filter_map { |event| event[:content_block] }
        expect(blocks).to contain_exactly(include(type: 'tool_use', name: 'bash', input: {}))
        fragments = events.filter_map { |event| event.dig(:delta, :partial_json) }
        expect(Legion::JSON.load(fragments.join)).to eq(command: 'ls -la')
        expect(events.filter_map { |event| event.dig(:delta, :stop_reason) }).to eq(['tool_use'])
      end

      %i[buffered unbuffered].each do |mode|
        it "keeps a deferred tool before subsequent text with #{mode} fragments" do
          Legion::Settings[:llm][:streaming][:tool_call_buffering] = mode
          fragments = [
            canonical::Chunk.tool_call_delta(tool_call: { id: 'call-1', name: 'check', arguments: '{"key":', index: 0 }, request_id: 'fixture'),
            canonical::Chunk.tool_call_delta(tool_call: { arguments: '1}', index: 0 }, request_id: 'fixture'),
            canonical::Chunk.text_delta(delta: 'Trailing text.', request_id: 'fixture'),
            canonical::Chunk.done(request_id: 'fixture', stop_reason: :tool_use)
          ]
          replay(chunks: fragments)
          events = submit(tools: [{ name: 'check', description: 'fixture', input_schema: { type: 'object' } }])
          expect(events.filter_map { |event| event.dig(:content_block, :type) }).to eq(%w[tool_use text])
          expect(block_boundaries(events: events)).to eq([
                                                           ['content_block_start', 0], ['content_block_stop', 0], ['content_block_start', 1], ['content_block_stop', 1]
                                                         ])
          expect(Legion::JSON.load(events.filter_map { |event| event.dig(:delta, :partial_json) }.join)).to eq(key: 1)
        end
      end

      %i[max_tokens content_filter error].each do |reason|
        it "ends a published, incomplete client call with one dialect error after #{reason}" do
          MatrixHelper.register_legion_tool!
          Legion::Settings[:llm][:streaming][:tool_call_buffering] = :unbuffered
          server = FakeProvider::Fixtures.tool_call(name: MatrixHelper::FakeLegionEcho.tool_name, args: { value: 'one' }, id: 'earlier')
          client = FakeProvider::Fixtures.tool_call(name: 'check', args: { key: 1 }, id: 'unfinished')
          responses = [server, client].map do |call|
            canonical::Response.build(model: MatrixHelper::FAKE_MODEL, tool_calls: [call],
                                      stop_reason: call == server ? :tool_use : reason, usage: FakeProvider::Fixtures.usage(input: 5, output: 3))
          end
          allow(FakeProvider::Fixtures).to receive(:server_tool_legion_response).and_return(*responses)
          events = submit(scenario: :server_tool_legion, tools: [{ name: 'check', description: 'Fixture', input_schema: { type: 'object' } }])
          expect(events.filter_map { |item| item.dig(:content_block, :type) }).to eq(%w[server_tool_use server_tool_result tool_use])
          expect(events.filter_map { |item| item[:error] }).to contain_exactly(include(type: 'api_error'))
          expect(events.last[:type]).to eq('error')
          expect(events.map { |item| item[:type] } & %w[message_delta message_stop]).to be_empty
        ensure
          MatrixHelper.unregister_legion_tool!
        end
      end

      [false, true].each do |stream|
        it "renders the completed server exchange before final text, stream=#{stream}" do
          MatrixHelper.register_legion_tool!
          wire = submit(scenario: :server_tool_legion, stream: stream)
          blocks = stream ? wire.filter_map { |event| event[:content_block] } : wire.fetch(:content)
          expect(blocks.map { |block| block[:type] }).to eq(%w[server_tool_use server_tool_result text])
          expect(blocks[1]).to include(id: blocks.first[:id], content: [{ type: 'text', text: 'echo:ping' }])
        ensure
          MatrixHelper.unregister_legion_tool!
        end
      end
    end
  end

  def messages_for(tool:, **)
    response = Legion::LLM::Inference::Response.build(
      request_id: 'fixture', conversation_id: 'conv', message: { role: :assistant, content: 'Done.' },
      tools: [tool], stop: { reason: :end_turn }
    )
    [
      translator.format_response(response, model: 'fake', request_id: 'reply'),
      legacy.format(response, model: 'fake', request_id: 'reply')
    ]
  end

  %i[buffered unbuffered].each do |mode|
    it "handles provider loss during a #{mode} client argument without a second visible block zero" do
      wire = +''
      emitter = translator.events_emitter(wire, request_id: 'reply', model: 'fake')
      assembler = Legion::LLM::API::StreamAssembler.new(emitter: emitter, request_id: 'reply', model: 'fake',
                                                        tool_call_buffering: mode, initial_lane: { id: 'a' })
      declaration = canonical::ToolDefinition.build(name: 'check', description: 'Fixture', parameters: { type: 'object' })
      assembler.provider_round_started(client_tools: [declaration])
      fragment = { id: 'partial', name: 'check', arguments: '{"value":', index: 0 }
      assembler.push(canonical::Chunk.tool_call_delta(request_id: 'reply', tool_call: fragment))
      assembler.provider_failover_pending!(from: { id: 'a' })
      assembler.begin_dispatch_on(lane: { id: 'b' })
      assembler.provider_round_started(client_tools: [])
      assembler.push(canonical::Chunk.text_delta(request_id: 'reply', delta: 'Backup completed.'))
      assembler.push(canonical::Chunk.done(request_id: 'reply', stop_reason: :end_turn))
      assembler.finalize(Legion::LLM::Inference::Response.build(
                           request_id: 'reply', conversation_id: 'conv', message: { role: :assistant, content: 'Backup completed.' }, stop: { reason: :end_turn }
                         ))
      events = MatrixHelper.parse_sse(wire).map(&:last)
      expect(events.select { |e| e[:type] == 'content_block_start' }.map { |e| e[:index] }).to eq([0])
      if mode == :unbuffered
        expect(emitter.completed_response_id).to be_nil
        expect(events.last).to include(type: 'error', error: include(type: 'api_error'))
        expect(events.map { |item| item[:type] } & %w[message_delta message_stop]).to be_empty
      else
        expect(emitter.completed_response_id).to eq('reply')
        expect(events.last[:type]).to eq('message_stop')
        expect(events.filter_map { |e| e.dig(:content_block, :type) }).to eq(['text'])
      end
    end
  end

  %i[success error].each do |status|
    it "does not ask a client to repeat an existing #{status} receipt" do
      tool = canonical::ToolCall.build(id: 'call-1', name: 'check', source: :client, status: status,
                                       result: status == :success ? false : nil, error: status == :error ? 'declined' : nil)
      messages_for(tool: tool).each do |wire|
        expect(wire).to include(stop_reason: 'end_turn', content: [{ type: 'text', text: 'Done.' }])
      end
    end
  end

  %i[registry mcp].each do |source|
    it "retains an error-only #{source} receipt without treating it as pending" do
      tool = canonical::ToolCall.build(id: 'failed', name: 'check', source: source, status: :error, error: 'unavailable')
      messages_for(tool: tool).each do |wire|
        expect(wire[:stop_reason]).to eq('end_turn')
        expect(wire[:content][1]).to include(id: 'failed', type: 'server_tool_result', is_error: true, content: [{ type: 'text', text: 'unavailable' }])
      end
    end

    it "preserves a false or failed #{source} result without creating an actionable client tool" do
      tool = canonical::ToolCall.build(id: 'call-1', name: 'check', source: source, arguments: { key: 1 })
      [false, 'unavailable'].each do |result|
        finished = tool.with_result(result: result, status: result ? :error : :success)
        messages_for(tool: finished).each do |wire|
          expect(wire[:stop_reason]).to eq('end_turn')
          expect(wire[:content].map { |block| block[:type] }).to eq(%w[server_tool_use server_tool_result text])
          expect(wire[:content][1]).to include(id: 'call-1', content: [{ type: 'text', text: result.to_s }])
          expect(wire[:content][1][:is_error]).to eq(result ? true : nil)
        end
      end
    end

    it "pauses on pending #{source} without asking the client to execute it" do
      tool = canonical::ToolCall.build(id: 'call-1', name: 'check', source: source, status: :running)
      messages_for(tool: tool).each do |wire|
        expect(wire[:stop_reason]).to eq('pause_turn')
        expect(wire[:content].map { |block| block[:type] }).to eq(%w[text server_tool_use])
      end
    end
  end
end
