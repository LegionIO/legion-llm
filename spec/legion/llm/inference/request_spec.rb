# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::Request do
  describe '.build' do
    it 'normalizes native thinking input once without inventing its missing intent axis' do
      request = described_class.build(thinking: { budget: 1024 })

      expect(request.thinking).to be_a(Legion::Extensions::Llm::Canonical::Thinking::Config)
      expect(request.thinking.enabled?).to be(true)
      expect(request.thinking.budget).to eq(1024)
      expect(request.thinking.effort).to be_nil
    end

    it 'rejects noncanonical thinking input at ingress' do
      expect { described_class.build(thinking: 'high') }.to raise_error(ArgumentError, /thinking/)
    end

    it 'creates a request with defaults' do
      req = described_class.build(messages: [{ role: :user, content: 'hello' }])
      expect(req.id).to start_with('req_')
      expect(req.schema_version).to eq('1.0.0')
      # 0.8.0: inbound messages are canonicalized to Canonical::Message at the entry.
      expect(req.messages).to all(be_a(Legion::Extensions::Llm::Canonical::Message))
      expect(req.messages.first.role).to eq(:user)
      expect(req.messages.first.content).to eq('hello')
      expect(req.routing).to eq({ provider: nil, model: nil })
      expect(req.history_mode).to eq(:replay)
      expect(req.tokens).to eq({ max: 64_000 })
      expect(req.priority).to eq(:normal)
      expect(req.stream).to eq(false)
      expect(req.caller).to be_nil
      expect(req.enrichments).to eq({})
      expect(req.predictions).to eq({})
      expect(req.frozen?).to eq(true)
    end

    it 'validates and stores explicit history modes outside provider extras' do
      request = described_class.build(history_mode: 'delta', extra: { temperature: 0.2 })

      expect(request.history_mode).to eq(:delta)
      expect(request.extra).to eq(temperature: 0.2)
    end

    it 'rejects unsupported history modes before provider dispatch' do
      expect { described_class.build(history_mode: :unknown) }.to raise_error(
        ArgumentError, /history_mode must be :delta or :replay/
      )
    end

    it 'accepts all schema fields' do
      req = described_class.build(
        messages:       [{ role: :user, content: 'test' }],
        system:         'You are helpful.',
        routing:        { provider: :claude, model: 'claude-opus-4-6' },
        tokens:         { max: 8192 },
        caller:         { requested_by: { identity: 'user:matt', type: :user, credential: :session } },
        classification: { level: :internal, contains_pii: false, contains_phi: false },
        priority:       :high,
        stream:         true
      )
      expect(req.system).to eq('You are helpful.')
      expect(req.routing[:provider]).to eq(:claude)
      expect(req.tokens[:max]).to eq(8192)
      expect(req.caller[:requested_by][:identity]).to eq('user:matt')
      expect(req.priority).to eq(:high)
      expect(req.stream).to eq(true)
    end

    it 'generates unique IDs' do
      req1 = described_class.build(messages: [])
      req2 = described_class.build(messages: [])
      expect(req1.id).not_to eq(req2.id)
    end

    it 'normalizes the LegionIO placeholder model into automatic routing when no routing preference is present' do
      req = described_class.build(
        messages: [{ role: :user, content: 'hello' }],
        routing:  { model: 'LegionIO' }
      )

      expect(req.routing).to eq({ model: nil })
      expect(req.extra[:intent]).to include(operation: :chat)
      expect(req.extra[:auto_route]).to be(true)
      expect(req.extra[:requested_model_alias]).to eq('legionio')
    end

    it 'ignores the LegionIO placeholder model without erasing routing preferences' do
      req = described_class.build(
        messages: [{ role: :user, content: 'hello' }],
        routing:  { provider: 'anthropic', instance: 'apollo', model: 'LegionIO' },
        extra:    { tier: 'frontier' }
      )

      expect(req.routing).to eq({ provider: 'anthropic', instance: 'apollo', model: nil })
      expect(req.extra[:tier]).to eq('frontier')
      expect(req.extra[:intent]).to be_nil
      expect(req.extra[:auto_route]).to be_nil
      expect(req.extra[:requested_model_alias]).to eq('legionio')
    end

    it 'treats auto as an automatic routing alias' do
      req = described_class.build(
        messages: [{ role: :user, content: 'hello' }],
        routing:  { model: 'auto' }
      )

      expect(req.routing).to eq({ model: nil })
      expect(req.extra[:auto_route]).to be(true)
      expect(req.extra[:requested_model_alias]).to eq('legionio')
    end

    it 'honors overridden auto model aliases from the canonical [:llm][:router] settings' do
      # SSOT v4: ingress normalization reads auto_routing_model_aliases from the
      # SAME [:llm][:router] home the Router/Filter read — not the legacy
      # [:llm][:routing] tree. A custom alias configured there is recognized here.
      Legion::Settings[:llm][:router][:auto_routing_model_aliases] = %w[legionio autobot]
      Legion::Settings[:llm][:router][:auto_routing_model_alias_metadata] = {}
      req = described_class.build(
        messages: [{ role: :user, content: 'hello' }],
        routing:  { model: 'autobot' }
      )

      expect(req.routing).to eq({ model: nil })
      expect(req.extra[:auto_route]).to be(true)
      expect(req.extra[:requested_model_alias]).to eq('legionio')
    end
  end

  describe '.from_chat_args' do
    it 'builds request from legacy chat() kwargs' do
      req = described_class.from_chat_args(
        message:  'hello',
        model:    'claude-opus-4-6',
        provider: :anthropic,
        intent:   { privacy: :strict }
      )
      expect(req.messages.last.content).to eq('hello')
      expect(req.routing[:model]).to eq('claude-opus-4-6')
      expect(req.routing[:provider]).to eq(:anthropic)
      expect(req.extra[:intent]).to eq({ privacy: :strict })
    end
    it 'carries history_mode through public Ruby chat kwargs' do
      req = described_class.from_chat_args(message: 'hello', history_mode: :delta)

      expect(req.history_mode).to eq(:delta)
      expect(req.extra).not_to have_key(:history_mode)
    end

    it 'uses request_id as the pipeline request id' do
      req = described_class.from_chat_args(
        message:    'hello',
        request_id: 'req_api_123'
      )

      expect(req.id).to eq('req_api_123')
      expect(req.extra).not_to have_key(:request_id)
    end

    it 'maps flat generation and routing controls into the canonical request' do
      request = described_class.from_chat_args(
        message: 'hello', max_tokens: 65_536, provider: :vllm, instance: 'helios-0001', maximum_attempts: 2
      )

      expect(request.tokens).to include(max: 65_536)
      expect(request.routing).to include(provider: :vllm, instance: 'helios-0001', maximum_attempts: 2)
      expect(request.trusted_constraints.provider).to eq('vllm')
      expect(request.trusted_constraints.instance_id).to eq('helios-0001')
      expect(request.trusted_constraints.maximum_attempts).to eq(2)
    end
  end

  %i[build from_chat_args].each do |entrypoint|
    describe ".#{entrypoint} output limits" do
      before { Legion::Settings[:llm][:max_output_tokens] = 12_345 }

      [{}, { tokens: nil }, { tokens: {} }, { tokens: { max: nil } }].each do |input|
        it "resolves an omitted limit from settings for #{input.inspect}" do
          request = described_class.public_send(entrypoint, **input)
          expect(request.tokens).to eq(max: 12_345)
          Legion::Settings[:llm][:max_output_tokens] = 23_456
          expect(request.tokens).to eq(max: 12_345)
        end
      end

      it 'preserves an explicit limit and other token constraints without mutating the caller' do
        tokens = { max: 32_768, budget: 50_000 }.freeze
        request = described_class.public_send(entrypoint, tokens: tokens)

        expect(request.tokens).to eq(tokens)
      end

      it 'fills only the missing limit and retains the other token constraints' do
        tokens = { budget: 50_000 }.freeze
        request = described_class.public_send(entrypoint, tokens: tokens)

        expect(request.tokens).to eq(max: 12_345, budget: 50_000)
        expect(tokens).to eq(budget: 50_000)
      end
    end
  end

  describe '.default_auto_routing_intent' do
    # Regression (C15): a stale default_intent[:capability] (the pre-rename shipped
    # default) must be tolerated on the daemon auto-routing path, not raise on every call.
    it 'tolerates a legacy capability: key in settings default_intent' do
      Legion::Settings.set_prop(:llm, Legion::Settings[:llm].merge(
                                        routing: { default_intent: { privacy: 'normal', capability: 'moderate' } }
                                      ))

      intent = nil
      expect { intent = described_class.default_auto_routing_intent }.not_to raise_error
      expect(intent).to include(operation: :chat, effort: :moderate)
    end
  end
end
