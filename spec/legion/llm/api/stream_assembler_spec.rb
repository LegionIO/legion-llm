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

    it 'rejects a truncated terminal event even when the final envelope claims completion' do
      assembler.push(delta)
      assembler.push(Legion::Extensions::Llm::Canonical::Chunk.done(request_id: 'reply', stop_reason: :max_tokens))
      assembler.finalize(result)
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
