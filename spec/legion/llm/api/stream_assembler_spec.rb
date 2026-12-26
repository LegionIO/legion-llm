# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/api/client_translators/openai_responses'
require 'legion/llm/api/client_translators/anthropic_messages'
require 'legion/llm/api/stream_assembler'

RSpec.describe Legion::LLM::API::StreamAssembler do
  def parse_sse_events(body)
    body.split("\n\n").filter_map do |event|
      data_line = event.lines.find { |line| line.start_with?('data: ') }
      next unless data_line

      Legion::JSON.load(data_line.delete_prefix('data: ').strip)
    end
  end

  describe '#reply_rendered?' do
    subject(:assembler) do
      described_class.new(emitter: emitter, request_id: 'reply', model: 'test-model', initial_lane: { id: 'test:pending' })
    end

    let(:wire) { +'' }
    let(:emitter) do
      Legion::LLM::API::ClientTranslators::OpenAIResponses.new.events_emitter(wire, request_id: 'reply', model: 'test-model')
    end
    let(:result) do
      Legion::LLM::Inference::Response.build(
        request_id: 'request', conversation_id: 'conversation', message: { role: :assistant, content: 'Answer' },
        stop: { reason: :end_turn }, routing: { model: 'test-model' }
      )
    end
    let(:delta) { Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: 'Answer', request_id: 'reply') }

    def text_chunk(value)
      Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: value, request_id: 'reply')
    end

    def terminal_chunk(reason = :end_turn)
      Legion::Extensions::Llm::Canonical::Chunk.done(request_id: 'reply', stop_reason: reason)
    end

    def text_deltas
      parse_sse_events(wire).filter_map { |event| event[:delta] if event[:type] == 'response.output_text.delta' }
    end

    def finish_tool(narration: nil, **)
      tool = Legion::Extensions::Llm::Canonical::ToolCall.build(
        id: 'call_read', name: 'fixture_read', arguments: {}, source: :mcp, status: :success,
        result: 'read', metadata: { mcp_server_label: 'local' }
      )
      assembler.push(text_chunk(narration)) if narration
      assembler.push(terminal_chunk(:tool_use))
      assembler.server_tool_completed(tool_call: tool)
      assembler.provider_round_started
      tool
    end

    it 'renders a batched answer after a completed server tool without duplicating narration' do
      tool = finish_tool(narration: 'Checking. ')
      assembler.push(terminal_chunk)
      assembler.finalize(result.with(tools: [tool]))
      expect(text_deltas).to eq(['Checking. ', 'Answer'])
      expect(parse_sse_events(wire).count { |event| event[:type] == 'response.completed' }).to eq(1)
      expect(assembler.reply_rendered?).to be(true)
    end

    it 'emits only the missing UTF-8 suffix and preserves its whitespace' do
      finish_tool
      assembler.push(text_chunk('Résumé'))
      assembler.push(terminal_chunk(:stop_sequence))
      assembler.finalize(result.with(message: { role: :assistant, content: "Résumé ✓\n" }, stop: { reason: :stop_sequence }))
      expect(text_deltas).to eq(['Résumé', " ✓\n"])
      expect(assembler.reply_rendered?).to be(true)
    end

    it 'never appends divergent final content or credits a partial answer' do
      finish_tool
      assembler.push(text_chunk('A different answer'))
      assembler.push(terminal_chunk)
      assembler.finalize(result)
      expect(text_deltas).to eq(['A different answer'])
      expect(assembler.reply_rendered?).to be(false)
    end

    it 'requires a matching terminal before appending a suffix' do
      finish_tool
      assembler.push(text_chunk('Ans'))
      assembler.finalize(result)
      expect(text_deltas).to eq(['Ans'])
      expect(assembler.reply_rendered?).to be(false)
    end

    it 'never appends or credits an unstreamed suffix on the first round' do
      assembler.push(text_chunk('Ans'))
      assembler.push(terminal_chunk)
      assembler.finalize(result)
      expect(text_deltas).to eq(['Ans'])
      expect(assembler.reply_rendered?).to be(false)
    end

    it 'withholds delivery if writing a verified suffix fails' do
      finish_tool
      assembler.push(text_chunk('Ans'))
      assembler.push(terminal_chunk)
      allow(wire).to receive(:<<).and_raise(Errno::EPIPE)
      assembler.finalize(result)
      expect(wire).to have_received(:<<).once
      expect(assembler).to be_closed
      expect(assembler.reply_rendered?).to be(false)
    end

    %i[content_filter max_tokens error].each do |reason|
      it "discards batched content after an interrupted tool follow-up, reason=#{reason}" do
        finish_tool
        assembler.push(terminal_chunk(reason))
        assembler.finalize(result)
        expect(text_deltas).to be_empty
        expect(assembler.reply_rendered?).to be(false)
      end
    end

    it 'does not reconcile a pending client handoff as a finished answer' do
      call = Legion::Extensions::Llm::Canonical::ToolCall.build(id: 'call_local', name: 'local_task', arguments: {}, source: :client, status: :pending)
      assembler.push(text_chunk('Ans'))
      assembler.push(terminal_chunk)
      assembler.finalize(result.with(tools: [call]))
      expect(text_deltas).to eq(['Ans'])
      expect(assembler.reply_rendered?).to be(false)
    end

    it 'requires text in the last provider round, not earlier narration' do
      assembler.push(delta)
      assembler.provider_round_started
      assembler.finalize(result)
      expect(assembler.reply_rendered?).to be(false)
    end

    it 'recognizes the new answer following a completed tool round only after the last write' do
      assembler.push(Legion::Extensions::Llm::Canonical::Chunk.done(request_id: 'reply', stop_reason: :tool_use))
      assembler.provider_round_started
      assembler.push(delta)
      expect(assembler.reply_rendered?).to be(false)
      assembler.finalize(result)
      expect(assembler.reply_rendered?).to be(true)
    end

    it 'renders a single sanitized error if the provider returns a successful envelope after an error chunk' do
      assembler.push(delta)
      assembler.push(Legion::Extensions::Llm::Canonical::Chunk.error_chunk(request_id: 'reply', error: { message: 'internal detail' }))
      assembler.push(delta)
      2.times { assembler.finalize(result) }
      events = parse_sse_events(wire)
      expect(events.count { |event| event[:type] == 'error' }).to eq(1)
      expect(events.last[:type]).to eq('error')
      expect(events.count { |event| event[:type] == 'response.output_text.delta' }).to eq(1)
      expect(wire).not_to include('internal detail')
      expect(wire).not_to include('response.completed')
      expect(assembler.reply_rendered?).to be(false)
    end

    it 'lets a replacement provider complete the stream after the first one signals an error' do
      assembler.push(Legion::Extensions::Llm::Canonical::Chunk.error_chunk(request_id: 'reply', error: { message: 'internal detail' }))
      assembler.provider_failover_pending!(from: { id: 'first' })
      assembler.begin_dispatch_on(lane: { id: 'replacement' })
      assembler.provider_round_started
      assembler.push(delta)
      assembler.push(Legion::Extensions::Llm::Canonical::Chunk.done(request_id: 'reply', stop_reason: :end_turn))
      assembler.finalize(result)
      types = parse_sse_events(wire).map { |event| event[:type] }
      expect(types.count('response.completed')).to eq(1)
      expect(types).not_to include('error')
      expect(assembler.reply_rendered?).to be(true)
    end

    it 'rejects a truncated terminal event even when the final envelope claims completion' do
      assembler.push(delta)
      assembler.push(Legion::Extensions::Llm::Canonical::Chunk.done(request_id: 'reply', stop_reason: :max_tokens))
      assembler.finalize(result)
      expect(assembler.reply_rendered?).to be(false)
    end

    it 'stops the current chunk after a broken pipe on the first event' do
      allow(wire).to receive(:<<).and_raise(Errno::EPIPE)
      assembler.push(delta)
      assembler.finalize(result)
      expect(wire).to have_received(:<<).once
      expect(assembler).to be_closed
      expect(assembler.reply_rendered?).to be(false)
    end

    it 'rejects an aborted terminal write' do
      assembler.push(delta)
      allow(wire).to receive(:<<).and_raise(Errno::EPIPE)
      assembler.finalize(result)
      expect(assembler.closed?).to be(true)
      expect(assembler.reply_rendered?).to be(false)
    end
  end

  # Regression: a streamed thinking_delta chunk must surface its thinking
  # TEXT on the wire — never a Ruby `#<...Thinking:0x...>` inspect string.
  # (Claude-Code /v1/messages leak.)
  # G3/L2: the stream carries Canonical::Chunk only — the legacy
  # Struct(content:, thinking:) chunk shape is gone (R15); the thinking text
  # rides the canonical thinking_delta's .delta member.
  it 'surfaces thinking_delta text on the wire without an inspect leak' do
    out = +''
    emitter = Legion::LLM::API::ClientTranslators::AnthropicMessages.new.events_emitter(
      out, request_id: 'msg_test', model: 'gemma-4-31b-it'
    )
    assembler = described_class.new(
      emitter: emitter, request_id: 'msg_test', model: 'gemma-4-31b-it', emit_thinking_blocks: true,
      initial_lane: { id: 'test:pending' }
    )

    chunk = Legion::Extensions::Llm::Canonical::Chunk.thinking_delta(
      delta: 'the model reasoning', request_id: 'msg_test', signature: 'sig_think'
    )

    assembler.push(chunk)

    expect(out).to include('the model reasoning')
    expect(out).not_to include('Canonical::Thinking')
    expect(out).not_to include(':0x')
  end

  # Regression: a canonical text_delta chunk whose delta arrives as a
  # ContentBlock (or array of them) — the post-tool-call final message shape —
  # must surface its TEXT, never `[#<data ...ContentBlock...>]`. (Codex
  # /v1/responses leak, image #51.)
  it 'unwraps a ContentBlock-array text_delta on the streamed wire' do
    out = +''
    emitter = Legion::LLM::API::ClientTranslators::OpenAIResponses.new.events_emitter(
      out, request_id: 'resp_test', model: 'gemma-4-31b-it'
    )
    assembler = described_class.new(emitter: emitter, request_id: 'resp_test', model: 'gemma-4-31b-it',
                                    initial_lane: { id: 'test:pending' })

    block = Legion::Extensions::Llm::Canonical::ContentBlock.text('4215 files in LegionIO')
    chunk = Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: [block], request_id: 'resp_test')
    assembler.push(chunk)

    expect(out).to include('4215 files in LegionIO')
    expect(out).not_to include('ContentBlock')
    expect(out).not_to include(':0x')
  end

  it 'unwraps canonical content blocks when emitting fallback Responses text' do
    out = +''
    emitter = Legion::LLM::API::ClientTranslators::OpenAIResponses.new.events_emitter(
      out,
      request_id: 'resp_test',
      model:      'gemma-4-31b-it'
    )
    assembler = described_class.new(
      emitter:      emitter,
      request_id:   'resp_test',
      model:        'gemma-4-31b-it',
      initial_lane: { id: 'test:pending' }
    )
    response = ::Struct.new(:message, :tools, :stop, :tokens, :routing, keyword_init: true).new(
      message: {
        role:    :assistant,
        content: [
          Legion::Extensions::Llm::Canonical::ContentBlock.text('stream fallback answer')
        ]
      },
      tools:   [],
      stop:    { reason: :end_turn },
      tokens:  { input_tokens: 3, output_tokens: 4 },
      routing: { model: 'gemma-4-31b-it' }
    )

    assembler.finalize(response)

    text_events = parse_sse_events(out).select { |payload| payload[:type] == 'response.output_text.delta' }
    expect(text_events.map { |payload| payload[:delta] }.join).to eq('stream fallback answer')
    expect(out).not_to include('Legion::Extensions::Llm::Canonical::ContentBlock')
  end
end
