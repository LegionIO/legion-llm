# frozen_string_literal: true

require_relative 'matrix_helper'
require 'stringio'
require 'legion/extensions/llm/stream_accumulator'

RSpec.describe 'Tool call identity and execution receipts', type: :request do
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:client) { FakeProvider::Fixtures.tool_call(name: 'fixture_lookup', args: { city: 'Springfield' }, id: 'handoff') }
  let(:human) { { role: 'user', content: 'list legionio tools' } }

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_call_original
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def server(id, value)
    FakeProvider::Fixtures.tool_call(name: MatrixHelper::FakeLegionEcho.tool_name, args: { value: value }, id: id).with(source: nil)
  end

  def rounds(*batches, stop: :tool_use)
    responses = batches.map.with_index do |actions, index|
      reason = index == batches.size - 1 ? stop : :tool_use
      canonical::Response.build(model: MatrixHelper::FAKE_MODEL, text: '', tool_calls: actions, stop_reason: reason,
                                usage: FakeProvider::Fixtures.usage(input: 5, output: 3))
    end
    allow(FakeProvider::Fixtures).to receive(:server_tool_legion_response).and_return(*responses)
  end

  def submit(stream:, messages: [human], scenario: :server_tool_legion, responses: false, client_closed: nil)
    definition = { name: 'fixture_lookup', description: 'Fixture', parameters: { type: 'object', properties: { city: { type: 'string' } } } }
    payload = if responses
                { model: MatrixHelper::FAKE_MODEL, input: human[:content], stream: stream, tools: [definition.merge(type: 'function')] }
              else
                { model: MatrixHelper::FAKE_MODEL, messages: messages, stream: stream, tools: [{ type: 'function', function: definition }] }
              end
    path = responses ? '/v1/responses' : '/v1/chat/completions'
    FakeProvider.with_scenario(scenario) do
      Rack::MockRequest.new(MatrixHelper.app_class).post(
        path, input: Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json',
        'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json', 'puma.connection_closed?' => client_closed
      )
    end
  end

  def handoff(stream:)
    response = submit(stream: stream)
    expect(response.status).to eq(200), response.body
    frames = stream ? MatrixHelper.parse_sse(response.body).map(&:last).compact : [Legion::JSON.load(response.body)]
    choices = frames.filter_map { |frame| frame.dig(:choices, 0) }
    expect(choices.last[:finish_reason]).to eq('tool_calls')
    parts = choices.map { |choice| choice[:message] || choice[:delta] }
    calls = parts.flat_map { |part| Array(part[:tool_calls]) }
    expect(calls.filter_map { |call| call[:id] }).to eq([client.id])
    expect(calls.filter_map { |call| call.dig(:function, :name) }).to eq([client.name])
    expect(Legion::JSON.load(calls.filter_map { |call| call.dig(:function, :arguments) }.join)).to eq(client.arguments)
    parts.filter_map { |part| part[:content] }.join
  end

  it 'distinguishes reused IDs across rounds when tool audits arrive in reverse order' do
    events = Queue.new
    allow(Legion::LLM::Audit).to receive(:emit_tools) { |event| events << event }
    rounds([server('shared', 'first')], [server('shared', 'second')], [], stop: :end_turn)
    expect(submit(stream: false).status).to eq(200)
    expect(FakeProvider.calls.size).to eq(3)

    deliveries = Array.new(2) { events.pop(timeout: 5) }.reverse
    expect(deliveries.map { |event| event.fetch(:exchange_id) }.uniq.size).to eq(1)
    expect(deliveries).to match([
                                  include(tool_call: include(id: 'shared', index: 2), result: 'echo:second'),
                                  include(tool_call: include(id: 'shared', index: 1), result: 'echo:first')
                                ])
  end

  [false, true].each do |stream|
    it "shares the server call budget across rounds and still hands off a client action, stream=#{stream}" do
      rounds([server('first', 'one')], [server('second', 'two'), server('skipped', 'three'), client])
      text = Legion::Settings.with_overlay(llm: { tools: { max_calls_per_turn: 2 } }) { handoff(stream: stream) }
      expect(text).to include("result (first):\necho:one", "result (second):\necho:two")
      expect(text).not_to include('skipped', 'echo:three')
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).twice
    end

    it "keeps only completed receipts when the provider asks for more work after the cap, stream=#{stream}" do
      rounds([server('first', 'one')], [server('skipped', 'two')], [server('never', 'three')])
      response = Legion::Settings.with_overlay(llm: { tools: { max_calls_per_turn: 1 } }) do
        submit(stream: stream, responses: true)
      end
      expect(FakeProvider.calls.size).to eq(2)
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      expect(response.body).to include('echo:one')
      expect(response.body).not_to include('echo:two', 'echo:three')
    end

    it "retains unlimited server calls when the cap is disabled, stream=#{stream}" do
      rounds([server('first', 'one')], [server('second', 'two'), client])
      text = Legion::Settings.with_overlay(llm: { tools: { max_calls_per_turn: 0 } }) { handoff(stream: stream) }
      expect(text).to include('echo:one', 'echo:two')
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).twice
    end

    [false, true].each do |batch|
      it "stops before another dispatch when the host confirms a closed client, batch=#{batch}, stream=#{stream}" do
        closed = false
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_wrap_original do |original, **args|
          closed = true
          original.call(**args)
        end
        first = [server('first', 'one')]
        first << server('skipped', 'two') if batch
        rounds(first, [server('never', 'three')])
        response = submit(stream: stream, client_closed: -> { closed })
        expect(response.body).not_to include('echo:two', 'echo:three')
        expect(FakeProvider.calls.size).to eq(1)
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      end
    end

    it "preserves a client handoff reusing a completed server ID, stream=#{stream}" do
      rounds([server(client.id, 'first')], [client.with(source: nil)])
      text = handoff(stream: stream)
      expect(text.scan("result (handoff):\necho:first").size).to eq(1)
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
    end

    it "never attributes a false result to a skipped same-name call, stream=#{stream}" do
      allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return(false)
      rounds([server('original', 'one')], [server('repeat', 'one'), server('skipped', 'two'), client])
      text = handoff(stream: stream)
      expect(text).to include("result (original):\nfalse")
      expect(text).not_to include('repeat', 'skipped')
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      expect(FakeProvider.calls.last.fetch(:messages).last).to have_attributes(role: :tool, tool_call_id: 'original', text: 'false')
    end

    it "never attributes an earlier failure to another call, stream=#{stream}" do
      allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_raise(ArgumentError, 'fixture failure')
      rounds([server('failed', 'one')], [server('repeat', 'one'), server('skipped', 'two'), client])
      text = handoff(stream: stream)
      expect(text).to include('result (failed)', 'fixture failure')
      expect(text).not_to include('repeat', 'skipped')
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
    end

    { max_tokens: 'length', content_filter: 'content_filter', error: 'error' }.each do |reason, finish|
      it "never runs or hands off a tool after #{reason}, stream=#{stream}" do
        rounds([server('early', 'one')], [client, server('late', 'two')], stop: reason)
        response = submit(stream: stream)
        frames = stream ? MatrixHelper.parse_sse(response.body).map(&:last).compact : [Legion::JSON.load(response.body)]
        expect(frames.filter_map { |item| item.dig(:choices, 0, :finish_reason) }).to eq([finish])
        expect(response.body).to include('echo:one')
        expect(response.body).not_to include('echo:two')
        expect(FakeProvider.calls.size).to eq(2)
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      end
    end

    it "stops an ambiguous second round before dispatch or replay, stream=#{stream}" do
      rounds([server('first', 'one')], [server(client.id, 'two'), client])
      response = submit(stream: stream)
      expect(response.status).to eq(stream ? 200 : 500)
      frames = stream ? MatrixHelper.parse_sse(response.body).map(&:last).compact : [Legion::JSON.load(response.body)]
      expect(frames.last.dig(:error, :type)).to eq('server_error')
      expect(frames.last.dig(:error, :message)).to include('tool call ID')
      expect(frames.filter_map { |frame| frame.dig(:choices, 0, :finish_reason) }).to be_empty
      expect(FakeProvider.calls.size).to eq(2)
      expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
    end
  end

  it 'excludes an unbuffered provisional function from an incomplete Responses terminal' do
    rounds([server('early', 'one')], [client, server('late', 'two')], stop: :max_tokens)
    response = submit(stream: true, responses: true)
    events = MatrixHelper.parse_sse(response.body).map(&:last).compact
    expect(events).to include(a_hash_including(type: 'response.output_item.added', item: a_hash_including(type: 'function_call')))
    expect(events.last[:type]).to eq('response.incomplete')
    expect(events.last.dig(:response, :output)).to match([a_hash_including(type: 'mcp_call', id: 'early', status: 'completed', output: 'echo:one')])
    expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
  end

  it 'honors a failed terminal chunk even if the final response advertises tool use' do
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, **, &emit|
      emit.call(canonical::Chunk.done(request_id: 'stream', stop_reason: :content_filter))
      canonical::Response.build(model: MatrixHelper::FAKE_MODEL, tool_calls: [server('ignored', 'value'), client], stop_reason: :tool_use)
    end
    frames = MatrixHelper.parse_sse(submit(stream: true).body).map(&:last).compact
    expect(frames.filter_map { |item| item.dig(:choices, 0, :finish_reason) }).to eq(['content_filter'])
    expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
    expect(FakeProvider.calls.size).to eq(1)
  end

  it 'rejects duplicate IDs even when the declared tool names match' do
    rounds([server('duplicate', 'one'), server('duplicate', 'two')])
    response = submit(stream: false)
    expect(response.status).to eq(500)
    expect(Legion::JSON.load(response.body).dig(:error, :message)).to include('tool call ID')
    expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
  end

  it 'reports only the server calls that fit under the per-turn cap' do
    limit = Legion::Settings[:llm][:tools][:max_calls_per_turn]
    calls = Array.new(limit + 1) { |index| server("call-#{index}", "value-#{index}") }
    rounds([*calls, client])
    text = handoff(stream: false)
    expect(MatrixHelper::FakeLegionEcho).to have_received(:call).exactly(limit).times
    expect(text.scan(/result \(call-(\d+)\):\necho:value-(\d+)/)).to eq(Array.new(limit) { |index| [index.to_s, index.to_s] })
    expect(text).not_to include("result (call-#{limit})")
  end

  it 'rejects conflicting wire indices even when the provider accumulator collapses the calls' do
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, **, &emit|
      accumulator = Legion::Extensions::Llm::StreamAccumulator.new(request_id: 'stream')
      %w[one two].each_with_index do |value, index|
        fragment = { id: 'duplicate', index: index, name: MatrixHelper::FakeLegionEcho.tool_name, arguments: Legion::JSON.dump({ value: value }) }
        accumulator.add(canonical::Chunk.tool_call_delta(request_id: 'stream', tool_call: fragment)).each(&emit)
      end
      terminal = canonical::Chunk.done(request_id: 'stream', stop_reason: :tool_use)
      accumulator.add(terminal)
      emit.call(terminal)
      accumulator.to_response(model: MatrixHelper::FAKE_MODEL)
    end
    response = submit(stream: true)
    frames = MatrixHelper.parse_sse(response.body).map(&:last).compact
    expect(frames.last.dig(:error, :message)).to include('tool call ID')
    expect(FakeProvider.calls.size).to eq(1)
    expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
  end

  it 'keeps a completed client exchange in history when the next turn reuses its ID' do
    messages = []
    %w[first second].each do |city|
      messages << human.merge(content: "list legionio tools for #{city}")
      rounds([client.with(arguments: { city: city })])
      call = Legion::JSON.load(submit(stream: false, messages: messages).body).dig(:choices, 0, :message)
      expect(call.dig(:tool_calls, 0, :id)).to eq(client.id)
      messages << call
      messages << { role: 'tool', tool_call_id: client.id, content: "answer #{city}" }
      reply = submit(stream: false, messages: messages, scenario: :text)
      messages << Legion::JSON.load(reply.body).dig(:choices, 0, :message)
    end
    history = FakeProvider.calls.last.fetch(:messages)
    calls = history.flat_map { |item| Array(item.tool_calls) }
    expect(calls.map(&:id)).to eq([client.id, client.id])
    expect(calls.map { |call| call.arguments.transform_keys(&:to_sym) }).to eq([{ city: 'first' }, { city: 'second' }])
    expect(history.select { |item| item.role == :tool }.map(&:text)).to eq(['answer first', 'answer second'])
    expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
  end

  %i[buffered unbuffered].each do |mode|
    it "keeps MCP success and failure in their own completed rounds with #{mode} streaming" do
      out = StringIO.new
      translator = Legion::LLM::API::ClientTranslators::OpenAIResponses.new
      assembler = Legion::LLM::API::StreamAssembler.new(
        emitter: translator.events_emitter(out, request_id: 'mcp', model: 'fixture'),
        request_id: 'mcp', model: 'fixture', tool_call_buffering: mode, initial_lane: { id: 'test' }
      )
      completed = %i[success error].each_with_index.map do |status, index|
        call = canonical::ToolCall.build(id: 'same', name: 'lookup', arguments: { index: index }, source: :mcp,
                                         status: :running, metadata: { mcp_server_label: 'legion' })
        assembler.provider_round_started
        assembler.server_tool_started(tool_call: call)
        call.with_result(result: "reply-#{index}", status: status).tap { |action| assembler.server_tool_completed(tool_call: action) }
      end
      assembler.finalize(Legion::LLM::Inference::Response.build(request_id: 'mcp', conversation_id: 'thread', tools: completed,
                                                                message: { role: :assistant, content: '' }, stop: { reason: :end_turn }))
      events = MatrixHelper.parse_sse(out.string).map(&:last).compact
      expect(events.select { |item| item[:type] == 'response.output_item.done' }.map { |item| item[:output_index] }).to eq([0, 1])
      expect(events.last.dig(:response, :output)).to match([
                                                             a_hash_including(id: 'same', arguments: '{"index":0}', status: 'completed', output: 'reply-0'),
                                                             a_hash_including(id: 'same', arguments: '{"index":1}', status: 'failed', output: 'reply-1')
                                                           ])
    end
  end
end
