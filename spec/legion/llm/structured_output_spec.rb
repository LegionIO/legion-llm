# frozen_string_literal: true

require 'spec_helper'
require 'json'

# Stub Legion::JSON if not already defined (legion-json gem not loaded in test)
unless defined?(Legion::JSON)
  module Legion
    module JSON
      class << self
        def load(str)
          ::JSON.parse(str, symbolize_names: true)
        end

        def dump(obj)
          ::JSON.generate(obj)
        end
      end
    end
  end
end

require 'legion/llm/call/structured_output'

# Pipeline-Response shape (message hash + routing hash) returned by Prompt.dispatch.
PipelineResponseStub = Struct.new(:message, :routing, keyword_init: true)

RSpec.describe Legion::LLM::Call::StructuredOutput do
  let(:schema) { { type: 'object', properties: { name: { type: 'string' } } } }
  let(:messages) { [{ role: 'user', content: 'Give me a name' }] }

  def pipeline_response(content:, model:)
    PipelineResponseStub.new(message: { role: 'assistant', content: content }, routing: { model: model })
  end

  describe '.generate' do
    context 'with an inference response' do
      let(:response) do
        Legion::LLM::Inference::Response.build(
          request_id: 'request', conversation_id: 'thread', message: { content: '{"name":"Alice"}' },
          routing: { provider: :vllm, instance: 'fixture', model: 'selected', tier: :direct, model_revision: 'sha256:abc123' },
          stop: { reason: :end_turn, sequence: 'private' }, tokens: { input: 20, output: 12, thinking_tokens: 5, total: 32, cache_read_tokens: 3 }
        )
      end

      let(:metadata) do
        { request_id: 'request', conversation_id: 'thread', stop: { reason: :end_turn },
          tokens: { input: 20, output: 12, thinking: 5, total: 32, cache_read: 3 },
          routing: { provider: :vllm, instance: 'fixture', model: 'selected', model_revision: 'sha256:abc123' } }
      end

      it 'keeps the existing result shape unless the caller requests terminal metadata' do
        expect(Legion::LLM::Inference::Prompt).to receive(:dispatch).twice.with(messages, model: nil, provider: nil, schema: schema).and_return(response)
        original = described_class.generate(messages: messages, schema: schema)
        expect(original).to eq(data: { name: 'Alice' }, valid: true, raw: '{"name":"Alice"}', model: 'selected')
        expect(described_class.generate(messages: messages, schema: schema, include_metadata: true)).to eq(original.merge(metadata: metadata))
      end

      it 'reports truncation even when the partial text parses and exposes none of that text' do
        expect(Legion::LLM::Inference::Prompt).to receive(:dispatch).once.and_return(response.with(stop: { reason: :max_tokens }))
        result = described_class.generate(messages: messages, schema: schema, include_metadata: true)
        expect(result).to eq(data: nil, valid: false, error: 'Structured response did not complete.', metadata: metadata.merge(stop: { reason: :max_tokens }))
      end

      it 'reports only the terminal attempt after a parse retry' do
        Legion::Settings[:llm][:structured_output] = { retry_on_parse_failure: true, max_retries: 1 }
        bad = response.with(request_id: 'first', message: { content: 'bad' })
        expect(Legion::LLM::Inference::Prompt).to receive(:dispatch).twice.and_return(bad, response)
        result = described_class.generate(messages: messages, schema: schema, include_metadata: true)
        expect(result).to include(valid: true, retried: true, metadata: metadata)
      end

      it 'reports the last response when parsing failed and no retry was requested' do
        Legion::Settings[:llm][:structured_output] = { retry_on_parse_failure: false }
        expect(Legion::LLM::Inference::Prompt).to receive(:dispatch).once.and_return(response.with(message: { content: 'bad' }))
        result = described_class.generate(messages: messages, schema: schema, include_metadata: true)
        expect(result).to include(valid: false, data: nil, metadata: metadata)
      end
    end

    it 'routes through Prompt.dispatch (canonical Request/Executor path), never chat_single' do
      json_string = '{"name":"Alice"}'
      expect(Legion::LLM::Inference::Prompt).to receive(:dispatch)
        .with(messages, hash_including(model: 'gpt-4o', schema: schema))
        .and_return(pipeline_response(content: json_string, model: 'gpt-4o'))
      allow(Legion::JSON).to receive(:load).with(json_string).and_return({ name: 'Alice' })

      result = described_class.generate(messages: messages, schema: schema, model: 'gpt-4o')
      expect(result[:valid]).to be true
      expect(result[:data]).to eq({ name: 'Alice' })
    end

    it 'forwards an explicit provider and model to Prompt.dispatch' do
      json_string = '{"name":"Alice"}'
      expect(Legion::LLM::Inference::Prompt).to receive(:dispatch)
        .with(messages, hash_including(model: 'claude-sonnet-4-6', provider: :anthropic, schema: schema))
        .and_return(pipeline_response(content: json_string, model: 'claude-sonnet-4-6'))
      allow(Legion::JSON).to receive(:load).with(json_string).and_return({ name: 'Alice' })

      result = described_class.generate(messages: messages, schema: schema,
                                        model: 'claude-sonnet-4-6', provider: :anthropic)
      expect(result[:valid]).to be true
    end

    it 'does NOT inject a default model/provider when none is supplied (SSOT selects)' do
      json_string = '{"name":"Alice"}'
      expect(Legion::LLM::Inference::Prompt).to receive(:dispatch)
        .with(messages, hash_including(model: nil, provider: nil, schema: schema))
        .and_return(pipeline_response(content: json_string, model: 'router-selected-model'))
      allow(Legion::JSON).to receive(:load).with(json_string).and_return({ name: 'Alice' })

      result = described_class.generate(messages: messages, schema: schema)
      expect(result[:valid]).to be true
      expect(result[:model]).to eq('router-selected-model')
    end

    it 'handles hash-shaped results returned by dispatch' do
      json_string = '{"name":"Alice"}'
      allow(Legion::LLM::Inference::Prompt).to receive(:dispatch)
        .and_return({ content: json_string, model: 'qwen3.6:27b-q4_K_M' })
      allow(Legion::JSON).to receive(:load).with(json_string).and_return({ name: 'Alice' })

      result = described_class.generate(messages: messages, schema: schema, model: 'qwen3.6:27b-q4_K_M')
      expect(result[:valid]).to be true
      expect(result[:data]).to eq({ name: 'Alice' })
      expect(result[:model]).to eq('qwen3.6:27b-q4_K_M')
    end

    it 'strips markdown code fences before parsing JSON' do
      fenced = "```json\n{\"name\":\"Alice\"}\n```"
      allow(Legion::LLM::Inference::Prompt).to receive(:dispatch)
        .and_return(pipeline_response(content: fenced, model: 'qwen3.6'))
      allow(Legion::JSON).to receive(:load).with('{"name":"Alice"}').and_return({ name: 'Alice' })

      result = described_class.generate(messages: messages, schema: schema, model: 'qwen3.6')
      expect(result[:valid]).to be true
      expect(result[:raw]).to eq('{"name":"Alice"}')
      expect(result[:data]).to eq({ name: 'Alice' })
    end

    it 'retries on parse failure by re-requesting through the same path' do
      call_count = 0
      allow(Legion::LLM::Inference::Prompt).to receive(:dispatch) do
        call_count += 1
        if call_count == 1
          pipeline_response(content: 'not json', model: 'gpt-4o')
        else
          pipeline_response(content: '{"name":"Bob"}', model: 'gpt-4o')
        end
      end
      allow(Legion::JSON).to receive(:load).with('not json').and_raise(Legion::JSON::ParseError, 'unexpected token')
      allow(Legion::JSON).to receive(:load).with('{"name":"Bob"}').and_return({ name: 'Bob' })
      Legion::Settings[:llm][:structured_output][:retry_on_parse_failure] = true
      Legion::Settings[:llm][:structured_output][:max_retries] = 2

      result = described_class.generate(messages: messages, schema: schema, model: 'gpt-4o')
      expect(result[:valid]).to be true
      expect(result[:retried]).to be true
    end

    it 'strips markdown code fences from retry responses before parsing JSON' do
      call_count = 0
      allow(Legion::LLM::Inference::Prompt).to receive(:dispatch) do
        call_count += 1
        if call_count == 1
          pipeline_response(content: 'not json', model: 'gpt-4o')
        else
          pipeline_response(content: "```\n{\"name\":\"Bob\"}\n```", model: 'gpt-4o')
        end
      end
      allow(Legion::JSON).to receive(:load).with('not json').and_raise(Legion::JSON::ParseError, 'unexpected token')
      allow(Legion::JSON).to receive(:load).with('{"name":"Bob"}').and_return({ name: 'Bob' })
      Legion::Settings[:llm][:structured_output][:retry_on_parse_failure] = true
      Legion::Settings[:llm][:structured_output][:max_retries] = 2

      result = described_class.generate(messages: messages, schema: schema, model: 'gpt-4o')
      expect(result[:valid]).to be true
      expect(result[:raw]).to eq('{"name":"Bob"}')
      expect(result[:retried]).to be true
    end

    it 'returns error when retries exhausted' do
      allow(Legion::LLM::Inference::Prompt).to receive(:dispatch)
        .and_return(pipeline_response(content: 'bad', model: 'gpt-4o'))
      allow(Legion::JSON).to receive(:load).and_raise(Legion::JSON::ParseError, 'unexpected token')
      Legion::Settings[:llm][:structured_output] = { retry_on_parse_failure: false }

      result = described_class.generate(messages: messages, schema: schema, model: 'gpt-4o')
      expect(result[:valid]).to be false
      expect(result[:error]).to include('JSON parse failed')
    end
  end
end
