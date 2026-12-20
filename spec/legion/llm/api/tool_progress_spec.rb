# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/api/client_translators/openai_chat'
require 'legion/llm/api/client_translators/openai_responses'
require 'legion/llm/api/stream_assembler'
require 'legion/llm/tools/progress'

RSpec.describe Legion::LLM::API::StreamAssembler, 'server tool progress' do
  let(:out) { +'' }
  let(:emitter) { Legion::LLM::API::ClientTranslators::OpenAIChat.new.events_emitter(out, request_id: 'r', model: 'm') }
  let(:assembler) do
    described_class.new(emitter: emitter, request_id: 'r', model: 'm', initial_lane: { id: 'fixture' },
                        tool_call_buffering: :unbuffered, keep_alive_interval_ms: 10)
  end
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:call) { canonical::ToolCall.build(id: 'c', name: 'inspect', source: :registry, exchange_id: 'ex', metadata: { mcp_server_label: 'legion' }) }
  let(:progress) { canonical::Chunk.tool_progress(request_id: 'r', tool_call_id: call.id, exchange_id: 'ex', delta: "Halfway\n") }

  def events
    out.lines.grep(/\Adata: \{/).map { |line| Legion::JSON.load(line.delete_prefix('data: ')) }
  end

  def response(tools:)
    Legion::LLM::Inference::Response.build(
      request_id: 'r', conversation_id: 'conv', message: { role: :assistant, content: 'Done' },
      tools: tools, stop: { reason: :end_turn }, tokens: { input: 1, output: 2 }, routing: { model: 'm' }
    )
  end

  it 'accepts progress only during the matching server execution, without changing replay text or phase' do
    expect(described_class::ChunkAdapter.normalize(progress).tool_progress).to equal(progress)
    assembler.server_tool_started(tool_call: call.with(source: :client))
    expect { assembler.push(progress) }.to raise_error(ArgumentError, /executing/)
    assembler.server_tool_started(tool_call: call)
    expect { assembler.push(progress.with(request_id: 'foreign')) }.to raise_error(ArgumentError, /request/)
    expect { assembler.push(progress.with(item_id: 'other')) }.to raise_error(ArgumentError, /executing/)
    expect { assembler.push(progress.with(exchange_id: 'other')) }.to raise_error(ArgumentError, /exchange/)
    expect { assembler.push(progress) }.not_to change(assembler, :safe_replay_snapshot)
    assembler.server_tool_completed(tool_call: call.with_result(result: 'done', status: :success))
    expect { assembler.push(progress) }.to raise_error(ArgumentError, /executing/)
    expect(out.scan('Halfway').length).to eq(1)
  end

  it 'isolates interleaved requests and restores the parent after a failing nested call' do
    streams = [[], []]
    requests = %w[first second].map { |id| Legion::LLM::Inference::Request.build(id: id, conversation_id: "conv_#{id}") }
    reporter = Legion::LLM::Tools::Progress
    work = requests.each_with_index.map do |request, index|
      Fiber.new do
        reporter.during(request: request, tool_call: call.with(id: "call_#{index}"), stream: streams[index].method(:push)) do
          reporter.report(message: 'starting')
          Fiber.yield
          expect do
            reporter.during(request: request, tool_call: call, stream: ->(_) { raise IOError, 'nested write failed' }) do
              reporter.report(message: 'nested')
            end
          end.to raise_error(IOError, 'nested write failed')
          reporter.report(message: 'finishing')
        end
        reporter.report(message: 'after scope')
      end
    end
    2.times { work.each(&:resume) }
    streams.each_with_index do |stream, index|
      expect(stream.map(&:delta)).to eq(%w[starting finishing])
      expect(stream.map(&:index)).to eq([0, 1])
      expect(stream.map(&:item_id).uniq).to eq(["call_#{index}"])
      expect(stream.map(&:request_id).uniq).to eq([requests[index].id])
    end
  end

  it 'keeps client indices dense after a server call, status and result' do
    client = canonical::ToolCall.build(id: 'client1', name: 'local', source: :client, arguments: { file: 'one' })
    assembler.provider_round_started(client_tools: [canonical::ToolDefinition.build(name: client.name, source: { type: :client })])
    assembler.server_tool_started(tool_call: call)
    assembler.push(progress)
    completed = call.with_result(result: 'ok', status: :success)
    assembler.server_tool_completed(tool_call: completed)
    assembler.push(canonical::Chunk.tool_call_delta(request_id: 'r', tool_call: client))
    expect(events.last.dig(:choices, 0, :delta, :tool_calls, 0)).to include(index: 0, id: 'client1')
    assembler.finalize(response(tools: [completed, client, client.with(id: 'client2')]))
    fragments = events.flat_map { |event| Array(event.dig(:choices, 0, :delta, :tool_calls)) }
    expect(fragments.map { |fragment| fragment.fetch(:index) }).to eq([0, 0, 1, 1])
    expect(fragments.filter_map { |fragment| fragment[:id] }).to eq(%w[client1 client2])
  end

  it 'rate limits pings independently of how finely a provider fragments its tool arguments' do
    buffered = described_class.new(emitter: emitter, request_id: 'r', model: 'm', initial_lane: { id: 'fixture' },
                                   tool_call_buffering: :buffered, keep_alive_interval_ms: 5000)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond).and_return(0, 1, 4999, 5000)
    4.times { buffered.push(canonical::Chunk.tool_call_delta(request_id: 'r', tool_call: call)) }
    expect(out.scan(': keep-alive').size).to eq(2)
  end

  it 'honors zero keepalive interval without suppressing progress' do
    quiet = described_class.new(emitter: emitter, request_id: 'r', model: 'm', initial_lane: { id: 'fixture' },
                                tool_call_buffering: :buffered, keep_alive_interval_ms: 0)
    expect(Concurrent::TimerTask).not_to receive(:new)
    quiet.push(canonical::Chunk.tool_call_delta(request_id: 'r', tool_call: call))
    quiet.server_tool_started(tool_call: call)
    quiet.with_tool_keep_alive { quiet.push(progress) }
    expect(out).to include('Halfway')
    expect(out).not_to include('keep-alive')
  end

  it 'keeps sending real pings during a blocked dispatch and shuts down even on exception' do
    ping = Queue.new
    timers = []
    allow(Concurrent::TimerTask).to receive(:new).and_wrap_original do |original, **args, &block|
      original.call(**args, &block).tap { |timer| timers << timer }
    end
    allow(emitter).to receive(:on_keep_alive).and_wrap_original do |original|
      original.call
      ping << true
    end
    assembler.server_tool_started(tool_call: call)
    expect do
      assembler.with_tool_keep_alive do
        expect(ping.pop(timeout: 3)).to be(true)
        assembler.push(progress)
        expect(ping.pop(timeout: 3)).to be(true)
        raise 'failed dispatch'
      end
    end.to raise_error('failed dispatch')
    expect(timers).to contain_exactly(have_attributes(running?: false))
    expect(out).to include(": keep-alive\n\n", 'Halfway')
    expect(out).not_to include('server tool result')
  end

  it 'propagates client disconnects out of nested work, even through handlers that ordinarily rescue tool errors' do
    request = Legion::LLM::Inference::Request.build(id: 'r', conversation_id: 'conv')
    assembler.server_tool_started(tool_call: call)
    allow(emitter).to receive(:on_tool_progress).and_raise(Errno::EPIPE)
    expect do
      Legion::LLM::Tools::Progress.during(request: request, tool_call: call, stream: assembler.method(:push), observer: assembler) do
        Legion::LLM::Tools::Progress.report(message: 'First')
      rescue StandardError
        raise 'tool swallowed stream error'
      end
    end.to raise_error(described_class::StreamClosed)
    expect(assembler).to be_closed
    expect(Legion::LLM::Tools::Progress.report(message: 'Late')).to be_nil
    expect(out).not_to include('server tool result')
  end

  context 'with a Responses stream' do
    let(:emitter) { Legion::LLM::API::ClientTranslators::OpenAIResponses.new.events_emitter(out, request_id: 'r', model: 'm') }

    it 'reports one real error after progress, preserving preamble and final text in separate items' do
      assembler.provider_round_started(client_tools: [])
      assembler.push(canonical::Chunk.text_delta(request_id: 'r', delta: 'Checking'))
      fragment = call.with(source: :client, result: 'fake result', error: 'fake error')
      assembler.push(canonical::Chunk.tool_call_delta(request_id: 'r', tool_call: fragment))
      assembler.server_tool_started(tool_call: call)
      assembler.push(progress)
      expect(out).not_to include('fake result', 'fake error', 'function_call', 'response.mcp_call.completed')
      completed = call.with_result(result: 'real error', status: :error)
      assembler.server_tool_completed(tool_call: completed)
      assembler.push(canonical::Chunk.text_delta(request_id: 'r', delta: 'Done'))
      assembler.finalize(response(tools: [completed]))
      expect(events.count { |event| event[:type] == 'response.mcp_call.failed' }).to eq(1)
      output = events.last.dig(:response, :output)
      expect(output.map { |item| item[:type] }).to eq(%w[message mcp_call message message])
      expect(output.filter_map { |item| item.dig(:content, 0, :text) }).to eq(['Checking', progress.delta, 'Done'])
      expect(output.map { |item| item[:id] }.uniq.size).to eq(4)
      expect(output[1]).to include(status: 'failed', error: { type: 'mcp_tool_execution_error', content: 'real error' })
      expect(output[2]).to include(phase: 'commentary')
    end
  end
end
