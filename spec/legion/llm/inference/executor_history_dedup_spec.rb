# frozen_string_literal: true

require 'spec_helper'

# Part 3: history double-send. For a client-managed conversation the client
# resends the full history in @request.messages every turn, AND
# step_context_load loads the server-side stored copy into
# @enrichments['context:conversation_history'], which EnrichmentInjector then
# folds into the system prompt as "Prior conversation history" text — sending
# the same turns to the provider twice. step_context_load must store into the
# enrichment only the messages NOT already present in @request.messages.
RSpec.describe Legion::LLM::Inference::Executor, 'conversation history dedup' do
  let(:conv_id) { 'conv-dedup-1' }
  let(:client_messages) do
    [
      { role: :user,      content: 'first question' },
      { role: :assistant, content: 'first answer' },
      { role: :user,      content: 'second question' }
    ]
  end
  let(:request) do
    Legion::LLM::Inference::Request.build(
      messages:        client_messages,
      conversation_id: conv_id,
      routing:         { provider: :vllm, model: 'gemma-12b-it' }
    )
  end
  let(:executor) { described_class.new(request) }

  before do
    Legion::LLM::Inference::Conversation.reset!
    Legion::Settings[:llm][:context_curation][:enabled] = false
    Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = false
    Legion::Settings[:llm][:conversation][:auto_compact] = false
    allow(Legion::LLM::Router).to receive(:routing_enabled?).and_return(true)
    allow(Legion::LLM::Audit).to receive(:emit_prompt)
    executor.instance_variable_set(:@enrichments, {})
  end

  context 'when the client resends the full history it already sent' do
    before do
      client_messages.each { |message| Legion::LLM::Inference::Conversation.append(conv_id, **message) }
    end

    it 'does not re-inject the already-present history into the system prompt' do
      executor.send(:step_context_load)
      injected = executor.instance_variable_get(:@enrichments)['context:conversation_history']
      expect(Array(injected)).to be_empty
    end
  end

  context 'when the same human submission is retried' do
    let(:conversation) { Legion::LLM::Inference::Conversation }
    let(:principal) { { type: :human, principal_id: 'person', project: 'one' } }

    def submission(key:, text: 'Repeat this question.', history: [], mode: :replay, owner: principal, **)
      messages = [*history, { role: :user, content: text }]
      body = { conversation_id: conv_id, messages: messages }
      origin = Legion::LLM::Inference::Steps::HumanTurn.origin(
        body: body, current: messages.last, env: { 'HTTP_IDEMPOTENCY_KEY' => key }
      )
      input = Legion::LLM::Inference::Request.build(
        conversation_id: conv_id, messages: messages, history_mode: mode, caller: { requested_by: owner }, metadata: origin
      )
      described_class.new(input)
    end

    def load_submission(run:, **)
      run.send(:step_context_load)
      Array(run.enrichments['context:conversation_history']).map { |row| row[:content] }
    end

    def remember_submission(run:, reply:, **)
      load_submission(run: run)
      run.instance_variable_set(:@raw_response, Legion::Extensions::Llm::Canonical::Response.build(text: reply))
      run.send(:step_context_store)
    end

    %i[delta replay].each do |mode|
      it "omits the exact submitted pair before the transport write without hiding equal text under a different ID, mode=#{mode}" do
        original = submission(key: 'stable', mode: mode)
        remember_submission(run: original, reply: 'First answer.')
        key = conversation.history_key(request: original.request)
        rows = conversation.messages(key)
        expect(rows.map { |row| row[:content] }).to eq(['Repeat this question.', 'First answer.'])
        expect(rows.any? { |row| row.key?(:submission) }).to be(false)
        expect(load_submission(run: submission(key: 'stable', mode: mode))).to be_empty
        expect(load_submission(run: submission(key: 'another', mode: mode))).to eq(['Repeat this question.', 'First answer.'])
        expect(load_submission(run: submission(key: 'stable', text: 'Edited question.', mode: mode))).to eq(['Repeat this question.', 'First answer.'])
        expect(load_submission(run: submission(key: 'stable', mode: mode, owner: principal.merge(project: 'other')))).to be_empty
        expect(conversation.messages(key)).to eq(rows)
      end
    end

    it 'keeps an unrelated occurrence with the same wording and respects a re-sent prefix' do
      remember_submission(run: submission(key: 'first'), reply: 'Earlier response.')
      remember_submission(run: submission(key: 'second'), reply: 'Later response.')
      expect(load_submission(run: submission(key: 'first'))).to eq(['Repeat this question.', 'Later response.'])
      expect(load_submission(run: submission(key: 'second'))).to eq(['Repeat this question.', 'Earlier response.'])
      prefix = [{ role: :user, content: 'Repeat this question.' }, { role: :assistant, content: 'Earlier response.' }]
      expect(load_submission(run: submission(key: 'second', history: prefix))).to be_empty
    end

    it 'keeps just the confirmed answer for a later request, even if the last network attempt never finished delivery' do
      first = submission(key: 'same-id')
      remember_submission(run: first, reply: 'Delivered answer.')
      key = conversation.history_key(request: first.request)
      generation = conversation.read_snapshot(conversation_id: key).generation
      prompt, answer = conversation.replay_state(conversation_id: key).latest_pair
      conversation.record_rendered_reply(conversation_id: key, generation: generation, prompt_id: prompt[:message_id],
                                         message_id: answer[:message_id], answer_digest: answer[:signature])
      remember_submission(run: submission(key: 'same-id'), reply: 'Undelivered retry.')
      expect(load_submission(run: submission(key: 'same-id'))).to be_empty
      expect(load_submission(run: submission(key: 'new-id'))).to eq(['Repeat this question.', 'Delivered answer.'])

      # Curator can remove the first occurrence of the duplicate prompt.
      # The confirmed reply then has no parent in the projection.
      retained = conversation.messages(key).drop(1)
      compacted = submission(key: 'new-id')
      allow(compacted).to receive(:context_history_projection).and_return(messages: retained)
      expect(load_submission(run: compacted)).to eq(['Repeat this question.', 'Undelivered retry.'])
      orphan = submission(key: 'new-id')
      allow(orphan).to receive(:context_history_projection).and_return(messages: [retained.first, retained.last])
      expect(load_submission(run: orphan)).to be_empty
      expect(conversation.messages(key).size).to eq(4)
    end
  end

  context 'when the server holds turns the client did NOT resend (server-managed)' do
    let(:client_messages) { [{ role: :user, content: 'latest only' }] }
    let(:stored) do
      [
        { role: :user,      content: 'old turn 1', created_at: Time.now },
        { role: :assistant, content: 'old answer 1', created_at: Time.now },
        { role: :user,      content: 'latest only', created_at: Time.now }
      ]
    end

    before do
      stored.each { |message| Legion::LLM::Inference::Conversation.append(conv_id, **message) }
    end

    it 'still injects the prior turns the client omitted' do
      executor.send(:step_context_load)
      injected = Array(executor.instance_variable_get(:@enrichments)['context:conversation_history'])
      contents = injected.map { |m| m[:content] || m['content'] }

      expect(contents).to include('old turn 1', 'old answer 1')
      expect(contents).not_to include('latest only')
    end
  end
end
