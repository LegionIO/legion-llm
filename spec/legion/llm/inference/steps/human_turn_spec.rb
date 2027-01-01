# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/api/anthropic/reply'
require 'legion/llm/api/client_translators/openai_responses'
require 'legion/llm/api/openai/reply'
require 'legion/llm/api/response_delivery'
require 'legion/llm/api/stream_assembler'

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

  it 'keeps the original canonical input intact and keys equivalent reminders to the same occurrence' do
    allow(gaia).to receive(:advisory_current?).and_return(true)
    Legion::Settings[:llm][:gaia][:advisory_enabled] = true
    2.times do |i|
      text = "<system-reminder>Clock #{i}</system-reminder>\n#{message[:content]}"
      executor = build_executor(messages: [message.merge(content: text)])
      executor.step_human_turn
      executor.step_gaia_advisory
      expect(executor.request.messages.last.text).to eq(text)
    end
    expect(observations.map { |row| row[:content] }).to eq([message[:content]] * 2)
    expect(observations.map { |row| row[:event_key] }.uniq.size).to eq(1)
    expect(gaia).to have_received(:advise).twice.with(hash_including(messages: [have_attributes(text: message[:content])]))
  end

  it 'never accepts reminders alone, malformed wrappers or ambiguous inline fragments as learning evidence' do
    reminder = '<system-reminder>Machine annotation.</system-reminder>'
    [reminder, "<system-reminder>#{reminder}Other", '<system-reminder>Unclosed.', "One. #{reminder} Two.", '</system-reminder>Unmatched.'].each do |text|
      build_executor(messages: [message.merge(content: text)], body: { request_id: 'new' }).step_human_turn
    end
    expect(observations).to be_empty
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

  it 'uses the same eligibility rules on the current user and on an earlier message before translation loses markers' do
    markers = [{ sidechain: true }, { metadata: { sidechain: true } }, { phase: 'commentary' }, { phase: 'reasoning' },
               { name: 'review-worker' }, { refusal: 'Unavailable.' }, { reasoning_content: 'internal' }, { thinking: 'internal' }]
    markers.each do |fields|
      [message.merge(fields), message.merge(content: [{ type: 'text', text: message[:content], **fields }])].each do |item|
        body = { messages: [item], request_id: 'independent', conversation_id: thread_id }
        marker = described_class.origin(body: body, current: item, env: {})
        expect(marker).to be_empty
        build_executor(messages: [message], metadata: marker).step_human_turn
      end
    end
    expect(observations).to be_empty
    build_executor(messages: [message.merge(sidechain: false)], body: { request_id: 'fresh' }).step_human_turn
    expect(observations).to contain_exactly(include(content: message[:content]))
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

  it 'performs no extra history lookup when the host ignores the block' do
    expect(Legion::LLM::Inference::Conversation).not_to receive(:replay_state)
    history = [message, { role: :assistant, content: 'First answer.' }]
    build_executor(messages: history + [message], body: { request_id: 'independent' }).step_human_turn
    expect(observations).to contain_exactly(hash_including(content: message[:content]))
  end

  it 'summarizes the human step once with native context and no message or tool text' do
    executor = build_executor(id: 'request', body: { request_id: 'submission' })
    logger = instance_double(Legion::Logging::TaggedLogger)
    lines = []
    allow(logger).to receive(:unknown).with(no_args) { |&message| lines << message.call }
    allow(executor).to receive(:log).and_return(logger)
    executor.step_human_turn
    expect(lines.first).to include('action=observe_turn status=start', 'occurrence=submission', "input_bytes=#{message[:content].bytesize}")
    expect(lines.last).to include('action=admission role=user origin=human outcome=observed', "request_id=request conversation_id=#{thread_id} exchange_id=submission",
                                  'reason=accepted', 'prior_messages=0', 'duration_ms=')

    tool = build_executor(messages: [{ role: :tool, content: 'result', tool_call_id: 'unmatched' }], id: 'second')
    allow(tool).to receive(:log).and_return(logger)
    tool.step_human_turn
    expect(lines.last).to include('action=admission role=tool origin=tool outcome=skipped', "request_id=second conversation_id=#{thread_id}", 'reason=unlinked_tool_results')
    expect(lines.size).to eq(3)
    expect(lines.join).not_to include(message[:content], 'content=result')
    expect(observations.size).to eq(1)
  end

  describe 'recent context requested by GAIA' do
    let(:answer) { { role: :assistant, content: 'The inventory report is ready.' } }
    let(:follow_up) { { role: :user, content: '¿Y el otro?' } }
    let(:limits) { { max_messages: 6, max_bytes: 8192 } }
    let(:contexts) { [] }
    let(:journal) { Legion::LLM::Inference::Conversation }

    before do
      allow(gaia).to receive(:observe_turn) do |**turn, &history|
        observations << turn
        contexts << history.call(**limits)
        { observed: true }
      end
    end

    context 'when GAIA explicitly requests one human candidate after restart' do
      let(:limits) { { max_messages: 1, max_bytes: message[:content].bytesize, cold_human: true } }
      let(:fresh) { { request_id: 'new-action' } }

      it 'offers only the prior human input for scoped validation without observing the replay or returning assistant content' do
        prior = message.merge(content: "<system-reminder>Machine note.</system-reminder>\n#{message[:content]}")
        executor = build_executor(messages: [prior, answer, follow_up], body: fresh)
        executor.step_human_turn
        expect(observations).to contain_exactly(include(content: follow_up[:content], cold_human: true))
        expect(contexts).to eq([[message]])
        expect(contexts.first).to be_frozen
        expect(contexts.first.first[:content]).to be_frozen
        expect(executor.request.messages.first.text).to eq(prior[:content])
      end

      it 'preserves warm callback behavior and rejects an unproven current turn, a delta or a request over budget' do
        replay = [message, answer, follow_up]
        build_executor(messages: replay).step_human_turn
        expect(observations).to be_empty
        build_executor(messages: replay, body: fresh, history_mode: :delta).step_human_turn
        limits[:max_bytes] -= 1
        build_executor(messages: replay, body: fresh).step_human_turn
        limits.merge!(max_bytes: 256, max_messages: 2)
        build_executor(messages: replay, body: fresh).step_human_turn
        limits.delete(:cold_human)
        limits[:max_messages] = 1
        build_executor(messages: replay, body: fresh).step_human_turn
        expect(contexts).to eq([[], [], [], []])
      end

      it 'rejects raw flags, changed text and intervening tool rows even if translation removed them' do
        mixed = [{ type: 'text', text: message[:content] }, { type: 'tool_result', tool_use_id: 'fixture', content: 'tool output' }]
        variants = [
          [message.merge(metadata: { private: true }), answer],
          [message.merge(generated: true), answer],
          [message.merge(name: 'helper'), answer],
          [message.merge(content: 'Changed question.'), answer],
          [message.merge(content: mixed), answer],
          [message, { role: :tool, tool_call_id: 'fixture', content: 'Tool output.' }, answer],
          [message, answer.merge(tool_calls: [{ id: 'fixture', name: 'lookup', arguments: {} }])]
        ]
        variants.each do |rows|
          body = fresh.merge(conversation_id: thread_id, messages: rows + [follow_up])
          marker = described_class.origin(body: body, current: follow_up, env: {})
          build_executor(messages: [message, answer, follow_up], metadata: marker).step_human_turn
        end
        expect(contexts).to eq(Array.new(variants.length) { [] })
      end

      it 'offers a linked rendering for receipt comparison only within the requested limit' do
        allow(gaia).to receive(:response_conversation).and_return(thread_id)
        body = fresh.merge(in_reply_to: 'reply')
        limits[:max_bytes] = answer[:content].bytesize
        build_executor(messages: [message, answer, follow_up], body: body).step_human_turn
        expect(contexts.last).to eq([answer])
        expect(observations.last).to include(content: follow_up[:content], in_reply_to: 'reply')

        limits[:max_bytes] -= 1
        build_executor(messages: [message, answer, follow_up], body: body).step_human_turn
        expect(contexts.last).to be_empty
      end

      it 'declines a changed, private or deleted rendering even with a known reply ID' do
        allow(gaia).to receive(:response_conversation).and_return(thread_id)
        limits[:max_bytes] = 256
        body = fresh.merge(in_reply_to: 'reply', conversation_id: thread_id)
        [answer.merge(content: 'Different.'), answer.merge(metadata: { private: true })].each do |prior|
          marker = described_class.origin(body: body.merge(messages: [message, prior, follow_up]), current: follow_up, env: {})
          build_executor(messages: [message, answer, follow_up], metadata: marker).step_human_turn
        end
        key = journal.history_key(request: build_executor.request)
        journal.append(key, role: :user, content: message[:content])
        journal.tombstone_conversation(conversation_id: key)
        build_executor(messages: [message, answer, follow_up], body: body).step_human_turn
        expect(contexts).to eq([[], [], []])
      end

      it 'never overrides a local journal or a deleted conversation' do
        replay = [message, answer, follow_up]
        key = journal.history_key(request: build_executor.request)
        journal.append(key, role: :user, content: 'Existing input.')
        build_executor(messages: replay, body: fresh).step_human_turn
        journal.tombstone_conversation(conversation_id: key)
        build_executor(messages: replay, body: fresh).step_human_turn
        expect(contexts).to eq([[], []])
      end

      it 'requires a completed assistant boundary without adopting any of its content' do
        %w[incomplete in_progress failed cancelled completed].each do |status|
          build_executor(messages: [message, answer.merge(status: status), follow_up], body: fresh).step_human_turn
          expect(contexts.last).to eq(status == 'completed' ? [message] : [])
        end
        expect(observations.size).to eq(5)
      end
    end

    def remember(messages: [message], response: answer, rendered: response[:content], status: 200, body: {}, wire_id: 'visible', stream: false, metadata: nil, **)
      stub_native_provider(content: response[:content])
      executor = build_executor(messages: messages, body: { request_id: SecureRandom.uuid }.merge(body), metadata: metadata)
      before = observations.size
      executor.call
      expect(observations.size).to eq(before) if messages.last[:role] == :tool
      delivery = Legion::LLM::API::ResponseDelivery
      env = { 'rack.response_finished' => [] }
      json = Legion::JSON.dump({ id: wire_id, text: rendered })
      record = -> { delivery.rendered!(env: env, executor: executor, response_id: wire_id) { rendered } }
      if stream
        wire = Enumerator.new do |output|
          output << "data: #{json}\n\n"
          record.call
        end
      else
        record.call
        wire = [json]
      end
      output = delivery.wrap(env: env, body: wire)
      output.each { |part| expect(part).not_to be_empty }
      output.close
      key = journal.history_key(request: executor.request)
      pending = journal.replay_state(conversation_id: key) if block_given?
      env.fetch('rack.response_finished').each { |hook| hook.call(env, status, {}, nil) }
      yield pending, journal.replay_state(conversation_id: key) if block_given?
      contexts.clear
      observations.clear
    end

    it 'withholds earlier dialogue when the echoed answer or its text block has an explicit nonterminal status' do
      remember
      rows = [message, answer, follow_up]
      %w[incomplete in_progress failed cancelled completed].each do |status|
        [answer.merge(status: status), answer.merge(content: [{ type: 'output_text', text: answer[:content], status: status }])].each do |item|
          body = { messages: [message, item, follow_up], conversation_id: thread_id, request_id: SecureRandom.uuid }
          marker = described_class.origin(body: body, current: follow_up, env: {})
          build_executor(messages: rows, metadata: marker).step_human_turn
          expect(contexts.last).to eq(status == 'completed' ? [message, answer] : [])
        end
      end
      expect(observations.size).to eq(10)
    end

    [false, true].each do |stream|
      it "links the latest delivered ID for a replay or a one-message delta without creating an advisory receipt, stream=#{stream}" do
        allow(gaia).to receive(:response_conversation).and_return(nil)
        expect(gaia).not_to receive(:record_response_applied)
        remember(stream: stream, wire_id: 'first')
        build_executor(messages: [message, answer, follow_up], body: { in_reply_to: 'first', request_id: 'new' }).step_human_turn
        delta = build_executor(messages: [follow_up], history_mode: :delta, body: { previous_response_id: 'first' })
        delta.send(:step_context_load)
        2.times { delta.step_human_turn }
        expect(contexts).to eq([[message, answer]] * 2)
        expect(observations.map { |row| row[:in_reply_to] }).to eq([nil, nil])
      end
    end

    it 'preserves an earlier targeted reference but never substitutes a newer answer or a foreign thread' do
      remember(wire_id: 'first')
      history = [message, answer, follow_up]
      latest = { role: :assistant, content: 'A different option.' }
      remember(messages: history, response: latest, wire_id: 'second')
      allow(gaia).to receive(:response_conversation) { |response_id:, **| thread_id if response_id == 'first' }
      replay = history + [latest, message]
      build_executor(messages: replay, body: { in_reply_to: 'first' }).step_human_turn
      build_executor(messages: replay, body: { in_reply_to: 'wrong', request_id: 'new' }).step_human_turn
      build_executor(messages: replay, conversation: 'elsewhere', body: { in_reply_to: 'second', request_id: 'new' }).step_human_turn
      build_executor(messages: replay, body: { previous_response_id: 'wrong' }).step_human_turn
      build_executor(messages: replay, principal: owner.merge(project: 'other'), body: { previous_response_id: 'second' }).step_human_turn
      expect(contexts).to eq([[], [], []])
      expect(observations.map { |row| row[:in_reply_to] }).to eq(['first', nil, nil])
    end

    it 'requires a live scoped delivery before a response ID alone can establish an occurrence' do
      allow(gaia).to receive(:response_conversation).and_return(nil)
      remember(wire_id: 'failed', status: 503)
      build_executor(messages: [follow_up], body: { previous_response_id: 'failed' }).step_human_turn
      expect(observations).to be_empty
      remember(wire_id: 'delivered')
      executor = build_executor(messages: [follow_up], body: { previous_response_id: 'delivered' })
      key = journal.history_key(request: executor.request)
      journal.tombstone_item(conversation_id: key, item_id: journal.replay_state(conversation_id: key).latest_pair.last.fetch(:message_id))
      executor.step_human_turn
      expect(observations).to be_empty
    end

    it 'updates only the delivered pair while an earlier reader retains its immutable snapshot' do
      remember
      remember(messages: [message, answer, follow_up]) do |pending, delivered|
        expect(delivered).to be_frozen
        expect(delivered.entries).to be_frozen
        expect(delivered.latest_pair).to be_frozen
        expect(pending.latest_pair.last).not_to have_key(:delivered_prompt_id)
        prompt, reply = delivered.latest_pair
        expect(reply).to be_frozen
        expect(reply[:delivered_prompt_id]).to eq(prompt[:message_id])
        expect(prompt[:delivered_answer_id]).to eq(reply[:message_id])
        expect(pending.latest_pair.first).not_to have_key(:delivered_answer_id)
        expect(delivered.binding_for(message_id: reply[:message_id])).to equal(reply)
        expect(pending.binding_for(message_id: reply[:message_id])).to equal(pending.latest_pair.last)
        pending.entries[0...-2].each_with_index { |entry, index| expect(delivered.entries[index]).to equal(entry) }
        signatures = pending.entries.map { |entry| entry.fetch(:signature) }
        expect(delivered.align(signatures: signatures)).to eq([[0, 0], [1, 1], [2, 2], [3, 3]])
      end
    end

    def request_tools(messages:, ids:, narration: '', metadata: nil, **)
      calls = ids.map { |id| { id: id, name: 'fixture_lookup', arguments: { location: id }, source: :client, status: :pending } }
      stub_native_provider(content: narration, tool_calls: calls)
      tool = Legion::LLM::Types::ToolDefinition.build(name: 'fixture_lookup', source: { type: :client, executable: true })
      body = { messages: messages, conversation_id: thread_id, request_id: SecureRandom.uuid }
      marker = metadata || described_class.origin(body: body, current: messages.last, env: {})
      executor = build_executor(messages: messages, metadata: marker.merge(client_tool_passthrough: true), tools: [tool])
      reply = executor.call
      expect(reply.tools.map(&:id)).to eq(ids)
      expect(reply.tools).to all(have_attributes(source: :client, status: :pending))
      action = { role: :assistant, content: narration, tool_calls: reply.tools.map { |call| call.to_h.slice(:name, :arguments, :id) } }
      returns = ids.reverse.map { |id| { role: :tool, tool_call_id: id, content: "Result for #{id}" } }
      messages + [action, *returns]
    end

    def cli_origin(messages:, source:, request_id: nil, **)
      body = { messages: messages, tools: [{ name: 'fixture_lookup' }], model: 'fixture', provider: 'test',
               caller: { source: source, client: 'legion-chat' }, conversation_id: thread_id, request_id: request_id }.compact
      described_class.native_origin(body: body, env: {})
    end

    [nil, 'turn-id'].each do |id|
      it "binds only a matching native CLI tool return without another observation, supplied ID=#{!id.nil?}" do
        Legion::Settings[:llm][:gaia][:advisory_enabled] = false
        expect(gaia).not_to receive(:advise)
        expect(gaia).not_to receive(:record_response_applied)
        opening = cli_origin(messages: [message], source: 'cli', request_id: id)
        history = request_tools(messages: [message], ids: %w[east west], metadata: opening)
        marker = cli_origin(messages: history, source: 'internal', request_id: id)
        expect(marker).not_to have_key(:human_turn)
        remember(messages: history, metadata: marker)
        replay = history + [answer, follow_up]
        build_executor(messages: replay, metadata: cli_origin(messages: replay, source: 'cli')).step_human_turn
        expect(contexts).to eq([[message, answer]])
        expect(gaia).to have_received(:observe_turn).twice
      end
    end

    it 'rejects internal user text, mismatched native request IDs and non-native claims of the same CLI caller' do
      expect(cli_origin(messages: [message], source: 'internal')).to be_empty
      opening = cli_origin(messages: [message], source: 'cli', request_id: 'opening')
      history = request_tools(messages: [message], ids: ['pending'], metadata: opening)
      body = { messages: history, conversation_id: thread_id, caller: { source: 'internal', client: 'legion-chat' } }
      expect(described_class.origin(body: body, current: history.last, env: {})).to be_empty
      expect(described_class.native_origin(body: body.merge(caller: body[:caller].merge(agent: true)), env: {})).to be_empty
      remember(messages: history, metadata: cli_origin(messages: history, source: 'internal', request_id: 'changed'))
      build_executor(messages: history + [answer, follow_up], body: { request_id: 'later' }).step_human_turn
      expect(contexts).to eq([[]])
    end

    it 'keeps reply IDs separate from repeated client IDs even with advice disabled and during tool returns' do
      Legion::Settings[:llm][:gaia][:advisory_enabled] = false
      previous = request_tools(messages: [message], ids: ['first'])
      replies = [previous, [follow_up]].map do |messages|
        body = { messages: messages, request_id: 'new', conversation_id: thread_id }
        marker = described_class.origin(body: body, current: messages.last, env: {})
        executor = build_executor(messages: messages, metadata: marker, id: thread_id)
        executor.step_human_turn
        caller = { requested_by: owner, source: 'openai_responses' }
        reply = Legion::LLM::API::OpenAI::Reply.new(request_id: thread_id, client_id: thread_id, caller: caller, origin: marker)
        first = reply.wire_id(executor: executor)
        expect(first).to match(/\Aresp_[0-9a-f]{32}\z/)
        expect(reply.wire_id(executor: executor)).to eq(first)
        expect(executor.request.id).to eq(thread_id)
        request = executor.request.with(metadata: marker)
        expect(Legion::LLM::API::Anthropic::Reply.message_id(request: request, client_id: thread_id, executor: executor)).to match(/\Amsg_[0-9a-f]{24}\z/)
        first
      end
      expect(replies.uniq.size).to eq(2)
      allow(gaia).to receive(:observe_turn).and_return(observed: false, reason: :learning_paused)
      rejected = build_executor(body: { request_id: 'paused' })
      rejected.step_human_turn
      expect(rejected.human_reply_reference?).to be(false)
    end

    it 'keeps the verified pair on a delta when an unrelated agreement question follows it' do
      question = { role: :user, content: 'Does the second batch meet the agreement?' }
      latest = { role: :assistant, content: 'The second batch is pending.' }
      remember(wire_id: 'first')
      remember(messages: [message, answer, question], response: latest, wire_id: 'second')
      key = journal.history_key(request: build_executor.request)
      snapshot = journal.read_snapshot(conversation_id: key)
      curator = Legion::LLM::Context::Curator.new(conversation_id: key)
      curator.send(:store_curated, curated_messages: snapshot.messages, generation: snapshot.generation)
      delta = build_executor(messages: [follow_up], history_mode: :delta, body: { request_id: 'third' })
      delta.send(:step_context_load)
      delta.step_human_turn
      expect(contexts).to eq([[message, answer, question, latest]])
      expect(observations.map { |row| row[:content] }).to eq([follow_up[:content]])

      full = build_executor(messages: [message, answer, question, latest, follow_up], body: { request_id: 'fourth' })
      full.send(:step_context_load)
      full.step_human_turn
      expect(contexts.last).to eq([message, answer, question, latest])
      injector = Legion::LLM::Inference::EnrichmentInjector
      baseline = injector.inject(system: 'Caller instructions', enrichments: {}, gaia_prompt: 'Standing profile')
      [delta, full].each do |executor|
        system = injector.inject(system: 'Caller instructions', enrichments: executor.send(:system_enrichments), gaia_prompt: 'Standing profile')
        expect(system).to eq(baseline)
      end
    end

    it 'never uses the conversation label itself as a delivery ID' do
      allow(gaia).to receive(:response_conversation).and_return(nil)
      remember(wire_id: thread_id)
      build_executor(messages: [message, answer, follow_up], body: { previous_response_id: thread_id, request_id: 'fresh' }).step_human_turn
      expect(contexts).to eq([[]])
    end

    it 'links two rounds and reversed parallel results to one admitted question and only the final visible text' do
      remember
      first = request_tools(messages: [message, answer, follow_up], ids: %w[east west])
      second = request_tools(messages: first, ids: ['final'], narration: 'Fetching totals.')
      expect(observations).to contain_exactly(hash_including(content: follow_up[:content]))
      later = { role: :assistant, content: 'The totals agree.' }
      remember(messages: second, response: later)
      expect(gaia).to have_received(:observe_from_pipeline).once
      build_executor(messages: second + [later, message]).step_human_turn
      delta = build_executor(messages: [{ role: :user, content: 'Keep that order.' }], history_mode: :delta, body: { request_id: 'delta' })
      delta.send(:step_context_load)
      delta.step_human_turn
      expect(contexts).to eq([[message, answer, follow_up, later]] * 2)
    end

    it 'matches original signatures across tool rounds before charging the clean, delivered pair to the dialogue budget' do
      machine_text = 'Client annotation. ' * 25
      wrapped = message.merge(content: "<system-reminder>#{machine_text}</system-reminder>\n#{message[:content]}")
      limits[:max_bytes] = message[:content].bytesize + answer[:content].bytesize
      pending = request_tools(messages: [wrapped], ids: %w[east west])
      expect(observations).to contain_exactly(include(content: message[:content]))
      finished = request_tools(messages: pending, ids: ['final'])
      remember(messages: finished)
      transcript = finished + [answer, follow_up]
      build_executor(messages: transcript).step_human_turn
      expect(contexts).to eq([[message, answer]])
      expect(observations).to contain_exactly(include(content: follow_up[:content]))
      edited = transcript.dup
      edited[0] = wrapped.merge(content: wrapped[:content].sub(machine_text, 'Changed annotation.'))
      build_executor(messages: edited, body: { request_id: 'new-exchange' }).step_human_turn
      expect(contexts.last).to eq([])
    end

    it 'does not treat a changed or incomplete tool chain or failed write as delivered context' do
      %i[partial duplicate modified private failed].each do |fault|
        history = request_tools(messages: [message], ids: %w[east west])
        submitted = history.dup
        case fault
        when :partial then submitted.pop
        when :duplicate then submitted[-1] = submitted[-2]
        when :modified
          calls = history[1][:tool_calls].dup
          calls[0] = calls.first.merge(arguments: { location: 'different' })
          submitted[1] = history[1].merge(tool_calls: calls)
        when :private then submitted[0] = message.merge(metadata: { private: true })
        end
        remember(messages: submitted, status: fault == :failed ? 503 : 200)
        build_executor(messages: history + [answer, follow_up], body: { request_id: 'follow-up' }).step_human_turn
        expect(contexts).to eq([[]])
      end
    end

    it 'retains a successful retry once and rejects an altered earlier tool result on the next handoff' do
      first = request_tools(messages: [message], ids: ['first'])
      second = request_tools(messages: first, ids: ['second'])
      2.times { remember(messages: second) }
      build_executor(messages: second + [answer, follow_up], body: { request_id: 'fresh' }).step_human_turn
      expect(contexts).to eq([[message, answer]])
      changed = second.dup
      changed[2] = changed[2].merge(content: 'Changed earlier result')
      remember(messages: changed)
      build_executor(messages: second + [answer, follow_up], body: { request_id: 'again' }).step_human_turn
      expect(contexts).to eq([[]])
    end

    it 'keeps a verified pair across interleaved tools without admitting prior text or inventing a reply ID' do
      tools = 8.times.flat_map do |index|
        call = { name: 'lookup', id: "lookup-#{index}", arguments: {} }
        [{ role: :assistant, tool_calls: [call], content: 'Calling lookup.' },
         { role: :tool, tool_call_id: call[:id], content: 'Tool result.' }]
      end
      remember
      later = { role: :assistant, content: 'The second report is ready.' }
      history = [{ role: :system, content: 'Instructions.' }, message, answer, *tools, follow_up]
      remember(messages: history, response: later)
      build_executor(messages: history + [later, message]).step_human_turn
      expect(contexts).to eq([[message, answer, follow_up, later]])
      expect(observations).to contain_exactly(hash_including(content: message[:content], in_reply_to: nil))
      expect(observations.first).not_to have_key(:recent_turns)
      expect(contexts.first).to be_frozen
      expect(contexts.first.all? { |row| row.frozen? && row[:content].frozen? }).to be(true)
    end

    it 'takes whole messages in chronological order and withholds orphan answers at either limit' do
      remember
      later = { role: :assistant, content: 'Está listo.' }
      history = [message, answer, follow_up]
      remember(messages: history, response: later)
      replay = history + [later, message]
      bytes = later[:content].bytesize + follow_up[:content].bytesize
      [[6, 8192], [3, 8192], [6, bytes], [6, bytes - 1], [0, 8192], [6, 0]].each do |count, budget|
        limits.merge!(max_messages: count, max_bytes: budget)
        build_executor(messages: replay, body: { request_id: 'same' }).step_human_turn
      end
      expect(contexts).to eq([history + [later], [follow_up, later], [follow_up, later], [], [], []])
      expect(observations.map { |turn| turn[:event_key] }.uniq.size).to eq(1)
    end

    it 'requires the server identity, issuer, tenant, project and original conversation even for identical replay' do
      remember
      [{ principal_id: 'other' }, { issuer: 'other' }, { tenant_id: 'other' }, { project: 'other' }].each do |scope|
        build_executor(messages: [message, answer, follow_up], principal: owner.merge(scope), body: { request_id: 'new' }).step_human_turn
      end
      build_executor(messages: [message, answer, follow_up], conversation: 'elsewhere', body: { request_id: 'new' }).step_human_turn
      expect(contexts).to eq([[], [], [], [], []])
      expect(observations.map { |turn| turn[:content] }.uniq).to eq([follow_up[:content]])
    end

    it 'preserves wire exclusions before translation and withholds replaced answers' do
      remember
      mixed = [{ type: :tool_result, content: 'result' }, { type: :text, text: message[:content] }]
      hidden = [{ type: :thinking, thinking: answer[:content] }, { type: :text, text: 'Changed.' }]
      [[message.merge(metadata: { quoted: true }), answer], [message.merge(content: mixed), answer],
       [message, answer.merge(content: hidden)], [message, answer.merge(content: 'Changed.')]].each do |prior|
        body = { messages: prior + [follow_up], request_id: 'fresh', conversation_id: thread_id }
        marker = described_class.origin(body: body, current: follow_up, env: {})
        build_executor(metadata: marker, messages: [message, answer, follow_up]).step_human_turn
      end
      expect(contexts).to eq([[], [], [], []])
    end

    it 'keeps only the exact delivered text beside reasoning fields, blocks or a separate reasoning phase' do
      remember
      visible = { type: :text, text: answer[:content] }
      phase = answer.merge(type: :message, phase: :reasoning, content: [{ type: :output_text, text: 'hidden' }])
      mixed = answer.merge(content: [{ type: :thinking, thinking: 'hidden' }, { type: :redacted_thinking, data: 'hidden' }, visible])
      [[answer.merge(reasoning_content: 'hidden')], [mixed], [phase, answer], [phase]].each do |items|
        body = { input: [message, *items, follow_up], request_id: 'fresh', conversation_id: thread_id }
        marker = described_class.origin(body: body, current: follow_up, env: {})
        canonical = items.map { |item| item.equal?(phase) ? { role: :assistant, content: 'hidden' } : answer }
        build_executor(metadata: marker, messages: [message, *canonical, follow_up]).step_human_turn
      end
      expect(contexts).to eq([[message, answer], [message, answer], [message, answer], []])
    end

    def delivered_stream(narration:, **)
      executor = build_executor
      executor.step_human_turn
      key = journal.history_key(request: executor.request)
      terminal = Legion::Extensions::Llm::Canonical::Message.build(**answer)
      stored = journal.ingest_turn(conversation_id: key, messages: executor.request.messages, generated_messages: [], assistant_message: terminal)
      journal.record_rendered_reply(
        conversation_id: key, generation: stored.fetch(:generation), prompt_id: stored.fetch(:request_messages).last.fetch(:id),
        message_id: stored.fetch(:assistant_message).fetch(:id),
        answer_digest: Legion::LLM::Inference::Conversation::ReplayState.signature(message: terminal),
        displayed_signature: "wire:#{Digest::SHA256.hexdigest(narration + terminal.text)}"
      )
      expect(journal.replay_state(conversation_id: key).entries.size).to eq(2)
      contexts.clear
    end

    it 'scopes tool history to the same principal, issuer, tenant, project and conversation as the replay journal' do
      principal = owner.merge(issuer: 'issuer', tenant_id: 'tenant', project: 'project')
      scope = build_executor(principal: principal).send(:tool_conversation_scope)
      expect(scope).to match(/\A[a-f0-9]{64}\z/)
      expect(build_executor(principal: principal.merge(identity: 'renamed')).send(:tool_conversation_scope)).to eq(scope)
      %i[principal_id issuer tenant_id project].each do |key|
        expect(build_executor(principal: principal.merge(key => 'other')).send(:tool_conversation_scope)).not_to eq(scope)
      end
      expect(build_executor(principal: principal, conversation: 'another').send(:tool_conversation_scope)).not_to eq(scope)
    end

    def streamed_tool_reply(narration:, **)
      stream = +''
      canonical = Legion::Extensions::Llm::Canonical
      emitter = Legion::LLM::API::ClientTranslators::OpenAIResponses.new.events_emitter(stream, request_id: 'wire', model: 'fixture')
      assembler = Legion::LLM::API::StreamAssembler.new(emitter: emitter, request_id: 'wire', model: 'fixture', initial_lane: { id: 'fixture' })
      call = canonical::ToolCall.build(id: 'lookup', name: 'fixture_lookup', source: :registry, exchange_id: 'exchange', metadata: { mcp_server_label: 'legion' })
      assembler.provider_round_started(client_tools: [])
      assembler.push(canonical::Chunk.text_delta(request_id: 'wire', delta: narration)) unless narration.empty?
      assembler.server_tool_started(tool_call: call)
      %w[started completed].each do |update|
        assembler.push(canonical::Chunk.tool_progress(request_id: 'wire', tool_call_id: call.id, exchange_id: call.exchange_id, delta: update))
      end
      completed = call.with_result(result: 'internal result', status: :success)
      assembler.server_tool_completed(tool_call: completed)
      assembler.provider_round_started(client_tools: [])
      assembler.push(canonical::Chunk.text_delta(request_id: 'wire', delta: answer[:content]))
      assembler.push(canonical::Chunk.done(request_id: 'wire', stop_reason: :end_turn))
      assembler.finalize(Legion::LLM::Inference::Response.build(
                           request_id: 'wire', conversation_id: thread_id, message: answer, tools: [completed],
                           stop: { reason: :end_turn }, tokens: { input: 1, output: 2 }, routing: { model: 'fixture' }
                         ))
      expect(assembler).to be_reply_rendered
      expect(assembler.safe_replay_snapshot[:emitted_text]).to eq(narration + answer[:content])
      Legion::JSON.load(stream.lines.grep(/\Adata: \{/).last.delete_prefix('data: ')).fetch(:response).fetch(:output)
    end

    ['', 'Checking…'].each do |narration|
      it "keeps verified turns across MCP progress and excludes tool text, preamble=#{!narration.empty?}" do
        delivered_stream(narration: narration)
        output = streamed_tool_reply(narration: narration)
        expect(output.map { |item| item[:id] }).to all(be_a(String))
        expect(output.count { |item| item[:phase] == 'commentary' }).to eq(narration.empty? ? 2 : 3)
        altered = output.last.merge(content: [{ type: 'output_text', text: 'Altered reply' }])
        [output, [*output[0...-1], altered], output[0...-1]].each do |history|
          input = [message, *history, follow_up]
          body = { input: input, request_id: 'next', conversation: thread_id }
          marker = described_class.origin(body: body, env: {}, current: follow_up, conversation: thread_id)
          _, translated = Legion::LLM::API::ClientTranslators::OpenAIResponses.new.build_system_and_messages(input: input)
          build_executor(messages: translated, metadata: marker).step_human_turn
        end
        expect(contexts).to eq([[message, answer], [], []])
      end
    end

    it 'locates an exact narrated answer before a completed call when the journal has no tool rows' do
      narration = 'Checking…'
      delivered_stream(narration: narration)
      call = { type: 'mcp_call', id: 'call-a', name: 'fixture_lookup', server_label: 'legion', arguments: '{}', output: 'internal result', status: 'completed' }
      [narration, 'Changed…'].each do |prefix|
        replay = answer.merge(type: 'message', content: [{ type: 'output_text', text: prefix + answer[:content], annotations: [] }])
        input = [message, replay, call, follow_up]
        body = { input: input, request_id: 'second', conversation: thread_id }
        marker = described_class.origin(body: body, env: {}, current: follow_up, conversation: thread_id)
        _, translated = Legion::LLM::API::ClientTranslators::OpenAIResponses.new.build_system_and_messages(input: input)
        build_executor(messages: translated, metadata: marker).step_human_turn
      end
      expect(contexts).to eq([[message, answer], []])
    end

    [1, 2, 3].each do |width|
      it "checks the exact stored separator and prior answer on a delta, separator bytes=#{width}" do
        separator = "\n" * width
        narration = 'Checking…'
        delivered_stream(narration: narration)
        copy = answer.merge(content: narration + separator + answer[:content])
        later = { role: :assistant, content: 'Later answer.' }
        remember(messages: [message, copy, follow_up], response: later)
        delta = build_executor(messages: [{ role: :user, content: 'Next?' }], history_mode: :delta, body: { request_id: 'third' })
        delta.send(:step_context_load)
        delta.step_human_turn
        expected = separator == "\n\n" ? [message, answer, follow_up, later] : [follow_up, later]
        expect(contexts).to eq([expected])
      end
    end

    it 'rejects client-imported assistants even when text matches the journal' do
      request = build_executor(messages: [message, answer]).request
      journal.ingest_turn(conversation_id: journal.history_key(request: request), messages: request.messages, generated_messages: [], assistant_message: nil)
      build_executor(messages: [message, answer, follow_up], body: { request_id: 'fresh' }).step_human_turn
      expect(contexts).to eq([[]])
    end

    [1, 2].each do |deleted|
      it "requires the exact adjacent delivered answer and annotated replay copy, including deletion at #{deleted}" do
        remember
        block = { type: :text, text: answer[:content], metadata: { annotations: [] } }
        copy = answer.merge(content: [block])
        history = [message, copy, follow_up]
        later = { role: :assistant, content: 'A second answer.' }
        remember(messages: history, response: later)
        replay = history + [later, message]
        executor = build_executor(messages: replay, body: { request_id: 'fresh' })
        key = journal.history_key(request: executor.request)
        snapshot = journal.replay_state(conversation_id: key)
        expect(snapshot.entries.map { |entry| entry[:origin] }).to eq(%i[input generated input input generated])
        executor.step_human_turn
        altered = copy.merge(content: [block.merge(metadata: { annotations: ['different'] })])
        build_executor(messages: [message, altered, follow_up, later, message], body: { request_id: 'fresh' }).step_human_turn
        expect(journal.replay_state(conversation_id: key)).to equal(snapshot)
        journal.tombstone_item(conversation_id: key, item_id: snapshot.entries[deleted][:message_id])
        build_executor(messages: replay, body: { request_id: 'fresh' }).step_human_turn
        expect(contexts).to eq([[message, answer, follow_up, later], [follow_up, later], []])
      end
    end

    it 'withholds a failed or differently rendered reply even if a previous identical question succeeded' do
      remember
      history = [message, answer, message]
      [{ status: 503 }, { rendered: 'Partial answer.' }, { body: { generated: true } }].each do |options|
        remember(messages: history, **options)
        build_executor(messages: history + [answer, follow_up], body: { request_id: 'fresh' }).step_human_turn
        expect(contexts).to eq([[]])
      end
    end

    it 'preserves the exact latest answer across an identical retry and rejects the superseded alternative' do
      remember
      previous = [message, answer, follow_up]
      latest = { role: :assistant, content: 'The other report needs review.' }
      remember(messages: previous, response: answer)
      2.times { remember(messages: previous, response: latest) }
      [latest, answer].each do |reply|
        build_executor(messages: previous + [reply, message], body: { request_id: 'new' }).step_human_turn
      end
      expect(contexts).to eq([previous + [latest], []])
    end

    it 'keeps the delivered replacement after another exchange in both replay and delta' do
      remember
      second = [message, answer, follow_up]
      prior = { role: :assistant, content: 'Original choice.' }
      replacement = { role: :assistant, content: 'Replacement choice.' }
      third = { role: :user, content: 'Explain the replacement.' }
      latest = { role: :assistant, content: 'The new choice is faster.' }
      fourth = { role: :user, content: 'Keep that approach.' }
      remember(messages: second, response: prior)
      remember(messages: second, response: replacement)
      delta = build_executor(messages: [third], history_mode: :delta, body: { request_id: 'third' })
      delta.send(:step_context_load)
      delta.step_human_turn
      expect(contexts).to eq([second + [replacement]])

      remember(messages: second + [replacement, third], response: latest)
      [replacement, prior].each do |option|
        build_executor(messages: second + [option, third, latest, fourth], body: { request_id: 'fourth' }).step_human_turn
      end
      delta = build_executor(messages: [fourth], history_mode: :delta, body: { request_id: 'fourth' })
      delta.send(:step_context_load)
      delta.step_human_turn
      active = second + [replacement, third, latest]
      expect(contexts).to eq([active, [third, latest], active])
      key = journal.history_key(request: delta.request)
      actual = journal.replay_state(conversation_id: key).entries[2].fetch(:delivered_answer_id)
      journal.tombstone_item(conversation_id: key, item_id: actual)
      [replacement, prior].each do |option|
        build_executor(messages: second + [option, third, latest, fourth], body: { request_id: 'fourth' }).step_human_turn
      end
      expect(contexts.last(2)).to eq([[], [third, latest]])
    end

    it 'keeps a confirmed binding on a failed retry but rejects it after a fork, deletion or replacement' do
      remember
      inputs = [message, answer, follow_up]
      remember(messages: inputs)
      key = journal.history_key(request: build_executor.request)
      before = journal.replay_state(conversation_id: key)
      prompt, reply = before.latest_pair
      remember(messages: inputs, response: answer.merge(content: 'Dropped.'), status: 503)
      failed = journal.replay_state(conversation_id: key)
      expect(failed.binding_for(message_id: prompt[:message_id])[:delivered_answer_id]).to eq(reply[:message_id])
      fork_id = journal.branch(key, from_message_id: reply[:message_id])
      forked = journal.replay_state(conversation_id: fork_id)
      expect(forked.entries.none? { |row| row[:delivered_answer_id] || row[:delivered_prompt_id] }).to be(true)
      journal.tombstone_item(conversation_id: key, item_id: reply[:message_id])
      current = journal.replay_state(conversation_id: key)
      expect(current).to equal(failed)
      ids = [prompt[:message_id], reply[:message_id]]
      expect(journal.tombstoned?(conversation_id: key, item_ids: ids, snapshot: current)).to be(true)
      expect(before.active_answer(entry: reply)).to equal(reply)
      journal.create_conversation(key)
      [key, SecureRandom.uuid].each do |scope|
        expect(journal.tombstoned?(conversation_id: scope, item_ids: ids)).to be(false)
        expect(journal.tombstoned?(conversation_id: scope, item_ids: ids, snapshot: current)).to be(true)
      end
    end

    it 'checks visible delta rows by local ID and signature and respects deletion after context load' do
      remember
      4.times do |index|
        executor = build_executor(messages: [follow_up], history_mode: :delta, body: { request_id: 'delta' })
        executor.send(:step_context_load)
        rows = executor.enrichments.fetch('context:conversation_history')
        rows[-1] = rows.last.merge(id: 'foreign') if index == 1
        rows[-1] = rows.last.merge(content: 'Rewritten summary.') if index == 2
        journal.tombstone_item(conversation_id: journal.history_key(request: executor.request), item_id: rows.first.fetch(:id)) if index == 3
        executor.step_human_turn
      end
      expect(contexts).to eq([[message, answer], [], [], []])
      expect(observations.size).to eq(4)
    end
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
