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
    material = response.audit.fetch(:effective_input).last.fetch(:material)
    expect(Legion::JSON.dump(material)).to include('Lead with the highest risk.', 'The current task is a review.')
    expect(Legion::JSON.dump(material)).not_to include('private draft', 'private-fact', 'Unselected instruction.')
    public_data = [response.enrichments, response.audit.except(:effective_input), response.timeline].inspect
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

  context 'with a stable profile and real-time guidance' do
    before do
      selected[:adjustments].first[:lifetime] = :profile
      selected[:adjustments][1][:lifetime] = :turn
      selected[:adjustments][2][:lifetime] = :turn
    end

    it 'keeps the system stable and appends one canonical note without rewriting the submitted text' do
      response = executor.call
      system = provider_messages.first.first
      user = provider_messages.first.last
      expect(system.text).to include('Baseline.', 'Partner system guidance.', 'Caller system.', 'Keep the original instruction.')
      expect(system.text).not_to include('Lead with the highest risk.', 'The current task is a review.')
      expect(user.role).to eq(:user)
      expect(user.id).to eq(request.messages.last.id)
      expect(user.content).to all(be_a(Legion::Extensions::Llm::Canonical::ContentBlock))
      expect(user.content.map(&:text).size).to eq(2)
      expect(user.content.first.text).to eq(terminal[:content])
      expect(user.content.last.text).to include('GAIA', 'this user turn only', 'Lead with the highest risk.', 'The current task is a review.')
      expect(user.content.last.text).not_to include('Partner system guidance.', 'person-a', 'project-a')
      expect(request.messages.last.content).to eq(terminal[:content])
      expect(Legion::Gaia).to have_received(:observe_turn).once.with(hash_including(content: terminal[:content]))
      expect(executor.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context])
      expect([response.enrichments, response.audit.except(:effective_input), response.timeline].inspect).not_to include('Lead with the highest risk.')
    end

    it 'emits a selected turn direction once, logs its actual placement and never saves it for replay' do
      direction = 'Compare one previous result with the proposed change.'
      selected[:adjustments] << { adjustment_id: 'next', field: 'turn_direction', scope: 'project-a', source: :mind, lifetime: :turn, replayable: false }
      selected[:adjustment_ids] << 'next'
      advice[:partner_directives] << { id: 'next', text: direction }
      logs = []
      allow(executor.log).to receive(:unknown) { |message = nil, &block| logs << (message || block.call) }
      executor.call
      expect(provider_messages.first.first.text).not_to include(direction)
      expect(provider_messages.first.last.content.last.text).to include('Suggested approach.', direction)
      expect(executor.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference next context])
      projection = Legion::LLM::Inference::EnrichmentInjector.gaia_projection(
        advisory: advice, identity: 'person-a', conversation_id: 'conversation-a', context_key: 'project-a'
      )
      expect(projection[:turn_adjustment_ids]).to eq(%w[preference context])
      expect(projection[:replay_block].text).not_to include(direction)
      submitted = logs.grep(/action=projection/)
      expect(submitted.size).to eq(1)
      expect(submitted.first).to include('status=submitted', 'exchange_id=submission-a', 'profile_count=1 turn_count=3', 'Partner system guidance.', direction)
      expect(submitted.first).not_to include(terminal[:content], 'Previous model text.', 'Caller system.', 'private draft')
    end

    it 'excludes directions that are replayable, unscoped or from the wrong selector' do
      plan = { field: 'turn_direction', scope: 'project-a', source: :mind, lifetime: :turn, replayable: false }
      [{ replayable: true }, { replayable: nil }, { source: :tool }, { lifetime: :profile }, { scope: nil }, { scope: 'other' }].each_with_index do |attrs, index|
        ref = "ineligible-#{index}"
        selected[:adjustments] << plan.merge(attrs).merge(adjustment_id: ref)
        selected[:adjustment_ids] << ref
        advice[:partner_directives] << { id: ref, text: "Rejected instruction #{index}." }
      end
      executor.call
      expect(provider_messages.first.map(&:text).join).not_to include('Rejected instruction')
      expect(executor.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context])
    end

    shared_context 'a requested draft' do
      let(:terminal) { { role: 'user', content: 'Show the prepared checklist.' } }
      let(:draft) { "  Verificación 🌎\n1. Probar el lector.\n2. Probar la reversión.  \n" }
      let(:work) do
        { adjustment_id: 'draft', field: 'context', source: :mind, kind: 'artifact', scope: 'project-a',
          lifetime: :turn, replayable: false, requested: true, goal_id: 'goal', fact_id: 'need' }
      end

      before do
        selected[:adjustments] << work
        selected[:adjustment_ids] << 'draft'
        advice[:partner_context_items] << { kind: 'artifact', id: 'draft', text: draft }
      end
    end

    context 'with a prepared answer to an explicit request' do
      include_context 'a requested draft'

      let(:request) { super().with(conversation_id: SecureRandom.uuid) }

      it 'separates prepared work from history on the actual user block and preserves the exact bytes' do
        executor.call
        turn = provider_messages.first.last
        expect(turn.role).to eq(:user)
        expect(turn.content.first.text).to eq(terminal[:content])
        expect(turn.content.last.text).to include('Prior context.', 'The current task is a review.')
        expect(turn.content.last.text).to end_with("Prepared work. This is a proposed answer, awaiting human review.\n#{draft}")
        expect(provider_messages.first.first.text).not_to include(draft)
        expect(executor.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context])
        expect(executor.delivery_receipt { draft }.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context])
        projection = Legion::LLM::Inference::EnrichmentInjector.gaia_projection(
          advisory: advice, identity: 'person-a', conversation_id: 'conversation-a', context_key: 'project-a'
        )
        expect(projection[:replay_block].text).not_to include(draft)
        expect(projection[:turn_adjustment_ids]).not_to include('draft')
        expect(projection[:pending_block].text).to include(draft)
        expect(projection[:pending_adjustment_ids]).to include('draft')
      end

      it 'credits only the complete rendered work and keeps unrelated adjustments when the draft is omitted or edited' do
        allow(self).to receive(:provider_response).and_return(native_dispatch_result(content: draft))
        executor.call
        expect(executor.delivery_receipt { draft }.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context draft])
        [nil, 'Ready.', draft.lines.first, draft.lines.reverse.join, draft.sub('lector', 'editor'), draft.sub('2.', '3.'), draft.sub('reversión.', 'reversión. No.')].each do |rendered|
          applied = executor.delivery_receipt { rendered }.fetch(:applied)
          expect(applied[:adjustment_ids]).to eq(%w[prompt preference context])
          expect(applied[:behavioral_synapse_ids]).to eq(['synapse-a'])
          expect(applied[:trace_ids]).to eq(['trace-a'])
        end
      end

      it 'recognizes a complete Markdown section with the same title and ordered checks' do
        rendered = "Here is the draft.\n\n## **Verificación 🌎**\r\n\r\n1. Probar el lector.\r\n2. Probar la reversión.\n\nEnd."
        allow(self).to receive(:provider_response).and_return(native_dispatch_result(content: rendered))
        executor.call
        receipt = executor.delivery_receipt { rendered }
        expect(receipt.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context draft])
        expect(receipt.inspect).not_to include('Verificación')
      end

      [{ requested: false }, { requested: nil }, { source: :tool }, { replayable: true }, { lifetime: :profile },
       { scope: 'other' }, { kind: 'fact' }, { goal_id: nil }, { fact_id: nil }].each do |change|
        it "withholds the draft and its receipt when #{change}" do
          work.merge!(change)
          executor.call
          expect(provider_messages.first.map(&:text).join).not_to include('Verificación', 'Prepared work.')
          expect(executor.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context])
        end
      end
    end

    it 'preserves structured text parts and does not issue turn credit during streaming preflight' do
      parts = [{ type: 'text', text: 'Please review ' }, { type: 'text', text: 'the proposed change.' }]
      current = Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: parts)
      stream = described_class.new(request.with(stream: true, messages: [current]))
      stream.stream_preflight!
      expect(provider_messages).to be_empty
      expect(stream.delivery_receipt).to be_nil
      stream.call_stream { |_chunk| nil }
      blocks = provider_messages.first.last.content
      expect(blocks.first(2)).to eq(current.content)
      expect(blocks.length).to eq(3)
      expect(blocks.last.text).to include('Lead with the highest risk.')
      expect(current.text).to eq(terminal[:content])
      expect(stream.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context])
      expect(Legion::Gaia).to have_received(:observe_turn).once
    end

    it 'can deliver a turn-only recommendation without creating a system message' do
      Legion::Settings[:llm][:system_baseline] = nil
      advice.delete(:system_prompt)
      run = described_class.new(request.with(system: nil, messages: [request.messages.last], conversation_id: SecureRandom.uuid))
      run.call
      expect(provider_messages.first.map(&:role)).to eq([:user])
      expect(provider_messages.first.last.content.last.text).to include('Lead with the highest risk.')
      expect(run.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(%w[preference context])
      expect(run.delivery_receipt.dig(:applied, :trace_ids)).to be_empty
    end

    it 'withholds credit if the active note is lost after selection' do
      allow(executor).to receive(:fold_system_into_messages).and_wrap_original do |original, **args|
        folded = original.call(**args)
        [*folded.take(folded.length - 1), request.messages.last]
      end
      executor.call
      expect(provider_messages.first.last.text).to eq(terminal[:content])
      expect(executor.delivery_receipt).to be_nil
    end

    it 'respects withdrawal after preflight and still dispatches the original human request' do
      stream = described_class.new(request.with(stream: true))
      stream.stream_preflight!
      allow(Legion::Gaia).to receive(:advisory_current?).and_return(false)
      stream.call_stream { |_chunk| nil }
      expect(provider_messages.first.last.content).to eq(terminal[:content])
      expect(provider_messages.first.first.text).not_to include('Partner system guidance.')
      expect(stream.delivery_receipt).to be_nil
    end

    it 'reserves the projected canonical input before enforcing caller token caps' do
      advice[:partner_directives].first[:text] = 'Review this change. ' * 100
      run = described_class.new(request.with(extra: { max_input_tokens: 200 }))
      expect { run.call }.to raise_error(Legion::LLM::TokenBudgetExceeded, /max_input_tokens/)
      expect(provider_messages).to be_empty
    end

    context 'with no offering large enough for the per-turn note' do
      let(:context_size) { 4096 }

      it 'counts the note during SSoT selection and never dispatches it' do
        advice[:partner_directives].first[:text] = 'Check the previous reader. ' * 1_000
        expect { executor.call }.to raise_error(Legion::LLM::Errors::RoutingRejected)
        expect(provider_messages).to be_empty
        expect(executor.delivery_receipt).to be_nil
      end
    end

    it 'keeps the same user note in a tool follow-up while leaving the call and result adjacent' do
      tool = Class.new do
        def self.call(**) = { status: :success, result: 'Tool result' }
      end
      definition = { name: 'lookup', description: 'Look up a fixture', parameters: { type: 'object', properties: {} },
                     source: { type: :registry, tool_class: tool } }
      first = native_dispatch_result(content: '', tool_calls: [{ id: 'lookup-one', name: 'lookup', arguments: {} }])
      allow(self).to receive(:provider_response).and_return(first, native_dispatch_result(content: 'Final answer.'))
      run = described_class.new(request.with(conversation_id: SecureRandom.uuid, tools: [definition], tool_choice: { mode: :auto }))
      run.call
      expect(provider_messages.size).to eq(2)
      expect(provider_messages.last.last(2).map(&:role)).to eq(%i[assistant tool])
      expect(provider_messages.last.last.tool_call_id).to eq(provider_messages.last[-2].tool_calls.first.id)
      expect(provider_messages.last.select { |row| row.role == :user }).to eq([provider_messages.first.last])
      expect(provider_messages.last.map(&:text).join.scan('Lead with the highest risk.').size).to eq(1)
      expect(Legion::Gaia).to have_received(:observe_turn).once
      expect(Legion::Gaia).to have_received(:advise).once
      expect(run.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context])
    end

    context 'when a client returns results for a pending tool call' do
      let(:thread) { SecureRandom.uuid }
      let(:client_tool) { Legion::LLM::Types::ToolDefinition.build(name: 'check_reader', source: { type: :client, executable: true }) }

      def client_round(messages:, call_id: nil, stream: false, answer: 'Done.', owner: caller_data, request_id: 'submitted', **)
        body = { conversation_id: thread, messages: messages, request_id: request_id }
        origin = Legion::LLM::Inference::Steps::HumanTurn.origin(body: body, env: {}, current: messages.last)
        input = Legion::LLM::Inference::Request.build(
          messages: messages, conversation_id: thread, system: 'Original.', caller: owner,
          metadata: origin.merge(client_tool_passthrough: true), tools: [client_tool], tokens: { max: 64 }, stream: stream
        )
        calls = call_id ? [{ id: call_id, name: 'check_reader', arguments: {}, source: :client, status: :pending }] : []
        allow(self).to receive(:provider_response).and_return(native_dispatch_result(content: call_id ? '' : answer, tool_calls: calls))
        run = described_class.new(input)
        if stream
          run.stream_preflight!
          yield if block_given?
          run.call_stream { |_chunk| nil }
        else
          run.call
        end
        expect(run.delivery_receipt).to be_nil
        return run unless call_id

        [*messages, { role: :assistant, content: '', tool_calls: [calls.first.slice(:id, :name, :arguments)] },
         { role: :tool, tool_call_id: call_id, content: "Reader result #{call_id}" }]
      end

      before do
        selected[:adjustments].first[:conversation_id] = thread
        allow(Legion::Gaia).to receive(:advisory_current?).with(advisory_id: 'advice-a', identity: 'person-a', conversation_id: thread,
                                                                exchange_id: 'submitted', context_key: 'project-a').and_return(true)
      end

      it 'keeps one current profile and turn note through exactly matched tool rounds without observing tool results' do
        first = client_round(messages: [terminal], call_id: 'one')
        second = client_round(messages: first, call_id: 'two')
        client_round(messages: second)
        expect(provider_messages.map { |rows| rows.take(2).map(&:text) }.uniq.size).to eq(1)
        expect(provider_messages.last.first.text).to include('Partner system guidance.')
        expect(provider_messages.last[1].text).to include('Lead with the highest risk.')
        expect(provider_messages.last.map(&:role)).to eq(%i[system user assistant tool assistant tool])
        expect(Legion::Gaia).to have_received(:observe_turn).once
        expect(Legion::Gaia).to have_received(:advise).once
        expect(Legion::Gaia).not_to have_received(:observe_from_pipeline)
        client_round(messages: second)
        expect(provider_messages.last.map(&:text).join).not_to include('Partner system guidance.', 'Lead with the highest risk.')
      end

      it 'withholds the prior projection when an intermediate result changes' do
        first = client_round(messages: [terminal], call_id: 'one')
        second = client_round(messages: first, call_id: 'two')
        second[2] = second[2].merge(content: 'Edited first result')
        client_round(messages: second)
        expect(provider_messages.last.map(&:text).join).not_to include('Partner system guidance.', 'Lead with the highest risk.')
        expect(Legion::Gaia).to have_received(:observe_turn).once
      end

      it 'keeps a current direction only during verified pending tool rounds and never carries a one-time trace' do
        selected[:adjustment_ids].push('plan', 'temporary')
        selected[:adjustments] << { adjustment_id: 'plan', field: 'turn_direction', source: :mind, scope: 'project-a', lifetime: :turn, replayable: false }
        selected[:adjustments] << { adjustment_id: 'temporary', field: 'context', source: :mind, scope: 'project-a', kind: 'trace', lifetime: :turn, replayable: false }
        advice[:partner_directives] << { id: 'plan', text: 'Would a rollback restore reader compatibility?' }
        advice[:partner_context_items] << { id: 'temporary', kind: 'trace', text: 'Temporary context.' }
        first = client_round(messages: [terminal], call_id: 'one')
        second = client_round(messages: first, call_id: 'two')
        client_round(messages: second)
        client_round(messages: second)
        turns = provider_messages.map { |rows| rows.find { |message| message.role == :user }.text }
        expect(turns.map { |text| text.include?('Temporary context.') }).to eq([true, false, false, false])
        expect(turns.map { |text| text.include?('Would a rollback restore reader compatibility?') }).to eq([true, true, true, false])
        expect(Legion::Gaia).to have_received(:observe_turn).once
        expect(Legion::Gaia).not_to have_received(:observe_from_pipeline)
      end

      it 'rechecks pending context after streaming preflight' do
        first = client_round(messages: [terminal], call_id: 'one')
        client_round(messages: first, stream: true) { allow(Legion::Gaia).to receive(:advisory_current?).and_return(false) }
        expect(provider_messages.last.map(&:text).join).not_to include('Partner system guidance.', 'Lead with the highest risk.')
        expect(Legion::Gaia).to have_received(:observe_turn).once
      end

      context 'when the original question requested prepared work' do
        include_context 'a requested draft'

        it 'allows one rendered delivery on the original exchange after two client rounds, never on a replay' do
          first = client_round(messages: [terminal], call_id: 'one')
          second = client_round(messages: first, call_id: 'two')
          final = client_round(messages: second, answer: draft)
          expect(provider_messages.map { |rows| rows[1].text.scan(draft).size }).to eq([1, 1, 1])
          expect(final.delivery_receipt { 'Something else.' }.dig(:applied, :adjustment_ids)).to eq(%w[prompt preference context])
          receipt = final.delivery_receipt { draft }
          expect(receipt).to include(identity: 'person-a', advisory_id: 'advice-a')
          expect(receipt[:applied]).to include(conversation_id: thread, exchange_id: 'submitted', context_key: 'project-a', adjustment_ids: %w[prompt preference context draft])
          expect(receipt.inspect).not_to include('Verificación')
          duplicate = client_round(messages: second, answer: draft)
          expect(provider_messages.last.map(&:text).join).not_to include(draft)
          expect(duplicate.delivery_receipt { draft }).to be_nil
          expect(Legion::Gaia).to have_received(:observe_turn).once
          expect(Legion::Gaia).to have_received(:advise).once
          expect(Legion::Gaia).not_to have_received(:observe_from_pipeline)
        end

        it 'does not credit an edited earlier result or a response in another project' do
          first = client_round(messages: [terminal], call_id: 'one')
          changed = caller_data.merge(requested_by: caller_data[:requested_by].merge(project: 'other'))
          alternate = client_round(messages: first, owner: changed, answer: draft)
          expect(provider_messages.last.map(&:text).join).not_to include(draft)
          expect(alternate.delivery_receipt { draft }).to be_nil
          second = client_round(messages: first, call_id: 'two')
          second[2] = second[2].merge(content: 'Edited first result')
          edited = client_round(messages: second, answer: draft)
          expect(provider_messages.last.map(&:text).join).not_to include(draft)
          expect(edited.delivery_receipt { draft }).to be_nil
        end

        it 'keeps the profile on a confirmed original submission retry without adding the client tool or answer to the system' do
          first = client_round(messages: [terminal], call_id: 'one')
          final = client_round(messages: first, answer: draft)
          expect(final.delivery_receipt { draft }.dig(:applied, :adjustment_ids)).to include('prompt', 'draft')
          allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: false, reason: :duplicate, same_turn: true, context_key: 'project-a')
          allow(Legion::Gaia).to receive(:advise).and_return(advice.merge(selected: selected.merge(delivered: true)))
          allow(Legion::Gaia).to receive(:advisory_current?).with(hash_including(delivered: true)).and_return(true)
          repeated = client_round(messages: [terminal])
          expect(provider_messages.last.first.text).to eq(provider_messages.first.first.text)
          expect(provider_messages.last[1].text).to eq(terminal[:content])
          expect(repeated.delivery_receipt { draft }).to be_nil
          allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: false)
          client_round(messages: [{ role: 'user', content: 'What next?' }], request_id: 'next')
          expect(provider_messages.last.first.text).not_to include('Done.', draft, 'Reader result one')
          expect(provider_messages.last.select { |row| row.role == :assistant }.map(&:text)).to eq(['Done.'])
          key = Legion::LLM::Inference::Conversation.history_key(conversation_id: thread, requested_by: caller_data[:requested_by])
          stored = Legion::LLM::Inference::Conversation.messages(key)
          expect(stored.map { |row| row[:content] }).to include(draft, 'Reader result one')
        end

        it 'keeps a direct Ruby retry visible without treating a prior GAIA credit as a new write' do
          allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: false, reason: :duplicate, same_turn: true, context_key: 'project-a')
          allow(Legion::Gaia).to receive(:advise).and_return(advice.merge(selected: selected.merge(delivered: true)))
          allow(Legion::Gaia).to receive(:advisory_current?).with(hash_including(delivered: true)).and_return(true)
          repeated = client_round(messages: [terminal], answer: 'Direct answer.')
          expect(repeated.delivery_receipt { draft }).to be_nil

          history = Legion::LLM::Inference::Conversation
          key = history.history_key(conversation_id: thread, requested_by: caller_data[:requested_by])
          expect(history.messages(key, visible_only: true).map { |row| row[:content] }).to eq([terminal[:content], 'Direct answer.'])
          expect(history.replay_state(conversation_id: key).delivered_answer).to be_nil
        end

        it 'preserves the previous answer and tool result when the same words begin a fresh submission' do
          first = client_round(messages: [terminal], call_id: 'one')
          client_round(messages: first, answer: draft)
          allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: false)
          client_round(messages: [terminal], request_id: 'fresh')
          rows = provider_messages.last
          expect(rows.first.text).not_to include(draft, 'Reader result one')
          expect(rows.select { |row| row.role == :tool }.map(&:text)).to eq(['Reader result one'])
          expect(rows.select { |row| row.role == :assistant }.last.text).to eq(draft)
        end

        it 'rechecks the original selection when a continued reply reaches the renderer' do
          first = client_round(messages: [terminal], call_id: 'one')
          final = client_round(messages: first, answer: draft, stream: true)
          expect(provider_messages.last[1].text).to include(draft)
          allow(Legion::Gaia).to receive(:advisory_current?).and_return(false)
          expect(final.delivery_receipt { draft }).to be_nil
        end
      end
    end

    context 'with a later request in the same conversation' do
      let(:thread) { SecureRandom.uuid }
      let(:authority) { stub_const('Legion::Gaia::Advisory', Module.new) }
      let(:approved) { { 'advice-a' => { exchange_id: 'first', adjustment_ids: %w[preference context] } } }
      let(:request) { message_request(messages: [terminal], id: 'first') }
      let(:question) { { role: 'user', content: 'How do we confirm that?' } }
      let(:replay) { [terminal, { role: 'assistant', content: 'A visible answer.' }, question] }

      def message_request(messages:, id:, history_mode: :replay, previous: nil, **)
        body = { request_id: id, conversation_id: thread, messages: messages, previous_response_id: previous }.compact
        admission = Legion::LLM::Inference::Steps::HumanTurn.origin(body: body, env: {}, current: messages.last)
        admission[:external_refs] = { previous_response: previous } if previous
        Legion::LLM::Inference::Request.build(messages: messages, conversation_id: thread, history_mode: history_mode, system: 'Caller system.',
                                              caller: caller_data, metadata: admission, tokens: { max: 64 }, tools: [], tool_choice: { mode: :none })
      end

      def deliver_answer(run:, response_id: nil, **)
        answer = run.call.message.fetch(:content)
        target = run.rendered_reply_target(plain: true)
        signature = Legion::LLM::Inference::Conversation::ReplayState.legacy_signature(attributes: { role: :assistant, content: answer })
        digest = Digest::SHA256.hexdigest(response_id) if response_id
        Legion::LLM::Inference::Conversation.record_rendered_reply(**target, answer_digest: signature, response_digest: digest)
      end

      before do
        selected[:adjustments].first[:conversation_id] = thread
        allow(Legion::Gaia).to receive(:advisory_current?).with(advisory_id: 'advice-a', identity: 'person-a', conversation_id: thread,
                                                                exchange_id: 'first', context_key: 'project-a').and_return(true)
        allow(authority).to receive(:turn_contexts).and_return(approved)
        deliver_answer(run: executor, response_id: 'reply-first')
        allow(Legion::Gaia).to receive(:advise).and_return({})
      end

      it 'can reauthorize just the profile on an exact delivered retry without its old answer or another receipt' do
        observation.replace(reason: :duplicate, same_turn: true, context_key: 'project-a')
        selected[:delivered] = true
        allow(Legion::Gaia).to receive(:advise).with(hash_including(same_turn: true)).and_return(advice)
        allow(Legion::Gaia).to receive(:advisory_current?).with(
          advisory_id: 'advice-a', identity: 'person-a', conversation_id: thread, exchange_id: 'first', context_key: 'project-a', delivered: true
        ).and_return(true)
        repeated = described_class.new(message_request(messages: [terminal], id: 'first'))
        repeated.call
        expect(provider_messages.last.first.text).to eq(provider_messages.first.first.text)
        expect(provider_messages.last.last.text).to eq(terminal[:content])
        expect(repeated.delivery_receipt).to be_nil
        expect(Legion::Gaia).to have_received(:observe_from_pipeline).once
        expect(Legion::Gaia).to have_received(:advisory_current?).with(hash_including(delivered: true)).at_least(2).times
      end

      it 'drops a retry profile withdrawn after stream preflight' do
        observation.replace(reason: :duplicate, same_turn: true, context_key: 'project-a')
        selected[:delivered] = true
        allow(Legion::Gaia).to receive(:advise).with(hash_including(same_turn: true)).and_return(advice)
        allow(Legion::Gaia).to receive(:advisory_current?).with(hash_including(delivered: true)).and_return(true)
        repeated = described_class.new(message_request(messages: [terminal], id: 'first').with(stream: true))
        repeated.stream_preflight!
        allow(Legion::Gaia).to receive(:advisory_current?).with(hash_including(delivered: true)).and_return(false)
        repeated.call_stream { |_chunk| nil }
        expect(provider_messages.last.map(&:text).join).not_to include('Partner system guidance.', 'A visible answer.')
        expect(repeated.delivery_receipt).to be_nil
      end

      it 'replays the reauthorized note on its exact predecessor without recording another exposure' do
        later = described_class.new(message_request(messages: replay, id: 'second'))
        later.call
        users = provider_messages.last.select { |row| row.role == :user }
        expect(users.first.content).to eq(provider_messages.first.last.content)
        expect(users.first.text).to include('Lead with the highest risk.')
        expect(users.last.content).to eq(question[:content])
        expect(later.delivery_receipt).to be_nil
        expect(authority).to have_received(:turn_contexts).with(
          identity: 'person-a', context_key: 'project-a', conversation_id: thread, current_advisory_id: nil
        ).twice
        key = Legion::LLM::Inference::Conversation.history_key(request: later.request)
        raw = Legion::LLM::Inference::Conversation.raw_messages(key)
        expect(raw.select { |row| row[:role] == :user }.map { |row| row[:content] }).to eq([terminal[:content], question[:content]])
        expect(raw.inspect).not_to include('Lead with the highest risk.', 'Partner system guidance.')
      end

      it 'asks for one scoped view per pass across multiple earlier turns and rejects a replaced adjustment' do
        allow(Legion::Gaia).to receive(:advise).and_return(advice.merge(advisory_id: 'advice-b'))
        allow(Legion::Gaia).to receive(:advisory_current?).with(advisory_id: 'advice-b', identity: 'person-a', conversation_id: thread,
                                                                exchange_id: 'second', context_key: 'project-a').and_return(true)
        deliver_answer(run: described_class.new(message_request(messages: replay, id: 'second')))
        allow(Legion::Gaia).to receive(:advise).and_return({})
        approved['advice-b'] = { exchange_id: 'second', adjustment_ids: %w[preference changed] }
        current = { role: 'user', content: 'Which tool should we use?' }
        messages = [*replay, replay.fetch(1), current]
        described_class.new(message_request(messages: messages, id: 'third')).call
        users = provider_messages.last.select { |row| row.role == :user }
        expect(users.first.text).to include('Lead with the highest risk.')
        expect(users.drop(1).map(&:content)).to eq([question[:content], current[:content]])
        expect(authority).to have_received(:turn_contexts).with(
          identity: 'person-a', context_key: 'project-a', conversation_id: thread, current_advisory_id: nil
        ).twice
      end

      it 'does not promote a historical block into the system for delta-only input' do
        later = described_class.new(message_request(messages: [question], id: 'second', history_mode: :delta))
        later.call
        expect(provider_messages.last.first.text).not_to include(terminal[:content])
        expect(provider_messages.last.select { |row| row.role == :user }.map(&:text)).to eq([terminal[:content], question[:content]])
        expect(provider_messages.last.map(&:text).join).not_to include('Lead with the highest risk.', 'Partner system guidance.')
        expect(provider_messages.last.last.content).to eq(question[:content])
        expect(later.delivery_receipt).to be_nil
        expect(authority).not_to have_received(:turn_contexts)
      end

      context 'when GAIA also authorizes the current delta' do
        let(:active) do
          profile = selected[:adjustments].first.merge(adjustment_id: 'profile-b')
          { context_key: 'project-a', adjustment_ids: ['profile-b'], adjustments: [profile] }
        end

        before do
          allow(Legion::Gaia).to receive(:response_conversation).and_return(thread)
          allow(Legion::Gaia).to receive(:advise).and_return(advice.slice(:system_prompt).merge(advisory_id: 'advice-b', selected: active))
          allow(Legion::Gaia).to receive(:advisory_current?).with(
            advisory_id: 'advice-b', identity: 'person-a', conversation_id: thread, exchange_id: 'second', context_key: 'project-a'
          ).and_return(true)
        end

        %i[stored echoed].product([nil, 'reply-first'], [false, true]).each do |prefix, previous, interrupted|
          it "retains only the #{prefix} predecessor through retries with parent #{previous.inspect} and interruption #{interrupted}" do
            input = prefix == :stored ? [question] : replay
            delta = message_request(messages: input, id: 'second', history_mode: :delta, previous: previous)
            later = described_class.new(delta)
            deliver_answer(run: later, response_id: 'reply-second')
            sent = provider_messages.last
            expect(sent.first.text).to eq(provider_messages.first.first.text)
            expect(sent.map(&:role)).to eq(%i[system user assistant user])
            expect(sent[1].content).to eq(provider_messages.first.last.content)
            expect(sent.last.content).to eq(question[:content])
            expect(later.delivery_receipt.dig(:applied, :adjustment_ids)).to eq(['profile-b'])
            expect(later.request.history_mode).to eq(:delta)
            key = Legion::LLM::Inference::Conversation.history_key(request: later.request)
            expect(Legion::LLM::Inference::Conversation.raw_messages(key).inspect).not_to include('Lead with the highest risk.')
            expect(authority).to have_received(:turn_contexts).with(
              identity: 'person-a', context_key: 'project-a', conversation_id: thread, current_advisory_id: 'advice-b'
            ).twice

            observation.replace(reason: :duplicate, same_turn: true, context_key: 'project-a')
            active[:delivered] = true
            allow(Legion::Gaia).to receive(:advisory_current?).with(hash_including(delivered: true)).and_return(true)
            3.times do |index|
              repeated = described_class.new(delta)
              interrupted && index == 1 ? repeated.call : deliver_answer(run: repeated, response_id: 'reply-second')
              expect(provider_messages.last.map(&:text)).to eq(sent.map(&:text))
              expect(repeated.delivery_receipt).to be_nil
            end
            expect(Legion::Gaia).to have_received(:observe_from_pipeline).twice
            wrong = message_request(messages: input, id: 'second', history_mode: :delta, previous: 'reply-second')
            described_class.new(wrong).call
            expect(provider_messages.last.map(&:text).join).not_to include('Lead with the highest risk.')
          end
        end

        %i[edited doubled].each do |variant|
          it "never associates a note with an #{variant} delta prefix" do
            input = variant == :edited ? [terminal, replay[1].merge(content: 'Edited.'), question] : replay.take(2) + replay
            later = described_class.new(message_request(messages: input, id: 'second', history_mode: :delta))
            later.call
            expect(provider_messages.last.map(&:text).join).not_to include('Lead with the highest risk.')
            expect(authority).not_to have_received(:turn_contexts)
          end
        end

        it 'drops restored notes after a withdrawal between preflight and dispatch' do
          request = message_request(messages: [question], id: 'second', history_mode: :delta)
          later = described_class.new(request.with(stream: true))
          later.stream_preflight!
          expect(authority).to have_received(:turn_contexts).once
          allow(authority).to receive(:turn_contexts).and_return({})
          later.call_stream { |_chunk| nil }
          expect(provider_messages.last.select { |row| row.role == :user }.map(&:content)).to eq([terminal[:content], question[:content]])
        end
      end

      it 'keeps a cache-marked earlier user occurrence separate from a repeated current question' do
        Legion::Settings[:llm][:prompt_caching].merge!(enabled: true, cache_conversation: true)
        prior_answer = replay.fetch(1).merge(cache_control: { type: :ephemeral })
        later = described_class.new(message_request(messages: [terminal, prior_answer, terminal], id: 'second'))
        later.call
        users = provider_messages.last.select { |row| row.role == :user }
        expect(users.first.cache_control).not_to be_nil
        expect(users.first.content).to eq(provider_messages.first.last.content)
        expect(users.last.content).to eq(terminal[:content])
        expect(later.delivery_receipt).to be_nil
      end

      it 'respects historical withdrawal even between preflight and submission' do
        later = described_class.new(message_request(messages: replay, id: 'second').with(stream: true))
        later.stream_preflight!
        expect(authority).to have_received(:turn_contexts).once
        allow(authority).to receive(:turn_contexts).and_return({})
        later.call_stream { |_chunk| nil }
        expect(provider_messages.last.select { |row| row.role == :user }.map(&:content)).to eq([terminal[:content], question[:content]])
        expect(later.delivery_receipt).to be_nil
      end
    end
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
