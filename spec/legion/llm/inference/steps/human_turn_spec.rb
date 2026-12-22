# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::Steps::HumanTurn do
  let(:gaia) { Module.new }
  let(:owner) { { type: :human, principal_id: 'human-01', identity: 'display' } }
  let(:message) { { role: :user, content: 'Check the report.' } }
  let(:observations) { [] }
  let(:thread_id) { SecureRandom.uuid }

  before do
    stub_const('Legion::Gaia', gaia)
    allow(gaia).to receive(:started?).and_return(true)
    allow(gaia).to receive(:excluded_turn?) do |metadata:|
      !metadata.fetch(:metadata, {}).is_a?(Hash) || metadata[:sensitive] || metadata[:private] || Array(metadata[:tags]).include?('partner:other')
    end
    allow(gaia).to receive(:observe_turn) do |**turn|
      observations << turn
      { observed: true, context_key: 'global' }
    end
    allow(gaia).to receive(:advise).and_return({})
    allow(gaia).to receive(:observe_from_pipeline)
  end

  def build_executor(messages: [message], body: {}, env: {}, principal: owner, conversation: thread_id, metadata: nil, **)
    body = body.merge(messages: messages, conversation_id: conversation)
    metadata ||= described_class.origin(body: body, env: env, current: messages.last)
    request = Legion::LLM::Inference::Request.build(
      messages: messages, conversation_id: conversation, metadata: metadata, caller: { source: 'api', requested_by: principal }, **
    )
    Legion::LLM::Inference::Executor.new(request)
  end

  it 'sends only the final canonical text with the verified principal, never a claimed owner or project' do
    body = { request_id: 'event-1', caller: { context: { project: 'fake' }, requested_by: { principal_id: 'forged' } } }
    latest = { role: 'user', content: [{ type: :text, text: 'Ahora ' }, { type: :text, text: 'comprueba.' }] }
    executor = build_executor(messages: [message, { role: 'assistant', content: 'old answer' }, latest], body: body)
    expect(executor.request.metadata).not_to have_key(:human_turn)
    executor.step_human_turn
    expect(observations).to contain_exactly(hash_including(identity: 'human-01', content: 'Ahora comprueba.',
                                                           exchange_id: 'event-1', project: nil, conversation_id: thread_id,
                                                           event_key: match(/\A[0-9a-f]{64}\z/)))
  end

  it 'accepts an ordinary first message without special headers or client IDs' do
    stub_native_provider
    executor = build_executor(conversation: nil)
    executor.call
    expect(observations.one?).to be(true)
    expect(observations.first[:conversation_id]).to eq(executor.request.conversation_id)
    expect(observations.first[:exchange_id]).not_to be_empty
  end

  it 'accepts a CLI user after a system prefix and a verified follow-up after a generated turn' do
    intro = { role: :system, content: 'CLI instructions' }
    body = { caller: { source: 'cli', client: 'legion-chat' } }
    executor = build_executor(messages: [intro, message], body: body)
    executor.step_human_turn
    expect(observations.map { |row| row[:content] }).to eq([message[:content]])

    previous = { role: :assistant, content: 'First answer' }
    script = { role: :user, content: 'scripted request' }
    history = [intro, message, previous, script]
    generated = build_executor(messages: history, body: { caller: { source: 'internal', client: 'legion-chat' } })
    generated.step_human_turn
    conversation = Legion::LLM::Inference::Conversation
    key = conversation.history_key(request: generated.request)
    response = Legion::Extensions::Llm::Canonical::Message.build(role: :assistant, content: 'Automated response')
    conversation.ingest_turn(conversation_id: key, messages: generated.request.messages, generated_messages: [], assistant_message: response)
    build_executor(messages: history + [response, message], body: body).step_human_turn
    expect(observations.map { |row| row[:content] }).to eq([message[:content], message[:content]])
    expect(observations.map { |row| row[:event_key] }.uniq.length).to eq(2)
  end

  it 'respects the conversation selected by the translator, including an explicit nil' do
    env = { 'HTTP_THREAD_ID' => 'unrelated-thread', 'HTTP_X_LEGION_CONVERSATION_ID' => 'wrong-header' }
    body = { conversation_id: 'wrong-body', request_id: 'submission' }
    [nil, 'accepted'].each do |id|
      marker = described_class.origin(body: body, env: env, current: message, conversation: id)
      build_executor(metadata: marker, conversation: id).step_human_turn
    end
    expect(observations.first[:conversation_id]).to eq(observations.first[:event_key])
    expect(observations.last[:conversation_id]).to eq('accepted')
  end

  describe 'Responses turn metadata' do
    let(:headers) { { 'HTTP_THREAD_ID' => thread_id, 'HTTP_SESSION_ID' => 'session-a', 'HTTP_X_CLIENT_REQUEST_ID' => thread_id } }
    let(:turn) { { thread_id: thread_id, session_id: 'session-a', turn_id: 'turn-one', request_kind: 'turn' } }
    let(:items) do
      [{ role: 'developer', content: 'System setup' }, { role: 'assistant', content: 'Older answer' },
       { type: 'message', role: 'user', content: [{ type: 'input_text', text: message[:content] }] }]
    end

    def observe_metadata(header:, copy: nil, env: headers)
      body = { input: items }
      body[:client_metadata] = { 'x-codex-turn-metadata': copy } if copy
      env = env.merge('HTTP_X_CODEX_TURN_METADATA' => header) if header
      origin = described_class.origin(body: body, env: env, current: items.last, conversation: thread_id)
      executor = build_executor(messages: [items[1], message], metadata: origin)
      expect(executor.request.metadata).to be_empty
      executor.step_human_turn
    end

    it 'uses a matching occurrence only for replay identity, separately from the owner and request IDs' do
      raw = Legion::JSON.dump(turn)
      observe_metadata(header: raw, copy: raw)
      observe_metadata(header: nil, copy: raw)
      observe_metadata(header: Legion::JSON.dump(turn.merge(turn_id: 'turn-two')))
      expect(observations.size).to eq(3)
      expect(observations.first[:event_key]).to eq(observations[1][:event_key])
      expect(observations.last[:event_key]).not_to eq(observations.first[:event_key])
      expect(observations.map { |row| row[:identity] }.uniq).to eq(['human-01'])
      expect(observations.to_s).not_to match(/session-a|turn-one|turn-two|Older answer/)
    end

    it 'rejects mismatches, malformed metadata, background jobs and subagent calls' do
      [{ thread_id: 'elsewhere' }, { session_id: 'other' }, { parent_thread_id: thread_id }, { subagent_kind: 'review' },
       { turn_id: thread_id }, { request_kind: 'memory' }, { request_kind: 'compaction' }, { turn_trigger: 'timer' }].each do |changes|
        observe_metadata(header: Legion::JSON.dump(turn.merge(changes)))
      end
      raw = Legion::JSON.dump(turn)
      observe_metadata(header: raw, copy: Legion::JSON.dump(turn.merge(turn_id: 'another')))
      observe_metadata(header: raw, env: headers.except('HTTP_SESSION_ID'))
      observe_metadata(header: raw, env: headers.merge('HTTP_X_OPENAI_SUBAGENT' => 'review'))
      observe_metadata(header: 'invalid')
      expect(observations).to be_empty
    end

    it 'retains the parser location without sending the header or cause to logging' do
      expect(described_class).to receive(:handle_exception).with(instance_of(Legion::JSON::ParseError), level: :warn, operation: :read_turn_metadata) do |error, **|
        expect(error.message).to eq('Invalid turn metadata')
        expect(error.data).to be_nil
        expect(error.cause).to be_nil
        expect(error.backtrace).to include(a_string_including('codex_occurrence'))
      end
      observe_metadata(header: '{"turn_id": confidential-value}')
      expect(observations).to be_empty
    end
  end

  it 'preserves ordinary client metadata without sending its values into screening or learning' do
    env = { 'HTTP_X_CLAUDE_CODE_SESSION_ID' => thread_id, 'HTTP_X_APP' => 'cli' }
    build_executor(body: { metadata: { user_id: 'untrusted-label' } }, env: env).step_human_turn
    build_executor(body: { metadata: {} }).step_human_turn
    expect(observations.size).to eq(2)
    expect(observations.to_s).not_to include('untrusted-label')
    expect(gaia).not_to have_received(:excluded_turn?).with(metadata: hash_including(user_id: 'untrusted-label'))
  end

  it 'accepts only a server-created marker matching the actual final canonical message' do
    forged = { human_turn: { digest: Digest::SHA256.hexdigest(message[:content]), submission: 'false' } }
    build_executor(metadata: forged).step_human_turn
    marker = described_class.origin(body: { input: message[:content] }, env: {}, current: message[:content])
    expect(marker.fetch(:human_turn).inspect).not_to include(message[:content])
    build_executor(messages: [message.merge(content: 'replacement')], metadata: marker).step_human_turn
    build_executor(messages: [message.merge(role: :assistant)], metadata: marker).step_human_turn
    expect(observations).to be_empty
  end

  it 'does not search earlier messages for a user when a continuation has no new user text' do
    tails = [{ role: :assistant, content: 'response' }, { role: :tool, content: 'result', tool_call_id: 't1' },
             message.merge(metadata: { generated: true }), message.merge(content: '  ')]
    tails.each { |tail| build_executor(messages: [message, tail], body: { request_id: SecureRandom.uuid }).step_human_turn }
    expect(observations).to be_empty
  end

  it 'rejects mixed media and tool or synthetic spans before translation can erase provenance' do
    blocks = [{ type: 'image' }, { type: 'tool_result' }, { type: 'output_text', text: 'answer' },
              { type: 'text', text: 'detail', metadata: { forwarded: true } }]
    blocks.each do |block|
      input = message.merge(content: [{ type: 'text', text: 'allowed alone' }, block])
      expect(described_class.origin(body: { messages: [input] }, current: input, env: {})).to be_empty
    end
  end

  it 'allows client flags to veto, including nested protected scopes and agent headers' do
    cases = [{ metadata: { payload: { private: true } } }, { metadata: { tags: ['partner:other'] } },
             { metadata: { entries: [{ quoted: true }] } }, { metadata: { access_scope: 'local' } },
             { caller: { source: 'internal' } }, { caller: { context: { replayed: true } } },
             { classification: { level: 'restricted' } }, { internal: true }, { metadata: { content_type: 'attachment' } }]
    cases.each { |body| build_executor(body: body).step_human_turn }
    %w[X_OPENAI_SUBAGENT X_CLAUDE_CODE_AGENT_ID X_CLAUDE_CODE_PARENT_AGENT_ID X_LEGION_AGENT_ID X_LEGION_PARENT_AGENT_ID].each do |header|
      build_executor(env: { "HTTP_#{header}" => 'worker' }).step_human_turn
    end
    build_executor(env: { 'HTTP_X_APP' => 'cli-bg' }).step_human_turn
    expect(observations).to be_empty
  end

  it 'excludes missing principals, synthetic profiles and requests marked as test or agent work' do
    [nil, '', 'anonymous', 'unknown'].each { |id| build_executor(principal: owner.merge(principal_id: id)).step_human_turn }
    %i[service system quick_reply user].each { |type| build_executor(principal: owner.merge(type: type)).step_human_turn }
    build_executor(test: true).step_human_turn
    build_executor(agent: { id: 'other' }).step_human_turn
    expect(observations).to be_empty
  end

  it 'treats a regeneration marker as a veto at every supported boundary' do
    [{ regenerated: true }, { client_metadata: { regenerated: true } }, { caller: { context: { regenerated: true } } }].each do |body|
      build_executor(body: body.merge(request_id: SecureRandom.uuid)).step_human_turn
    end
    build_executor(messages: [message.merge(regenerated: true)]).step_human_turn
    build_executor(messages: [message.merge(content: [{ type: 'text', text: 'Retry', metadata: { regenerated: true } }])]).step_human_turn
    expect(observations).to be_empty
  end

  it 'admits the initial delta and withholds a retry unless it has a separate occurrence' do
    first = build_executor(history_mode: :delta)
    first.step_human_turn
    conversation = Legion::LLM::Inference::Conversation
    conversation.ingest_turn(conversation_id: conversation.history_key(request: first.request), messages: first.request.messages,
                             generated_messages: [], assistant_message: nil, history_mode: :delta)
    build_executor(history_mode: :delta).step_human_turn
    expect(observations.size).to eq(1)
    build_executor(history_mode: :delta, body: { request_id: 'new-action' }).step_human_turn
    expect(observations.size).to eq(2)
  end

  it 'keeps inference available with an absent or older host that lacks the public exclusion contract' do
    legacy = Module.new
    allow(legacy).to receive(:started?).and_return(true)
    allow(legacy).to receive(:observe_turn)
    stub_const('Legion::Gaia', legacy)
    build_executor.step_human_turn
    expect(legacy).not_to have_received(:observe_turn)
    hide_const('Legion::Gaia')
    expect { build_executor.step_human_turn }.not_to raise_error
  end

  it 'runs admission after authorization, classification and billing, before advisory or provider dispatch' do
    steps = Legion::LLM::Inference::Executor::PRE_PROVIDER_STEPS
    expect(steps.index(:human_turn)).to be > steps.index(:billing)
    expect(steps.index(:human_turn)).to be < steps.index(:gaia_advisory)
    %i[rbac classification billing].each do |step|
      executor = build_executor
      error = Legion::LLM::PipelineError.new('declined', step: step)
      allow(executor).to receive(:"step_#{step}").and_raise(error)
      expect { executor.call }.to raise_error(Legion::LLM::PipelineError, /declined/)
    end
    expect(observations).to be_empty
  end

  it 'withholds classified content even when the original input has a valid origin' do
    executor = build_executor
    executor.enrichments['classification:scan'] = { contains_pii: true }
    executor.step_human_turn
    build_executor(classification: { level: :confidential }).step_human_turn
    expect(observations).to be_empty
  end

  it 'admits once during stream preflight and never re-admits on a provider retry or stream start' do
    stub_native_provider
    executor = build_executor(stream: true, body: { request_id: 'stream-1' })
    executor.stream_preflight!
    expect(observations.one?).to be(true)
    expect { |sink| executor.call_stream(&sink) }.to yield_control.at_least(:once)
    executor.step_human_turn
    expect(observations.one?).to be(true)
  end

  it 'assigns a stable occurrence to a message despite a transport retry and no explicit conversation' do
    item = message.merge(id: 'item-1')
    %w[attempt-1 attempt-2].each do |id|
      build_executor(messages: [item], conversation: nil, body: { request_id: id }).step_human_turn
    end
    expect(observations.map { |entry| entry.values_at(:conversation_id, :exchange_id, :event_key) }.uniq.size).to eq(1)
    expect(observations.first[:exchange_id]).to eq('item-1')
  end

  it 'distinguishes independently identified repeated submissions without mixing people or projects' do
    %w[first second].each { |id| build_executor(body: { request_id: id }).step_human_turn }
    build_executor(body: { request_id: 'first' }, principal: owner.merge(principal_id: 'human-02')).step_human_turn
    build_executor(body: { request_id: 'first' }, principal: owner.merge(project: 'north')).step_human_turn
    expect(observations.map { |entry| entry[:event_key] }.uniq.length).to eq(4)
  end

  it 'recognizes a new occurrence after an acknowledged answer and withholds truncated replay or cold imported history' do
    env = { 'HTTP_THREAD_ID' => thread_id, 'HTTP_X_CLIENT_REQUEST_ID' => thread_id }
    first = build_executor(env: env)
    first.step_human_turn
    answer = { role: :assistant, content: 'Checked.' }
    replay = [message, answer, message]
    build_executor(messages: replay, env: env).step_human_turn
    expect(observations.size).to eq(1)

    conversation = Legion::LLM::Inference::Conversation
    key = conversation.history_key(request: first.request)
    response = Legion::Extensions::Llm::Canonical::Message.build(**answer)
    conversation.ingest_turn(conversation_id: key, messages: first.request.messages, generated_messages: [], assistant_message: response)
    second = build_executor(messages: replay, env: env)
    second.step_human_turn
    expect(observations.size).to eq(2)
    expect(observations.map { |entry| entry[:exchange_id] }.uniq.size).to eq(2)
    conversation.ingest_turn(conversation_id: key, messages: second.request.messages, generated_messages: [], assistant_message: response)
    build_executor(messages: replay, env: env).step_human_turn
    build_executor(messages: replay.last(2), env: env).step_human_turn
    build_executor(messages: [message], env: env).step_human_turn
    expect(observations.size).to eq(2)
  end

  it 'allows an otherwise unthreaded reply only when GAIA binds it to the same principal and project' do
    allow(gaia).to receive(:response_conversation).with(identity: 'human-01', response_id: 'reply-1', project: nil).and_return(nil, 'trusted-thread')
    2.times { build_executor(conversation: nil, body: { previous_response_id: 'reply-1' }).step_human_turn }
    expect(observations).to contain_exactly(hash_including(conversation_id: 'trusted-thread', in_reply_to: 'reply-1'))
  end

  it 'never uses a foreign reply to authorize imported history or to bind an independent submission' do
    allow(gaia).to receive(:response_conversation).and_return('different-thread')
    body = { in_reply_to: 'foreign-response' }
    build_executor(body: body, messages: [message, { role: :assistant, content: 'answer' }, message]).step_human_turn
    build_executor(body: body.merge(request_id: 'independent')).step_human_turn
    expect(observations).to contain_exactly(hash_including(conversation_id: thread_id, exchange_id: 'independent', in_reply_to: nil))
  end

  it 'binds an idempotent submission without an explicit conversation to one scoped occurrence' do
    env = { 'HTTP_IDEMPOTENCY_KEY' => 'fresh-submission' }
    2.times { build_executor(conversation: nil, env: env).step_human_turn }
    expect(observations.map { |entry| entry.values_at(:conversation_id, :exchange_id, :event_key) }.uniq.size).to eq(1)
    expect(observations.first[:exchange_id]).to eq('fresh-submission')
  end

  it 'permits a repeat advisory only when the persisted receipt verifies the same turn' do
    allow(gaia).to receive(:advisory_current?).and_return(true)
    duplicate = { observed: false, reason: :duplicate, context_key: 'global' }
    allow(gaia).to receive(:observe_turn).and_return(duplicate, duplicate.merge(same_turn: true))
    2.times do
      executor = build_executor
      executor.step_human_turn
      executor.step_gaia_advisory
    end
    expect(gaia).to have_received(:advise).once
  end

  it 'restores outer context after nested structured service inference without re-admitting the generated prompt' do
    Legion::Extensions::Llm::Inventory::Registry.reset!
    SsotV3SnapshotFactory.activate(
      provider_family: 'vllm', instance_id: 'primary',
      callable: SsotStubCallable.new(content: '{}', input_tokens: 1, output_tokens: 1, tool_calls: []),
      drafts: [SsotV3SnapshotFactory.offering_draft(model: SSOT_TEST_MODEL, tier: :local, supported: %i[chat count_tokens],
                                                    capabilities: { tools: :supported, structured_output: :supported }, context: 200_000)]
    )
    allow(gaia).to receive(:observe_turn) do |**turn|
      observations << turn
      output = Legion::LLM.structured(messages: [{ role: :user, content: 'review internally' }], schema: { type: :object },
                                      caller: { requested_by: { type: :service, identity: 'gaia:mind' } })
      expect(output[:valid]).to be(true)
      { observed: true }
    end
    context = { legion_llm_in_pipeline: true, legion_log_request_id: 'external', legion_log_conv_id: thread_id,
                legion_log_exchange_id: 'exchange', legion_log_chain_id: 'chain' }
    old = context.to_h { |field, _value| [field, Thread.current[field]] }
    context.each { |field, value| Thread.current[field] = value }
    build_executor.step_human_turn
    expect(context.keys.to_h { |field| [field, Thread.current[field]] }).to eq(context)
    expect(observations.map { |row| row[:content] }).to eq([message[:content]])
  ensure
    old&.each { |field, value| Thread.current[field] = value }
  end
end
