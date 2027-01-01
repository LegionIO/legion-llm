# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::Steps::TokenBudget do
  let(:executor_class) do
    Class.new do
      include Legion::LLM::Inference::Steps::TokenBudget

      attr_accessor :enrichments, :warnings

      def initialize(request)
        @request     = request
        @enrichments = {}
        @warnings    = []
      end
    end
  end

  def build_executor(messages: [{ role: :user, content: 'hello world' }], system: nil, extra: {}, routing: {})
    request = Legion::LLM::Inference::Request.build(
      messages: messages,
      system:   system,
      extra:    extra,
      routing:  routing
    )
    executor_class.new(request)
  end

  before(:each) do
    Legion::LLM::Metering::Tokens.reset!
    Legion::Settings[:llm][:budget] = Legion::LLM::Settings.budget_defaults
  end

  describe '#step_token_budget' do
    context 'when no limits are configured' do
      it 'passes through without raising' do
        ex = build_executor
        expect { ex.step_token_budget }.not_to raise_error
        expect(ex.warnings).to be_empty
      end
    end

    context 'when max_input_tokens is set in request.extra' do
      it 'passes when estimated input is within the cap' do
        # "hello world" = 11 chars => ~2 estimated tokens (chars / 4)
        ex = build_executor(
          messages: [{ role: :user, content: 'hello world' }],
          extra:    { max_input_tokens: 100 }
        )
        expect { ex.step_token_budget }.not_to raise_error
      end

      it 'raises TokenBudgetExceeded when estimated input exceeds the cap' do
        long_message = 'a' * 400 # 400 chars => 100 estimated tokens
        ex = build_executor(
          messages: [{ role: :user, content: long_message }],
          extra:    { max_input_tokens: 50 }
        )
        expect { ex.step_token_budget }.to raise_error(Legion::LLM::TokenBudgetExceeded, /max_input_tokens/)
      end
    end

    context 'when session_max_tokens is configured' do
      before do
        Legion::Settings[:llm][:budget] = { session_max_tokens: 500 }
      end

      it 'passes when session is under the limit' do
        Legion::LLM::Metering::Tokens.record(input_tokens: 100, output_tokens: 100)
        ex = build_executor
        expect { ex.step_token_budget }.not_to raise_error
      end

      it 'raises TokenBudgetExceeded when session has exceeded the limit' do
        Legion::LLM::Metering::Tokens.record(input_tokens: 300, output_tokens: 250)
        ex = build_executor
        expect { ex.step_token_budget }.to raise_error(Legion::LLM::TokenBudgetExceeded, /session token budget exceeded/)
      end

      it 'bypasses only the session gate for an explicitly exempt local instance' do
        Legion::Settings[:llm][:budget] = {
          session_max_tokens:       500,
          session_exempt_instances: [{ provider: 'vllm', instance_id: 'helios-0001' }]
        }
        Legion::LLM::Metering::Tokens.record(input_tokens: 300, output_tokens: 250)
        ex = build_executor(routing: { provider: :vllm, instance: 'helios-0001' })

        expect { ex.step_token_budget }.not_to raise_error
      end
    end

    context 'when an unexpected error occurs in the step' do
      it 'appends a warning instead of propagating the error' do
        allow(Legion::LLM::Metering::Tokens).to receive(:session_exceeded?).and_raise(RuntimeError, 'unexpected')
        ex = build_executor
        expect { ex.step_token_budget }.not_to raise_error
        expect(ex.warnings).not_to be_empty
        expect(ex.warnings.first[:type]).to eq(:token_budget_check_failed)
      end
    end

    context 'with system prompt contributing to input estimate' do
      it 'includes system prompt characters in the input estimate' do
        system_str = 'a' * 400 # 400 chars => ~100 tokens
        ex = build_executor(
          messages: [{ role: :user, content: 'hi' }],
          system:   system_str,
          extra:    { max_input_tokens: 50 }
        )
        expect { ex.step_token_budget }.to raise_error(Legion::LLM::TokenBudgetExceeded)
      end
    end

    context 'with pending enrichments contributing to input estimate' do
      it 'includes conversation history and RAG context in the input estimate' do
        ex = build_executor(
          messages: [{ role: :user, content: 'hi' }],
          extra:    { max_input_tokens: 50 }
        )
        ex.enrichments['context:conversation_history'] = [
          { role: :user, content: 'older context ' * 80 }
        ]
        ex.enrichments['rag:context_retrieval'] = {
          data: { entries: [{ content_type: 'fact', content: 'retrieved context ' * 80 }] }
        }

        expect { ex.step_token_budget }.to raise_error(Legion::LLM::TokenBudgetExceeded)
      end
    end
  end
end
