# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::EnrichmentInjector do
  describe '.gaia_projection' do
    it 'retains only nonblank selected items in the matching conversation and omits sources of a missing prompt' do
      selected = {
        adjustment_ids: %w[context other blank blocked system],
        adjustments: [{ adjustment_id: 'context', field: 'context' },
                      { adjustment_id: 'other', field: 'context', conversation_id: 'elsewhere' },
                      { adjustment_id: 'blank', field: 'context' },
                      { adjustment_id: 'blocked', field: 'context', identity: 'other' },
                      { adjustment_id: 'system', field: :system_prompt }],
        sources: [{ field: :system_prompt, type: :trace, source_id: 'source' }], trace_ids: ['source']
      }
      advisory = { advisory_id: 'a', selected: selected, system_prompt: ' ',
                   partner_context_items: [{ id: 'context', text: 'The task is a review.' },
                                           { id: 'blocked', text: 'Wrong person.' },
                                           { id: 'other', text: 'Wrong conversation.' },
                                           { id: 'blank', text: ' ' }, nil] }
      result = described_class.gaia_projection(advisory: advisory, identity: 'person-a', conversation_id: 'chat-1')
      expect(result).to include(adjustment_ids: ['context'], trace_ids: [], behavioral_synapse_ids: [])
      expect(result[:content]).to include('The task is a review.')
      expect(result[:content]).not_to include('Wrong')
    end

    it 'ignores malformed or unselected fields without treating their text as an instruction' do
      advice = { advisory_id: 'a', selected: { adjustments: [nil, 'bad'], adjustment_ids: [] }, system_prompt: 'private' }
      expect(described_class.gaia_projection(advisory: advice, identity: 'person-a', conversation_id: 'chat-1')).to be_nil
    end

    it 'separates the standing profile, scoped turn notes and their attribution before rendering' do
      selected = {
        context_key: 'project', adjustment_ids: %w[profile note preference stale wrong],
        adjustments: [{ adjustment_id: 'profile', field: 'system_prompt', lifetime: :profile },
                      { adjustment_id: 'note', field: 'context', lifetime: 'turn' },
                      { adjustment_id: 'preference', field: 'partner_priority', lifetime: :turn },
                      { adjustment_id: 'stale', field: 'context', lifetime: :turn, scope: 'other' },
                      { adjustment_id: 'wrong', field: 'context', lifetime: :unsupported }]
      }
      advisory = {
        advisory_id: 'advice', selected: selected, system_prompt: 'General profile.',
        partner_directives: [{ id: 'preference', text: 'Try the previous reader.' }],
        partner_context_items: [{ id: 'note', text: 'A new field was added.' }, { id: 'stale', text: 'Old task.' }, { id: 'wrong', text: 'Unsafe assumption.' }]
      }
      result = described_class.gaia_projection(advisory: advisory, identity: 'owner', conversation_id: 'thread', context_key: 'project')
      expect(result[:content]).to eq('General profile.')
      expect(result[:turn_block]).to be_a(Legion::Extensions::Llm::Canonical::ContentBlock)
      expect(result[:turn_block].text).to include('GAIA', 'this user turn only', 'Try the previous reader.', 'A new field was added.')
      expect(result[:turn_block].text).not_to include('General profile.', 'Old task.', 'Unsafe assumption.')
      expect(result[:replay_block]).to eq(result[:turn_block])
      expect(result[:turn_adjustment_ids]).to eq(%w[preference note])
      expect(result[:adjustment_ids]).to eq(%w[profile preference note])

      selected[:adjustments][1][:replayable] = false
      result = described_class.gaia_projection(advisory: advisory, identity: 'owner', conversation_id: 'thread', context_key: 'project')
      expect(result[:turn_block].text).to include('A new field was added.')
      expect(result[:replay_block].text).not_to include('A new field was added.')
      expect(result[:turn_adjustment_ids]).to eq(['preference'])
      expect(result[:adjustment_ids]).to eq(%w[profile preference note])
    end

    it 'credits an active trace only for its exact rendered, selected context item and excludes it from history' do
      item = { adjustment_id: 'note', trace_id: 'shown', source: :mind, field: 'context', kind: 'trace', scope: 'project', lifetime: :turn, replayable: false }
      source = { type: :trace, source_id: 'shown', source: :memory, field: :context, adjustment_id: 'note' }
      selected = {
        context_key: 'project', adjustment_ids: %w[note blank fact],
        adjustments: [item, item.merge(adjustment_id: 'blank', trace_id: 'unused'),
                      { adjustment_id: 'fact', source: :mind, field: 'context', kind: 'fact', scope: 'project', lifetime: :turn }],
        sources: [source, source.dup, source.merge(source_id: 'other'), source.merge(source_id: 'unused', adjustment_id: 'blank')],
        trace_ids: %w[shown unused other]
      }
      advisory = { advisory_id: 'advice', selected: selected,
                   partner_context_items: [{ id: 'note', kind: 'trace', text: 'An older reader accepted the field.' },
                                           { id: 'blank', kind: 'trace', text: ' ' }, { id: 'fact', kind: 'fact', text: 'Version two is current.' }] }
      result = described_class.gaia_projection(advisory: advisory, identity: 'owner', conversation_id: 'thread', context_key: 'project')
      expect(result[:trace_ids]).to eq(['shown'])
      expect(result[:adjustment_ids]).to eq(%w[note fact])
      expect(result[:turn_block].text).to include('An older reader accepted the field.')
      expect(result[:replay_block].text).not_to include('An older reader accepted the field.')
      expect(result[:turn_adjustment_ids]).to eq(['fact'])
      selected[:trace_ids] = %w[unused other]
      expect(described_class.gaia_projection(advisory: advisory, identity: 'owner', conversation_id: 'thread', context_key: 'project')[:trace_ids]).to be_empty
    end

    context 'with a reviewed learning question' do
      let(:scope) { { identity: 'owner', conversation_id: 'chat-1', context_key: 'project' } }
      let(:line) { '¿Cuándo sería útil revisar el inventario?' }
      let(:item) { { id: 'q', kind: 'clarification', text: line } }
      let(:selection) do
        { adjustment_id: 'q', field: 'context', scope: 'project', source: :mind, kind: 'clarification',
          decision: 'hypothesis', inquiry_digest: 'digest' }
      end
      let(:advice) do
        { advisory_id: 'turn', selected: { context_key: 'project', adjustment_ids: ['q'], adjustments: [selection] },
          partner_context_items: [item] }
      end

      before do
        stub_const('Legion::Gaia', Module.new)
        stub_const('Legion::Gaia::VisibleGrowth::PROMPTS', { 'clarification' => ['Generic question?'] })
      end

      it 'requires the exact question on the owner’s current advisory before offering the line' do
        journal = stub_const('Legion::Gaia::ResponseAttribution', Module.new)
        expect(journal).to receive(:inquiry_selected?).once.with(**scope, advisory_id: 'turn', selection: selection, text: line).and_return(true)
        result = described_class.gaia_projection(advisory: advice, plain_text: true, **scope)
        expect(result[:visible_prompt]).to eq(id: 'q', text: line)
        expect(result[:content].lines.last).to eq(line)
        expect(result[:adjustment_ids]).to be_empty
        expect(described_class.gaia_projection(advisory: advice, **scope)).to be_nil
      end

      it 'leaves an approved question out of the replayable turn context and its evidence IDs' do
        selection[:lifetime] = :turn
        advice[:selected][:adjustments] << { adjustment_id: 'topic', field: :context, lifetime: :turn, scope: 'project' }
        advice[:selected][:adjustment_ids] << 'topic'
        advice[:partner_context_items] << { id: 'topic', text: 'This is an inventory review.' }
        journal = stub_const('Legion::Gaia::ResponseAttribution', Module.new)
        allow(journal).to receive(:inquiry_selected?).and_return(true)
        result = described_class.gaia_projection(advisory: advice, plain_text: true, **scope)
        expect(result[:content]).to be_nil
        expect(result[:turn_block].text).to include('This is an inventory review.', line)
        expect(result[:replay_block].text).to include('This is an inventory review.')
        expect(result[:replay_block].text).not_to include(line, 'exact sentence')
        expect(result[:turn_adjustment_ids]).to eq(['topic'])
        expect(result[:adjustment_ids]).to eq(['topic'])
      end

      it 'does not accept text from an older host, a stale proposal or an ordinary context item' do
        expect(described_class.gaia_projection(advisory: advice, plain_text: true, **scope)).to be_nil
        journal = stub_const('Legion::Gaia::ResponseAttribution', Module.new)
        expect(journal).to receive(:inquiry_selected?).once.and_return(false)
        expect(described_class.gaia_projection(advisory: advice, plain_text: true, **scope)).to be_nil
        selection.delete(:inquiry_digest)
        expect(described_class.gaia_projection(advisory: advice, plain_text: true, **scope)).to be_nil
        item[:text] = 'Generic question?'
        result = described_class.gaia_projection(advisory: advice, plain_text: true, **scope)
        expect(result[:visible_prompt]).to eq(id: 'q', text: 'Generic question?')
      end
    end
  end

  describe '.inject' do
    before do
      Legion::Settings[:llm][:system_baseline] = nil
    end

    it 'prepends RAG context to system prompt' do
      enrichments = {
        'rag:context_retrieval' => {
          data: {
            entries: [
              { content: 'pgvector uses HNSW indexes', content_type: 'fact', confidence: 0.9 },
              { content: 'cosine distance formula', content_type: 'concept', confidence: 0.75 }
            ]
          }
        }
      }

      result = described_class.inject(
        system:      'You are helpful.',
        enrichments: enrichments
      )

      expect(result).to include('pgvector uses HNSW indexes')
      expect(result).to include('cosine distance formula')
      expect(result).to include('You are helpful.')
    end

    it 'prepends GAIA system prompt' do
      enrichments = {
        'gaia:system_prompt' => { content: 'User prefers concise answers.' }
      }

      result = described_class.inject(system: nil, enrichments: enrichments)
      expect(result).to include('User prefers concise answers.')
    end

    it 'returns original system when no enrichments' do
      result = described_class.inject(system: 'Original', enrichments: {})
      expect(result).to eq('Original')
    end

    it 'handles nil system prompt' do
      result = described_class.inject(system: nil, enrichments: {})
      expect(result).to be_nil
    end

    it 'injects loaded conversation history before RAG context' do
      result = described_class.inject(
        system:      nil,
        enrichments: {
          'context:conversation_history' => [{ role: :user, content: 'previous decision' }],
          'rag:context_retrieval'        => {
            data: { entries: [{ content: 'external fact', content_type: 'fact' }] }
          }
        }
      )

      expect(result).to include('Prior conversation history')
      expect(result.index('previous decision')).to be < result.index('external fact')
    end
  end

  describe 'system_baseline integration' do
    it 'prepends system_baseline from settings' do
      Legion::Settings[:llm][:system_baseline] = 'You are Legion.'

      result = described_class.inject(system: 'Be helpful.', enrichments: {})
      expect(result).to start_with('You are Legion.')
      expect(result).to include('Be helpful.')
    end

    it 'prepends baseline before GAIA and caller system' do
      Legion::Settings[:llm][:system_baseline] = 'Baseline prompt.'
      enrichments = {
        'gaia:system_prompt' => { content: 'GAIA advisory.' }
      }

      result = described_class.inject(system: 'Caller system.', enrichments: enrichments)

      baseline_pos = result.index('Baseline prompt.')
      gaia_pos     = result.index('GAIA advisory.')
      caller_pos   = result.index('Caller system.')

      expect(baseline_pos).to be < gaia_pos
      expect(gaia_pos).to be < caller_pos
    end

    it 'injects baseline even when system is nil and no enrichments' do
      Legion::Settings[:llm][:system_baseline] = 'You are Legion.'

      result = described_class.inject(system: nil, enrichments: {})
      expect(result).to eq('You are Legion.')
    end

    it 'skips baseline when set to nil' do
      Legion::Settings[:llm][:system_baseline] = nil

      result = described_class.inject(system: 'Original', enrichments: {})
      expect(result).to eq('Original')
    end

    it 'skips baseline when set to empty string' do
      Legion::Settings[:llm][:system_baseline] = ''

      result = described_class.inject(system: 'Original', enrichments: {})
      expect(result).to eq('Original')
    end
  end

  describe 'tool:call_history enrichment' do
    before do
      Legion::Settings[:llm][:system_baseline] = nil
    end

    it 'injects tool history even when no other enrichments are present' do
      result = described_class.inject(
        system:      'You are an assistant.',
        enrichments: { 'tool:call_history' => { content: 'Tools used: list_issues', data: {}, timestamp: Time.now } }
      )
      expect(result).to include('Tools used: list_issues')
    end

    it 'injects tool history after skill:active' do
      result = described_class.inject(
        system:      nil,
        enrichments: {
          'skill:active'      => 'You are a code reviewer.',
          'tool:call_history' => { content: 'Tools used: list_issues', data: {}, timestamp: Time.now }
        }
      )
      skill_pos   = result.index('You are a code reviewer.')
      history_pos = result.index('Tools used: list_issues')
      expect(history_pos).to be > skill_pos
    end

    it 'does not inject when tool:call_history enrichment is absent' do
      result = described_class.inject(system: 'base', enrichments: {})
      expect(result).to eq('base')
    end
  end
end
