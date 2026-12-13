# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inventory::Discovery, :ssot_v3 do
  # Model discovery reads catalog facts; embedding readiness is covered through
  # Call::Embeddings and the public LLM facade in embeddings_spec.

  describe '.model_available?' do
    before do
      activate(provider_family: 'vllm', instance_id: 'apollo',
               drafts: [offering_draft(model: 'gemma-4-31b-it', supported: %i[chat])])
    end

    it 'reads from the registry lanes' do
      expect(described_class.model_available?('gemma-4-31b-it', provider: :vllm)).to be(true)
      expect(described_class.model_available?('gemma-4-31b-it', provider: :vllm, instance: :apollo)).to be(true)
      expect(described_class.model_available?('gemma-4-31b-it', provider: :vllm, instance: :other)).to be(false)
      expect(described_class.model_available?('missing-model', provider: :vllm)).to be(false)
    end

    it 'matches tagged variants by prefix' do
      activate(provider_family: 'ollama', instance_id: 'local',
               drafts: [offering_draft(model: 'llama3:8b', supported: %i[chat])])

      expect(described_class.model_available?('llama3', provider: :ollama)).to be(true)
      expect(described_class.model_available?('llama3:8b', provider: :ollama)).to be(true)
      expect(described_class.model_available?('llama3:70b', provider: :ollama)).to be(false)
    end
  end

  it 'model_size always returns nil after P3 (size_bytes not stored on lanes)' do
    expect(described_class.model_size('any-model', provider: :vllm)).to be_nil
  end
end
