# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::Executor, 'GAIA provider handoff', :ssot_v3 do
  subject(:executor) { described_class.new(request) }

  let(:terminal) { { role: 'user', content: 'Please review the proposed change.' } }
  let(:caller_data) { { source: 'openai_compat', requested_by: { type: :human, principal_id: 'person-a', identity: 'display-name' } } }
  let(:origin) do
    Legion::LLM::Inference::Steps::HumanTurn.origin(
      body: { request_id: 'submission-a', conversation_id: 'conversation-a', messages: [terminal] }, env: {}, current: terminal
    )
  end
  let(:request) do
    Legion::LLM::Inference::Request.build(
      messages: [{ role: :system, content: 'Keep the original instruction.' }, { role: :assistant, content: 'Previous model text.' }, terminal],
      conversation_id: 'wire-conversation', system: 'Caller system.', caller: caller_data, metadata: origin,
      tokens: { max: 64 }, tools: [], tool_choice: { mode: :none }
    )
  end
  let(:observation) { { observed: true, context_key: 'project-a' } }
  let(:selected) do
    {
      context_key: 'project-a',
      adjustment_ids: %w[prompt preference context unrendered blank wrong-field],
      adjustments: [
        { adjustment_id: 'prompt', field: :system_prompt, identity: 'person-a', conversation_id: 'conversation-a' },
        { adjustment_id: 'preference', field: 'working_preference', fact_id: 'private-fact' },
        { adjustment_id: 'context', field: 'context', scope: 'project-a' },
        { adjustment_id: 'unrendered', field: :tool_hint },
        { adjustment_id: 'blank', field: 'partner_priority' },
        { adjustment_id: 'wrong-field', field: 'context' }
      ],
      behavioral_synapse_ids: %w[synapse-a unused-synapse], trace_ids: %w[trace-a unused-trace],
      sources: [{ type: :synapse, field: :system_prompt, source_id: 'synapse-a' },
                { type: :trace, field: :system_prompt, source_id: 'trace-a' },
                { type: :trace, field: :tool_hint, source_id: 'unused-trace' }]
    }
  end
  let(:advice) do
    {
      advisory_id: 'advice-a', selected: selected, system_prompt: 'Partner system guidance.',
      partner_directives: [{ id: 'preference', text: 'Lead with the highest risk.' },
                           { id: 'preference', text: 'Duplicate instruction.' },
                           { id: 'unselected', text: 'Unselected instruction.' },
                           { id: 'wrong-field', text: 'Wrong category.' },
                           { id: 'blank', text: '  ' }],
      partner_context_items: [{ id: 'context', text: 'The current task is a review.', kind: :goal }],
      notes: 'private draft'
    }
  end
  let(:provider_messages) { [] }
  let(:provider_options) { [] }
  let(:provider_response) { native_dispatch_result(content: 'A visible answer.') }
  let(:context_size) { 200_000 }

  before do
    Legion::Settings[:llm][:gaia][:advisory_enabled] = true
    Legion::Settings[:llm][:system_baseline] = 'Baseline.'
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:observe_turn).and_return(observation)
    allow(Legion::Gaia).to receive(:advise).and_return(advice)
    allow(Legion::Gaia).to receive(:advisory_current?).with(
      advisory_id: 'advice-a', identity: 'person-a', conversation_id: 'conversation-a',
      exchange_id: 'submission-a', context_key: 'project-a'
    ).and_return(true)
    allow(Legion::Gaia).to receive(:observe_from_pipeline)
    expect(Legion::Gaia).not_to receive(:record_response_applied)
    responder = lambda do |_operation, args, options, stream|
      provider_messages << args.first
      provider_options << options
      stream&.call(Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: provider_response.text, request_id: request.id))
      provider_response
    end
    activate(provider_family: 'vllm', instance_id: 'primary', callable: SsotV3SnapshotFactory::FactoryCallable.new(responder: responder),
             drafts: [offering_draft(model: SSOT_TEST_MODEL, tier: :local, supported: %i[chat stream_chat count_tokens],
                                     capabilities: { tools: :supported, streaming: :supported }, context: context_size, max_output: 16_384)])
  end

  def verify_handoff(executor:, response:)
    expect(provider_messages.size).to eq(1)
    systems = provider_messages.first.select { |message| message.role == :system }
    expect(systems.size).to eq(1)
    text = systems.first.text
    ['Baseline.', 'Caller system.', 'Keep the original instruction.', 'Partner system guidance.',
     'Lead with the highest risk.', 'The current task is a review.'].each { |part| expect(text.scan(part).size).to eq(1) }
    ['Duplicate instruction.', 'Unselected instruction.', 'Wrong category.', 'private draft', 'private-fact', 'project-a'].each do |part|
      expect(text).not_to include(part)
    end
    public_data = [response.enrichments, response.audit, response.timeline].inspect
    ['Lead with the highest risk.', 'The current task is a review.', 'private draft', 'private-fact', 'project-a', 'advice-a'].each do |part|
      expect(public_data).not_to include(part)
    end
    expect(executor.delivery_receipt).to eq(
      identity: 'person-a', advisory_id: 'advice-a',
      applied: { conversation_id: 'conversation-a', exchange_id: 'submission-a', context_key: 'project-a',
                 adjustment_ids: %w[prompt preference context], behavioral_synapse_ids: ['synapse-a'], trace_ids: ['trace-a'] }
    )
    expect(Legion::Gaia).to have_received(:advise).once.with(
      caller: { requested_by: { type: :human, principal_id: 'person-a' } }, conversation_id: 'conversation-a',
      messages: [request.messages.last], exchange_id: 'submission-a', context_key: 'project-a'
    )
    expect(Legion::Gaia).to have_received(:observe_turn).once.with(hash_including(content: terminal[:content], exchange_id: 'submission-a'))
    expect(request.system).to eq('Caller system.')
  end

  it 'renders only the selected guidance in the canonical request and keeps its receipt internal' do
    response = executor.call
    verify_handoff(executor: executor, response: response)
    expect(Legion::Gaia).to have_received(:observe_from_pipeline).once.with(
      caller: { requested_by: { type: :human, principal_id: 'person-a' } }, exchange_id: 'submission-a', conversation_id: 'conversation-a'
    )
  end

  context 'when a selected notice would need to reach the reader' do
    let(:request) { super().with(conversation_id: SecureRandom.uuid) }
    let(:notice) { 'I can learn your working preferences. You can review or correct what I learn.' }
    let(:answer) { "Review complete.\n#{notice}" }
    let(:provider_response) { native_dispatch_result(content: answer) }

    before do
      stub_const('Legion::Gaia::VisibleGrowth::PROMPTS', { 'onboarding' => [notice] })
      selected[:adjustment_ids] << 'notice'
      selected[:adjustments] << { adjustment_id: 'notice', field: 'context', source: :mind, kind: 'onboarding', scope: 'project-a' }
      advice[:partner_context_items] << { id: 'notice', text: notice, kind: 'onboarding' }
    end

    it 'preserves ordinary guidance when a notice is missing, partial, quoted or not the final line' do
      response = executor.call
      expect(response.message[:content]).to eq(answer)
      expect(provider_messages.first.first.text.scan(notice).size).to eq(1)
      expect(executor.delivery_receipt[:applied][:adjustment_ids]).to eq(%w[prompt preference context])
      ['', notice.chop, "> #{notice}", "#{notice}\nAnother answer"].each do |rendered|
        receipt = executor.delivery_receipt { rendered }
        expect(receipt[:applied][:adjustment_ids]).to eq(%w[prompt preference context])
        expect(receipt[:applied]).not_to have_key(:visible_adjustment_ids)
      end
      receipt = executor.delivery_receipt { answer }
      expect(receipt[:applied]).to include(adjustment_ids: %w[prompt preference context notice], visible_adjustment_ids: ['notice'])
      expect(receipt.inspect).not_to include(notice)
    end

    it 'does not promote the notice when a host cannot supply approved wording' do
      hide_const('Legion::Gaia::VisibleGrowth::PROMPTS')
      executor.call
      expect(provider_messages.first.first.text).not_to include(notice)
      expect(executor.delivery_receipt { answer }[:applied][:adjustment_ids]).not_to include('notice')
    end

    it 'cannot promote an unrelated answer even if the renderer supplies the exact notice' do
      allow(self).to receive(:provider_response).and_return(native_dispatch_result(content: 'Review complete.'))
      response = executor.call
      expect(response.message[:content]).to eq('Review complete.')
      expect(executor.delivery_receipt { answer }[:applied][:adjustment_ids]).not_to include('notice')
    end

    it 'requires an exact graduation notice and the matching kind' do
      selection = selected[:adjustments].last
      item = advice[:partner_context_items].last
      milestone = 'I have more experience working with you now. You can still correct my assumptions.'
      stub_const('Legion::Gaia::VisibleGrowth::PROMPTS', { 'graduation' => [milestone] })
      selection[:kind] = 'graduation'
      item.merge!(kind: 'graduation', text: milestone)
      allow(self).to receive(:provider_response).and_return(native_dispatch_result(content: milestone))
      executor.call
      expect(executor.delivery_receipt { milestone }[:applied][:visible_adjustment_ids]).to eq(['notice'])
      expect(executor.delivery_receipt { notice }[:applied]).not_to have_key(:visible_adjustment_ids)
    end

    it 'checks a newly approved kind by the same visible delivery rule' do
      line = 'I will check before applying this preference again.'
      stub_const('Legion::Gaia::VisibleGrowth::PROMPTS', { 'growth' => [line] })
      selected[:adjustments].last[:kind] = 'growth'
      advice[:partner_context_items].last.merge!(kind: 'growth', text: line)
      allow(self).to receive(:provider_response).and_return(native_dispatch_result(content: line))
      executor.call
      expect(provider_messages.first.first.text).to include(line)
      expect(executor.delivery_receipt { 'Answer only.' }[:applied][:adjustment_ids]).not_to include('notice')
      expect(executor.delivery_receipt { line }[:applied][:visible_adjustment_ids]).to eq(['notice'])
    end

    it 'omits unapproved text, even for an otherwise valid selection' do
      advice[:partner_context_items].last[:text] = 'A private claim.'
      executor.call
      expect(provider_messages.first.first.text).not_to include('A private claim.', notice)
      expect(executor.delivery_receipt { answer }[:applied][:adjustment_ids]).not_to include('notice')
    end

    it 'does not accept a selection for another scope or source' do
      selected[:adjustments].last.merge!(scope: 'another', source: :imported)
      executor.call
      expect(provider_messages.first.first.text).not_to include(notice)
      expect(executor.delivery_receipt { answer }[:applied][:adjustment_ids]).not_to include('notice')
    end

    [{ response_format: { type: 'json_object' } }, { text: { format: { type: 'json_schema' } } },
     { output_config: { format: { type: 'json_schema' } } }, { output_format: { type: 'json_schema' } }, { tool_choice: 'required' }].each do |format|
      it "excludes optional prose when #{format.keys.first} constrains the reply" do
        marker = Legion::LLM::Inference::Steps::HumanTurn.origin(
          body: format.merge(request_id: 'submission-a', conversation_id: 'conversation-a'), env: {}, current: terminal
        )
        constrained = described_class.new(request.with(metadata: marker))
        constrained.call
        text = provider_messages.first.first.text
        expect(text).to include('Lead with the highest risk.')
        expect(text).not_to include(notice)
        expect(constrained.delivery_receipt { answer }[:applied][:adjustment_ids]).not_to include('notice')
      end
    end
  end

  it 'does not count streaming preflight and sends the enrichment once' do
    stream = described_class.new(request.with(stream: true))
    stream.stream_preflight!
    expect(stream.delivery_receipt).to be_nil
    expect(provider_messages).to be_empty
    response = stream.call_stream { |_chunk| nil }
    verify_handoff(executor: stream, response: response)
  end

  it 'drops withdrawn advice between streaming preflight and dispatch while retaining normal system instructions' do
    stream = described_class.new(request.with(stream: true))
    stream.stream_preflight!
    expect(Legion::Gaia).to have_received(:advise).once
    allow(Legion::Gaia).to receive(:advisory_current?).and_return(false)
    answer = stream.call_stream { |_chunk| nil }
    expect(answer.message[:content]).to eq('A visible answer.')
    expect(provider_messages.size).to eq(1)
    text = provider_messages.first.first.text
    expect(text).to include('Baseline.', 'Caller system.', 'Keep the original instruction.')
    expect(text).not_to include('Partner system guidance.', 'Lead with the highest risk.', 'The current task is a review.')
    expect(stream.delivery_receipt).to be_nil
  end

  context 'with an issued tool hint and no textual guidance' do
    let(:advice) do
      { advisory_id: 'advice-a', selected: { context_key: 'project-a' }, tool_hint: ['sample_deferred'],
        suppress: ['sample_always'], routing_hint: { provider: 'vllm' }, context_window: { limit: 3 } }
    end
    let(:stream) { described_class.new(request.with(stream: true, tool_choice: { mode: :auto })) }

    before do
      entry = { extension: 'probe', runner: 'jobs', function: 'inspect' }
      Legion::Settings::Extensions.register_tool('sample_deferred', entry.merge(deferred: true))
      Legion::Settings::Extensions.register_tool('sample_always', entry.merge(deferred: false))
    end

    after do
      Legion::Settings::Extensions.unregister_tool('sample_deferred')
      Legion::Settings::Extensions.unregister_tool('sample_always')
    end

    def offered_tools
      stream.call_stream { |_chunk| nil }
      expect(stream.delivery_receipt).to be_nil
      expect(provider_options.size).to eq(1)
      expect(provider_messages.first.first.text).to include('Caller system.')
      provider_options.first.fetch(:tools).values.map(&:name)
    end

    it 'applies valid operational hints without publishing a prompt receipt' do
      stream.stream_preflight!
      names = offered_tools
      expect(names).to include('sample_deferred')
      expect(names).not_to include('sample_always')
    end

    it 'withdraws the preflight catalog before submission if the binding is no longer current' do
      stream.stream_preflight!
      expect(stream.send(:native_dispatch_tools).keys.map(&:to_s)).to include('sample_deferred')
      allow(Legion::Gaia).to receive(:advisory_current?).and_return(false)
      names = offered_tools
      expect(names).not_to include('sample_deferred')
      expect(names).to include('sample_always')
      expect(stream.enrichments.keys & %w[gaia:advisory gaia:routing_hint]).to be_empty
    end

    it 'rejects stale hints before preflight without applying suppression' do
      allow(Legion::Gaia).to receive(:advisory_current?).and_return(false)
      stream.stream_preflight!
      names = offered_tools
      expect(names).not_to include('sample_deferred')
      expect(names).to include('sample_always')
    end
  end

  it 'does not offer a receipt after the owner withdraws an already dispatched proposal' do
    executor.call
    expect(provider_messages.first.first.text).to include('Lead with the highest risk.')
    allow(Legion::Gaia).to receive(:advisory_current?).and_return(false)
    expect(executor.delivery_receipt).to be_nil
    allow(Legion::Gaia).to receive(:advisory_current?).and_return(true)
    expect(executor.delivery_receipt).to be_nil
  end

  it 'protects a guided tool round from shared capture even after permission is withdrawn for the final round' do
    Legion::Settings[:llm][:rag][:enabled] = false
    Legion::Settings[:llm][:knowledge_capture].merge!(enabled: true, local_ingest_enabled: true, writeback_enabled: true)
    stub_const('Legion::Apollo::Local', Module.new)
    allow(Legion::Apollo::Local).to receive(:started?).and_return(true)
    expect(Legion::Apollo::Local).not_to receive(:ingest)
    stub_const('Legion::Extensions::Apollo::Helpers::Writeback', Module.new)
    expect(Legion::Extensions::Apollo::Helpers::Writeback).not_to receive(:evaluate_and_route)

    tool = Class.new do
      def self.call(**) = { status: :success, result: 'Tool result' }
    end
    definition = { name: 'lookup', description: 'Look up a fixture', parameters: { type: 'object', properties: {} },
                   source: { type: :registry, tool_class: tool } }
    first = native_dispatch_result(content: '', tool_calls: [{ id: 'lookup-one', name: 'lookup', arguments: {} }])
    allow(self).to receive(:provider_response).and_return(first, native_dispatch_result(content: 'Final answer.'))
    allow(Legion::Gaia).to receive(:advisory_current?) { provider_messages.empty? }
    turn = described_class.new(request.with(conversation_id: 'new-tool-cycle', tools: [definition], tool_choice: { mode: :auto }))
    expect(turn.call.message[:content]).to eq('Final answer.')
    expect(provider_messages.size).to eq(2)
    expect(provider_messages.first.first.text).to include('Partner system guidance.')
    expect(provider_messages.last.first.text).not_to include('Partner system guidance.')
    expect(provider_messages.last.map(&:role)).to include(:tool)
    expect(turn.delivery_receipt).to be_nil
    expect(turn.send(:knowledge_capture_requested?)).to be(false)
    key = Legion::LLM::Inference::Conversation.history_key(request: turn.request)
    expect(Legion::LLM::Inference::Conversation.read_snapshot(conversation_id: key).protected_context).to be(true)
  end

  it 'sends the ordinary request when a proposal is already stale during construction' do
    allow(Legion::Gaia).to receive(:advisory_current?).and_return(false)
    expect(executor.call.message[:content]).to eq('A visible answer.')
    expect(provider_messages.first.first.text).to include('Baseline.', 'Caller system.')
    expect(provider_messages.first.first.text).not_to include('Partner system guidance.')
    expect(executor.delivery_receipt).to be_nil
  end

  it 'keeps ordinary inference available when an older host cannot verify a proposal' do
    legacy = Module.new
    allow(legacy).to receive(:started?).and_return(true)
    allow(legacy).to receive(:excluded_turn?).and_return(false)
    allow(legacy).to receive(:observe_turn).and_return(observation)
    expect(legacy).not_to receive(:advise)
    stub_const('Legion::Gaia', legacy)
    expect(executor.call.message[:content]).to eq('A visible answer.')
    expect(provider_messages.first.first.text).not_to include('Partner system guidance.')
    expect(executor.delivery_receipt).to be_nil
  end

  it 'does not trust a client-supplied marker or reinterpret the previous assistant turn' do
    denied = described_class.new(request.with(metadata: { human_turn: { principal_id: 'person-a' } }))
    denied.call
    expect(Legion::Gaia).not_to have_received(:observe_turn)
    expect(Legion::Gaia).not_to have_received(:advise)
    expect(Legion::Gaia).not_to have_received(:observe_from_pipeline)
    expect(denied.delivery_receipt).to be_nil
    expect(provider_messages.first.first.text).not_to include('Partner system guidance.')
  end

  it 'rejects an observation from a different scope' do
    selected[:context_key] = 'another-project'
    executor.call
    expect(executor.delivery_receipt).to be_nil
    expect(provider_messages.first.first.text).not_to include('Partner system guidance.')
  end

  it 'lets a verified replay use its original context without claiming another observation' do
    observation.replace(reason: :duplicate, same_turn: true, context_key: 'project-a')
    response = executor.call
    verify_handoff(executor: executor, response: response)
    expect(Legion::Gaia).not_to have_received(:observe_from_pipeline)
  end

  it 'does not credit the selected advisory if it never reaches the canonical system message' do
    allow(executor).to(receive(:native_dispatch_options).and_wrap_original { |original| original.call.except(:system) })
    executor.call
    expect(provider_messages.first.first.text).not_to include('Partner system guidance.')
    expect(executor.delivery_receipt).to be_nil
  end

  it 'excludes cached answer replay' do
    allow(self).to receive(:provider_response).and_return(native_dispatch_result(content: 'Replay.').with(metadata: { cache_hit: true }))
    executor.call
    expect(executor.delivery_receipt).to be_nil
  end

  it 'permits provider prompt token reuse on a fresh answer' do
    answer = native_dispatch_result(content: 'A fresh reply.')
    allow(self).to receive(:provider_response).and_return(answer.with(usage: answer.usage.with(cache_read_tokens: 5)))
    response = executor.call
    verify_handoff(executor: executor, response: response)
  end

  it 'does not credit truncated output' do
    allow(self).to receive(:provider_response).and_return(native_dispatch_result(content: 'Incomplete.').with(stop_reason: :max_tokens))
    executor.call
    expect(executor.delivery_receipt).to be_nil
  end

  context 'with insufficient space for the selected guidance' do
    let(:context_size) { 4096 }

    it 'accounts for the guidance before selection and never offers a delivery receipt' do
      advice[:system_prompt] = 'long text ' * 1000
      expect { executor.call }.to raise_error(Legion::LLM::Errors::RoutingRejected)
      expect(provider_messages).to be_empty
      expect(executor.delivery_receipt).to be_nil
    end
  end
end
