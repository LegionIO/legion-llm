# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::Executor, 'scoped GAIA draft measurements', :ssot_v3 do
  let(:terminal) { { role: 'user', content: 'Please review the proposed change.' } }
  let(:observation) { { observed: true, context_key: 'project-a', task: 'release_review' } }
  let(:request) do
    origin = Legion::LLM::Inference::Steps::HumanTurn.origin(
      body: { request_id: 'submission-a', conversation_id: 'thread-a', messages: [terminal] }, env: {}, current: terminal
    )
    caller_data = { source: 'openai_compat', requested_by: { type: :human, principal_id: 'reader-a', identity: 'display' } }
    Legion::LLM::Inference::Request.build(
      caller: caller_data, messages: [terminal], metadata: origin, conversation_id: 'wire-only',
      tools: [], tool_choice: { mode: :none }
    )
  end
  let(:advice) do
    {
      advisory_id: 'advice-a', system_prompt: 'Apply this scoped preference.',
      selected: {
        context_key: 'project-a', adjustment_ids: %w[prompt unrendered],
        adjustments: [{ adjustment_id: 'prompt', field: :system_prompt }, { adjustment_id: 'unrendered', field: :tool_hint }],
        behavioral_synapse_ids: %w[habit wrong], trace_ids: %w[trace wrong],
        sources: [{ field: :system_prompt, type: :synapse, source_id: 'habit' },
                  { field: :system_prompt, type: :trace, source_id: 'trace' },
                  { field: :tool_hint, type: :trace, source_id: 'wrong' }]
      }
    }
  end

  before do
    Legion::Settings[:llm][:gaia][:advisory_enabled] = true
    stub_const('Legion::Gaia', Module.new)
    stub_const('Legion::Gaia::Gut', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:observe_turn).and_return(observation)
    allow(Legion::Gaia).to receive(:advise).and_return(advice)
    allow(Legion::Gaia).to receive(:advisory_current?).and_return(true)
    allow(Legion::Gaia).to receive(:observe_from_pipeline)
    allow(Legion::Gaia::Gut).to receive(:check).and_return(conflict: false)
  end

  [false, true].each do |stream|
    it "checks the intended owner and actual response once with stream=#{stream}" do
      stub_native_provider(content: '{"summary":"ready"}', output_tokens: 91)
      expect(Legion::Gaia::Gut).to receive(:check).once.with(
        identity:    'reader-a',
        draft_stats: { conversation_id: 'thread-a', context_key: 'project-a', domain: 'release_review',
                       length_tokens: 91, format: 'json', adjustment_ids: ['prompt'],
                       behavioral_synapse_ids: ['habit'], trace_ids: ['trace'] }
      ).and_return(conflict: true, confidence: 0.88, directive: { budget_tokens: 90 },
                   violated_trace_ids: ['private-evidence'])
      executor = described_class.new(request.with(stream: stream))
      if stream
        executor.call_stream { |_chunk| nil }
      else
        executor.call
      end
      report = executor.audit.fetch(:'delivery:gut_check')
      expect(report).to match(outcome: :conflict, confidence: 0.88, timestamp: a_kind_of(Time))
      expect(executor.warnings.join).not_to include('private-evidence')
    end
  end

  it 'does not turn an unspecified usage or a default request format into a measurement' do
    stub_native_provider(content: 'Ready.', output_tokens: nil)
    described_class.new(request).call
    expect(Legion::Gaia::Gut).to have_received(:check).once do |identity:, draft_stats:|
      expect(identity).to eq('reader-a')
      expect(draft_stats.keys).not_to include(:format, :length_tokens)
    end
  end

  it 'skips unadmitted human input and stale projections' do
    stub_native_provider
    allow(Legion::Gaia).to receive(:observe_turn).and_return({ observed: false }, observation)
    allow(Legion::Gaia).to receive(:advisory_current?).and_return(false)
    expect(Legion::Gaia::Gut).not_to receive(:check)
    described_class.new(request).call
    described_class.new(request.with(conversation_id: 'second-wire')).call
  end

  it 'does not treat a malformed JSON prefix as a measured format' do
    stub_native_provider(content: '{"partial":')
    described_class.new(request).call
    expect(Legion::Gaia::Gut).to have_received(:check).once do |identity:, draft_stats:|
      expect(identity).to eq('reader-a')
      expect(draft_stats).not_to have_key(:format)
      expect(draft_stats.inspect).not_to include('partial')
    end
  end

  it 'does not retry a provider answer when the optional checker is unavailable' do
    stub_native_provider(content: 'One answer.')
    allow(Legion::Gaia::Gut).to receive(:check).and_raise(IOError, 'offline')
    response = described_class.new(request).call
    expect(response.message.fetch(:content)).to eq('One answer.')
    expect(Legion::Gaia::Gut).to have_received(:check).once
  end
end
