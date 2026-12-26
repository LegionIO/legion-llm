# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/context/curator'
require 'legion/llm/inference/conversation'

RSpec.describe Legion::LLM::Inference::Conversation, 'turn context' do
  let(:key) { history_key }
  let(:prompt) { message(role: :user, content: 'Which release check comes first?') }
  let(:answer) { message(role: :assistant, content: 'Use the checklist.') }
  let(:follow_up) { message(role: :user, content: 'And next?') }
  let(:replay) { [prompt, answer, follow_up] }
  let(:reference) do
    { identity: 'person', context_key: 'project', conversation_id: 'thread', exchange_id: 'first',
      advisory_id: 'private-selection', adjustment_ids: [+'priority'] }
  end
  let(:guidance) { context_for(text: 'Private release hint') }

  before { described_class.reset! }
  after { described_class.reset! }

  def history_key(owner: 'person', project: 'project')
    described_class.history_key(conversation_id: 'thread', requested_by: { type: :human, principal_id: owner, project: project })
  end

  def message(role:, content:, **)
    Legion::Extensions::Llm::Canonical::Message.build(role: role, content: content, **)
  end

  def context_for(text:, fields: reference)
    block = Legion::Extensions::Llm::Canonical::ContentBlock.text(text)
    Legion::LLM::Inference::Conversation::TurnContext.new(block: block, reference: fields)
  end

  def store(messages: [prompt], reply: answer, context: guidance, owner: key, delivered: true, **)
    receipt = described_class.ingest_turn(conversation_id: owner, messages: messages, assistant_message: reply, generated_messages: [], turn_context: context, **)
    if delivered && messages.last.role == :user
      prompt_id = receipt[:request_messages].last&.fetch(:id) || receipt[:matched_message_ids].last
      described_class.record_rendered_reply(
        conversation_id: owner, generation: receipt[:generation], prompt_id: prompt_id, message_id: receipt[:assistant_message][:id],
        answer_digest: Legion::LLM::Inference::Conversation::ReplayState.signature(message: reply)
      )
    end
    receipt
  end

  def contexts(messages: replay, owner: key, history_mode: :replay, &permission)
    described_class.turn_contexts(conversation_id: owner, messages: messages, history_mode: history_mode, &permission)
  end

  it 'keeps the canonical projection private, detached and separate from replay identity' do
    text = +'Private release hint'
    note = context_for(text: text)
    receipt = store(context: note)
    text.replace('modified')
    reference[:adjustment_ids].first.replace('changed')
    expect(note).to have_attributes(issuer: :gaia, lifetime: :turn)
    expect(note.block.text).to be_frozen
    expect(note.reference[:adjustment_ids].first).to be_frozen
    hints = contexts { |ref| ref[:adjustment_ids] == ['priority'] }
    expect(hints.keys).to eq([0])
    expect(hints[0].text).to eq('Private release hint')

    stored = described_class.messages(key)
    expect(stored.map { |row| row[:role] }).to eq(%i[user assistant])
    expect(stored.first[:content]).to eq(prompt.content)
    journal = described_class.replay_state(conversation_id: key)
    expect(journal.entries.first[:signature]).to eq(Legion::LLM::Inference::Conversation::ReplayState.signature(message: prompt))
    visible = [receipt, stored, journal.entries, described_class.raw_messages(key), described_class.build_chain(key),
               described_class.read_snapshot(conversation_id: key).raw_messages]
    expect(visible.inspect).not_to include('Private release hint')
    expect(visible.inspect).not_to include('private-selection')
  end

  it 'accepts only an issued text projection for a scoped human input' do
    expect { store(context: { block: guidance.block, reference: reference }) }.to raise_error(ArgumentError)
    expect { context_for(text: '', fields: reference) }.to raise_error(ArgumentError)
    expect { context_for(text: 'note', fields: reference.except(:exchange_id)) }.to raise_error(ArgumentError)
    expect { context_for(text: 'note', fields: reference.merge(adjustment_ids: [])) }.to raise_error(ArgumentError)
    store(owner: 'thread')
    expect(contexts(owner: 'thread') { true }).to be_empty
    store(context: context_for(text: 'wrong', fields: reference.merge(conversation_id: 'other')))
    expect(contexts { true }).to be_empty
  end

  it 'withholds notes from deltas, fresh occurrences and other owners or projects' do
    first = store
    expect(contexts).to be_empty
    expect(contexts(history_mode: :delta) { true }).to be_empty
    expect(contexts(messages: [prompt]) { true }).to be_empty
    expect(contexts(owner: history_key(owner: 'peer')) { true }).to be_empty
    expect(contexts(owner: history_key(project: 'other')) { true }).to be_empty
    child = described_class.branch(key, from_message_id: first[:assistant_message][:id])
    expect(contexts(owner: child) { true }).to be_empty
    expect(contexts { true }).to eq(0 => guidance.block)
  end

  it 'requires an unchanged journal between the delta history read and its display' do
    store
    verified = { state: described_class.replay_state(conversation_id: key), stored: true }
    options = { conversation_id: key, messages: replay, history_mode: :delta, verified_dialogue: verified }
    expect(described_class.turn_contexts(**options) { true }).to eq(0 => guidance.block)
    store(messages: replay, context: nil)
    expect(described_class.turn_contexts(**options) { true }).to be_empty
  end

  it 'matches the confirmed suffix even when incremental submissions include copies of earlier answers' do
    store
    next_note = context_for(text: 'Second hint', fields: reference.merge(exchange_id: 'second'))
    store(messages: replay, context: next_note, history_mode: :delta)
    third = message(role: :user, content: 'Which report documents this decision?')
    third_turn = [*replay, answer, third]
    store(messages: third_turn, context: nil, history_mode: :delta)
    verified = { state: described_class.replay_state(conversation_id: key), stored: false }
    options = { conversation_id: key, history_mode: :delta, verified_dialogue: verified }
    full = [*third_turn, answer, follow_up]
    notes = described_class.turn_contexts(messages: full, **options) { true }
    expect(notes).to eq(0 => guidance.block, 2 => next_note.block)
    expect(described_class.turn_contexts(messages: replay, **options) { true }).to be_empty
  end

  it 'keeps repeated prompts distinct and does not promote a continuation into a user turn' do
    store
    repeated = [prompt, answer, prompt]
    second = context_for(text: 'A different hint', fields: reference.merge(exchange_id: 'second'))
    expect(contexts(messages: repeated) { true }).to eq(0 => guidance.block)
    store(messages: repeated, context: second)
    history = repeated + [answer, follow_up]
    expect(contexts(messages: history) { true }).to eq(0 => guidance.block, 2 => second.block)
    expect(contexts(messages: replay) { true }).to be_empty
    continuation = message(role: :tool, content: 'result', tool_call_id: 'call')
    store(messages: [continuation])
    expect(contexts(messages: history + [continuation, answer]) { true }).to eq(0 => guidance.block, 2 => second.block)
  end

  it 'uses the delivered answer to identify a repeated question after truncation' do
    store
    other_answer = message(role: :assistant, content: 'Check the rollback procedure.')
    second = context_for(text: 'Second hint', fields: reference.merge(exchange_id: 'second'))
    store(messages: [prompt, answer, prompt], reply: other_answer, context: second)
    expect(contexts(messages: [prompt, other_answer, follow_up]) { true }).to eq(0 => second.block)
    expect(contexts(messages: [prompt, answer, follow_up]) { true }).to eq(0 => guidance.block)
    expect(contexts(messages: [prompt, other_answer, prompt]) { true }).to eq(0 => second.block)
    expect(contexts(messages: [prompt, other_answer.with(content: 'edited'), follow_up]) { true }).to be_empty
    expect(contexts(messages: [prompt, follow_up]) { true }).to be_empty
  end

  it 'omits a cold replacement from replay until its own rendered reply is confirmed' do
    receipt = store(submission: 'a' * 64, previous_delivery: true, delivered: false)
    held = described_class.read_snapshot(conversation_id: key, visible_only: true)
    expect(held.messages.map { |row| row[:content] }).to eq([prompt.text])
    expect(described_class.raw_messages(key).map { |row| row[:content] }).to eq([prompt.text, answer.text])
    expect(contexts { true }).to be_empty

    target = { conversation_id: key, generation: receipt[:generation], prompt_id: receipt[:request_messages].last[:id],
               message_id: receipt[:assistant_message][:id] }
    described_class.record_rendered_reply(**target, answer_digest: 'b' * 64)
    expect(described_class.messages(key, visible_only: true)).to eq(held.messages)
    signature = Legion::LLM::Inference::Conversation::ReplayState.signature(message: answer)
    described_class.record_rendered_reply(**target, answer_digest: signature)
    expect(described_class.messages(key, visible_only: true).map { |row| row[:content] }).to eq([prompt.text, answer.text])
    expect(held.messages.map { |row| row[:content] }).to eq([prompt.text])
    expect(contexts { true }).to eq(0 => guidance.block)
  end

  it 'leaves ordinary unconfirmed snapshots alone without a scoped submission' do
    store(owner: 'thread', submission: 'a' * 64, previous_delivery: true, delivered: false)
    store(previous_delivery: true, delivered: false)
    ['thread', key].each do |owner|
      expect(described_class.messages(owner, visible_only: true).map { |row| row[:content] }).to eq([prompt.text, answer.text])
    end
  end

  it 'does not pair an unconfirmed answer with an issued note' do
    store(delivered: false)
    expect(contexts { true }).to be_empty
  end

  it 'retires a delivered context when the answer is deleted, even on a matching replay' do
    receipt = store
    described_class.tombstone_item(conversation_id: key, item_id: receipt[:assistant_message][:id])
    expect(contexts { true }).to be_empty
  end

  it 'supersedes a replayed occurrence in place and leaves older occurrences alone' do
    store
    store(messages: replay, context: context_for(text: 'old', fields: reference.merge(exchange_id: 'second')))
    revised = context_for(text: 'revised', fields: reference.merge(exchange_id: 'third'))
    receipt = store(messages: replay, context: revised)
    expect(receipt[:request_messages]).to be_empty
    expect(contexts(messages: replay + [answer]) { true }).to eq(0 => guidance.block, 2 => revised.block)
  end

  it 'requires a new delivery when a regenerated answer changes its turn context' do
    store
    store(messages: replay, context: context_for(text: 'old', fields: reference.merge(exchange_id: 'second')))
    revised = context_for(text: 'new', fields: reference.merge(exchange_id: 'third'))
    replacement = message(role: :assistant, content: 'A new answer.')
    receipt = store(messages: replay, context: revised, reply: replacement, delivered: false)
    expect(contexts(messages: replay + [answer]) { true }).to eq(0 => guidance.block)
    described_class.record_rendered_reply(
      conversation_id: key, generation: receipt[:generation], prompt_id: receipt[:matched_message_ids].last, message_id: receipt[:assistant_message][:id],
      answer_digest: Legion::LLM::Inference::Conversation::ReplayState.signature(message: replacement)
    )
    expect(contexts(messages: replay + [answer]) { true }).to eq(0 => guidance.block)
    expect(contexts(messages: replay + [replacement]) { true }).to eq(0 => guidance.block, 2 => revised.block)
  end

  it 'drops expired or withdrawn references without resurrecting them on replay' do
    store
    expect(contexts { false }).to be_empty
    expect(contexts { true }).to be_empty
    expect(described_class.messages(key).first[:content]).to eq(prompt.content)
  end

  it 'rechecks the record after validation, including recreation during the callback' do
    store
    result = contexts do
      described_class.tombstone_conversation(conversation_id: key)
      described_class.create_conversation(key)
      true
    end
    expect(result).to be_empty
    expect(contexts { true }).to be_empty
  end

  it 'retires the exact source when deleted or replaced in place' do
    store
    tail = context_for(text: 'Remaining hint', fields: reference.merge(exchange_id: 'next'))
    store(messages: replay, context: tail)
    full = replay + [answer]
    rows = described_class.messages(key)
    described_class.tombstone_item(conversation_id: key, item_id: rows.first[:id])
    expect(contexts(messages: full) { true }).to eq(2 => tail.block)
    rows[2][:content] = 'a replacement'
    described_class.replace(key, rows)
    expect(contexts(messages: full) { true }).to be_empty
  end

  it 'keeps concurrent additions when a compaction snapshot drops an older prompt' do
    store
    tail = context_for(text: 'Remaining hint', fields: reference.merge(exchange_id: 'next'))
    described_class.with_history_snapshot(conversation_id: key) do |snapshot|
      replacement = described_class.prepare_replacement(snapshot: snapshot, messages: [{ role: :system, content: 'Summary' }])
      store(messages: replay, context: tail)
      described_class.commit_replacement(snapshot: snapshot, replacement: replacement)
    end
    expect(contexts(messages: replay + [answer]) { true }).to eq(2 => tail.block)
  end

  it 'keeps a prompt past the recent window until its actual content is curated' do
    Legion::Settings[:llm][:context_curation][:preserve_recent_turns] = 1
    store
    store(messages: replay, context: nil)
    row = described_class.messages(key).first
    snapshot = described_class.read_snapshot(conversation_id: key)
    curator = Legion::LLM::Context::Curator.new(conversation_id: key)
    curator.send(:store_curated, curated_messages: [row], generation: snapshot.generation)
    expect(contexts { true }).to eq(0 => guidance.block)
    curator.send(:store_curated, curated_messages: [row.merge(content: 'Shorter', curated: true)], generation: snapshot.generation)
    expect(contexts { true }).to be_empty
  end

  it 'keeps the original note on an unresolved question about an agreement and rejects an edited reply' do
    question = message(role: :user, content: 'Does this batch meet the agreement?')
    receipt = store(messages: [question])
    curator = Legion::LLM::Context::Curator.new(conversation_id: key)
    curator.send(:store_curated, curated_messages: receipt[:request_messages], generation: receipt[:generation])
    projection = curator.curated_messages(raw_messages: described_class.raw_messages(key))
    expect(projection.map { |row| row[:role] }).to eq(%i[user assistant])
    expect(contexts(messages: [question, answer.with(content: 'Edited.'), follow_up]) { true }).to be_empty
    expect(contexts(messages: [question, answer, follow_up]) { true }).to eq(0 => guidance.block)
    expect(contexts(messages: [question, answer, follow_up]) { false }).to be_empty
    expect(contexts(messages: [question, answer, follow_up]) { true }).to be_empty
    expect(described_class.messages(key).map { |row| row[:content] }).to eq([question.text, answer.text])
  end

  it 'retires a folded exchange even when its raw replay signatures survive' do
    resolved = message(role: :user, content: 'Yes, I understand the release check.')
    receipt = store(messages: [resolved])
    original = receipt[:request_messages].first
    curator = Legion::LLM::Context::Curator.new(conversation_id: key)
    curator.send(:store_curated, curated_messages: [original], generation: receipt[:generation])
    transcript = [resolved, answer, follow_up]
    expect(contexts(messages: transcript) { true }).to eq(0 => guidance.block)
    projection = curator.curated_messages(raw_messages: described_class.raw_messages(key))
    expect(projection.map { |row| row[:role] }).to eq([:system])
    expect(projection.inspect).not_to include('Private release hint')
    expect(contexts(messages: transcript) { true }).to be_empty
  end

  describe 'a verified client tool continuation' do
    let(:call) { tool_pair(id: 'first') }
    let(:second) { tool_pair(id: 'second') }
    let(:pending) do
      Legion::LLM::Inference::Conversation::TurnContext.new(
        block: guidance.block, profile: 'Pending host profile', reference: reference
      )
    end

    def tool_pair(id:)
      action = Legion::Extensions::Llm::Canonical::ToolCall.build(id: id, name: 'lookup', arguments: { area: 'release' }, source: :client)
      [message(role: :assistant, content: '', tool_calls: [action]), message(role: :tool, content: 'checked', tool_call_id: id)]
    end

    def begin_call(context: pending)
      described_class.ingest_turn(conversation_id: key, messages: [prompt], assistant_message: nil,
                                  generated_messages: [], turn_context: context, client_calls: 'first-digest')
    end

    def admission(pair:)
      state = described_class.replay_state(conversation_id: key)
      { prior: state.client_handoff, count: 1, prompt_index: 0, action: pair.first }.freeze
    end

    def continuation(messages:, results:, owner: key)
      described_class.pending_turn_context(conversation_id: owner, messages: messages, client_results: results)
    end

    it 'keeps the unfinished prompt and pending context private through curation' do
      question = message(role: :user, content: 'Does this batch meet our agreement?')
      receipt = described_class.ingest_turn(conversation_id: key, messages: [question], assistant_message: nil,
                                            generated_messages: [], turn_context: pending, client_calls: 'first-digest')
      curator = Legion::LLM::Context::Curator.new(conversation_id: key)
      curator.send(:store_curated, curated_messages: receipt[:request_messages], generation: receipt[:generation])
      projection = curator.curated_messages(raw_messages: described_class.raw_messages(key))
      expect(projection.map { |row| row[:content] }).to eq([question.text])
      results = admission(pair: call)
      history = [question, *call]
      expect(continuation(messages: history, results: results)).to equal(pending)
      expect(continuation(messages: history, results: results, owner: history_key(project: 'other'))).to be_nil
      expect(contexts(messages: history) { true }).to be_empty
      expect(described_class.raw_messages(key).inspect).not_to include('Pending host profile', 'Private release hint')
    end

    it 'stores the requested draft only for its exact pending block and never promotes it to replay' do
      item = { id: 'priority', text: +'Private release hint' }
      options = { block: guidance.block, reference: reference }
      context = Legion::LLM::Inference::Conversation::TurnContext
      expect { context.new(**options, artifact: item.merge(id: 'unknown')) }.to raise_error(ArgumentError)
      expect { context.new(**options, artifact: item.merge(text: 'different work')) }.to raise_error(ArgumentError)
      note = context.new(**options, artifact: item)
      item[:text].replace('edited')
      expect(note.artifact[:text]).to eq('Private release hint')
      expect(note.artifact[:text]).to be_frozen
      store(context: note)
      expect(contexts { true }).to be_empty
      expect(described_class.raw_messages(key).inspect).not_to include('Private release hint')
    end

    it 'keeps the exact context through matched rounds and closes it when the answer completes' do
      begin_call
      first = [prompt, *call]
      receipt = admission(pair: call)
      expect(continuation(messages: first, results: receipt)).to equal(pending)
      expect(continuation(messages: first, results: receipt)).to equal(pending)
      expect(contexts(messages: first) { true }).to be_empty
      described_class.ingest_turn(conversation_id: key, messages: first, assistant_message: nil, generated_messages: [],
                                  client_results: receipt, client_calls: 'next-digest')
      expect(continuation(messages: first, results: receipt)).to be_nil

      next_round = first + second
      next_receipt = admission(pair: second)
      expect(continuation(messages: next_round, results: next_receipt)).to equal(pending)
      edited = [prompt, call.first, call.last.with(content: 'changed'), *second]
      expect(continuation(messages: edited, results: next_receipt)).to be_nil
      expect(continuation(messages: [prompt, *second], results: next_receipt)).to be_nil
      store(messages: next_round, context: nil, client_results: next_receipt)
      expect(continuation(messages: next_round, results: admission(pair: second))).to be_nil
      expect(contexts(messages: next_round + [answer, follow_up]) { true }).to be_empty
      expect(described_class.raw_messages(key).inspect).not_to include('Pending host profile')
    end

    it 'keeps a profile-only projection private and drops it after deletion' do
      profile = Legion::LLM::Inference::Conversation::TurnContext.new(
        block: nil, profile: 'Pending host profile', reference: reference.merge(adjustment_ids: [])
      )
      stored = begin_call(context: profile)
      history = [prompt, *call]
      receipt = admission(pair: call)
      expect(continuation(messages: history, results: receipt)).to equal(profile)
      expect(continuation(messages: history, results: receipt, owner: history_key(owner: 'peer'))).to be_nil
      expect(continuation(messages: history, results: receipt.merge(prior: receipt[:prior].dup))).to be_nil
      expect(continuation(messages: [follow_up, *call], results: receipt)).to be_nil
      expect(continuation(messages: [prompt, *tool_pair(id: 'first')], results: receipt)).to be_nil
      expect(contexts(messages: history) { true }).to be_empty
      described_class.tombstone_item(conversation_id: key, item_id: stored[:request_messages].first[:id])
      expect(continuation(messages: history, results: receipt)).to be_nil
    end
  end
end
