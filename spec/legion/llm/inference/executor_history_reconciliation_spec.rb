# frozen_string_literal: true

require_relative '../api/matrix/matrix_helper'
require_relative '../../../support/isolated_apollo_archive'
require 'timeout'

RSpec.describe Legion::LLM::Inference::Executor, 'history reconciliation' do
  include_context 'isolated Apollo archive'

  let(:conversation_id) { SecureRandom.uuid }

  before do
    MatrixHelper.configure_for_fake!
    Legion::LLM::Inference::Conversation.reset!
    Legion::Settings[:llm][:rag][:enabled] = false
    Legion::Settings[:llm][:conversation][:auto_compact] = false
    Legion::Settings[:llm][:context_curation][:enabled] = false
    Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = false
    Legion::Settings[:llm][:context_curation][:llm_assisted] = false
    Legion::Settings[:llm][:context_curation][:exchange_folding] = false
    Legion::Settings[:llm][:context_curation][:dedup_enabled] = false
    Legion::Settings[:llm][:context_curation][:superseded_eviction] = false
    Legion::Settings[:llm][:context_curation][:harness_noise_strip] = false
  end

  after do
    Legion::LLM::Inference::Background.shutdown
    Legion::LLM::Inference::Background.start
    Legion::LLM::Inference::Conversation.reset!
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def message(role:, content:, **attrs)
    Legion::Extensions::Llm::Canonical::Message.build(role: role, content: content, **attrs)
  end

  def executor_for(messages:, history_mode: :replay)
    request = Legion::LLM::Inference::Request.build(
      messages: messages, history_mode: history_mode, conversation_id: conversation_id, routing: { provider: :fake, model: 'fake-default' }
    )
    described_class.new(request)
  end

  def stored_messages
    Legion::LLM::Inference::Conversation.messages(conversation_id)
  end

  def seed_messages(messages:)
    Legion::LLM::Inference::Conversation.ingest_turn(
      conversation_id: conversation_id, messages: messages, generated_messages: [], assistant_message: nil
    )
  end

  def tool_turn(number:, result:)
    call_id = "call_#{number}"
    [
      message(role: :user, content: "question-#{number}"),
      message(role: :assistant, content: nil, tool_calls: [
                Legion::Extensions::Llm::Canonical::ToolCall.build(id: call_id, name: 'read_file', arguments: { path: "file-#{number}.rb" }, source: :client)
              ]),
      message(role: :tool, content: result, tool_call_id: call_id, name: 'read_file'),
      message(role: :assistant, content: "answer-#{number}")
    ]
  end

  def summarized_source_ids
    Legion::LLM::Inference::Conversation.raw_messages(conversation_id).filter_map do |row|
      row[:source_id] if row[:role] == :__curated__ && row[:source_id]
    end
  end

  def enable_archival
    Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = true
    Legion::Settings[:llm][:context_curation][:target_context_tokens] = 1
    Legion::Settings[:llm][:context_curation][:archive_preserve_recent] = 2
  end

  def enable_compaction
    Legion::Settings[:llm][:conversation][:auto_compact] = true
    Legion::Settings[:llm][:conversation][:summarize_threshold] = 1
    Legion::Settings[:llm][:conversation][:target_tokens] = 100
    Legion::Settings[:llm][:conversation][:preserve_recent] = 2
    allow(Legion::LLM).to receive(:chat_direct).and_return(Struct.new(:content).new('Earlier context summarized.'))
  end

  it 'preserves full provider input and assistant attribution while reconciling successive executions' do
    history = []
    ids = []
    4.times do |index|
      history << message(role: :user, content: "request-#{index}", metadata: { client_marker: index })
      executor = executor_for(messages: history)
      original = executor.request.messages.map(&:to_h)
      FakeProvider.with_scenario(:text) { executor.call }
      expect(executor.request.messages.map(&:to_h)).to eq(original)
      expect(FakeProvider.calls.last[:messages].last(history.size).map { |msg| [msg.role, msg.text] }).to eq(history.map { |msg| [msg.role, msg.text] })
      rows = stored_messages
      expect(rows.first(ids.size).map { |row| row[:id] }).to eq(ids)
      expect(rows.last).to include(role: :assistant, content: 'Hello there.', provider: :fake, model: 'fake-default', input_tokens: 4, output_tokens: 3)
      expect(rows.size).to eq((index + 1) * 2)
      ids = rows.map { |row| row[:id] }
      history << message(role: :assistant, content: rows.last[:content])
    end
  end

  [ArgumentError, TypeError, NoMethodError].each do |error_class|
    it "keeps inference available across repeated escaping archive #{error_class} failures" do
      enable_archival
      seed_messages(messages: 4.times.map { |index| message(role: :user, content: "original-#{index}") })
      original_ids = stored_messages.map { |row| row[:id] }
      submissions = []
      allow(Legion::Apollo::Local).to receive(:ingest) do |**payload|
        submissions << payload
        raise error_class, 'backend unavailable'
      end

      3.times do |index|
        response = FakeProvider.with_scenario(:text) { executor_for(messages: [message(role: :user, content: "next-#{index}")]).call }
        expect(response.message[:content]).to eq('Hello there.')
      end

      expect(FakeProvider.calls.size).to eq(3)
      expect(submissions.size).to eq(3)
      expect(submissions).to all(eq(submissions.first))
      expect(stored_messages.map { |row| row[:id] }).to include(*original_ids)
      expect(stored_messages.select { |row| row[:role] == :user }.map { |row| row[:content] })
        .to include('next-0', 'next-1', 'next-2')
      expect(stored_messages.count { |row| row[:role] == :assistant }).to eq(3)
    end
  end

  it 'keeps complete stored conversations in their original roles and withholds partial tool groups' do
    first = [message(role: :user, content: 'first question'), message(role: :assistant, content: 'first reply')]
    damaged = tool_turn(number: 8, result: 'orphaned result')
    damaged.delete_at(1)
    middle = tool_turn(number: 9, result: 'confirmed result')
    tail = [message(role: :assistant, content: 'orphaned reply'), message(role: :user, content: 'pending')]
    seed_messages(messages: [*first, *damaged, *middle, *tail])
    ids = stored_messages.map { |row| row[:id] }
    turn = executor_for(messages: [message(role: :user, content: 'new question')], history_mode: :delta)
    FakeProvider.with_scenario(:text) { turn.call }
    rows = FakeProvider.calls.last.fetch(:messages)
    system = rows.select { |row| row.role == :system }.map(&:text).join
    expect(system).not_to include('first reply', 'confirmed result', 'orphaned result', 'orphaned reply')
    sent = rows.reject { |row| row.role == :system }
    expect(sent.map(&:role)).to eq(%i[user assistant user assistant tool assistant user])
    expect(sent.map(&:text).compact).not_to include('orphaned result', 'orphaned reply', 'pending')
    expect(sent[3].tool_calls.first.id).to eq(sent[4].tool_call_id)
    expect(sent[4].text).to eq('confirmed result')
    expect(turn.request.messages.map(&:text)).to eq(['new question'])
    expect(stored_messages.first(ids.size).map { |row| row[:id] }).to eq(ids)
  end

  it 'keeps multiple user rows and a later attached note in order without moving speech into system text' do
    seed_messages(messages: [message(role: :user, content: 'First observation.'), message(role: :user, content: 'Second observation.'),
                             message(role: :assistant, content: 'Acknowledged.')])
    Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: 'Attached note.')
    turn = executor_for(messages: [message(role: :user, content: 'Next question.')], history_mode: :delta)
    FakeProvider.with_scenario(:text) { turn.call }
    sent = FakeProvider.calls.last.fetch(:messages)
    expect(sent.map(&:role)).to eq(%i[user user assistant user user])
    expect(sent.map(&:text)).to eq(['First observation.', 'Second observation.', 'Acknowledged.', 'Attached note.', 'Next question.'])
    expect(turn.request.messages.map(&:text)).to eq(['Next question.'])
  end

  %i[result_only action_results].each do |shape|
    it "retains prior speech and a visible note for a #{shape} delta without inventing a client action" do
      seed_messages(messages: [message(role: :user, content: 'Prior question.'), message(role: :assistant, content: 'Prior answer.')])
      history = Legion::LLM::Inference::Conversation
      removed = history.append(conversation_id, role: :user, content: 'Removed.')
      history.append(conversation_id, role: :user, content: 'Retained.')
      history.tombstone_item(conversation_id: conversation_id, item_id: removed[:id])
      seed_messages(messages: [message(role: :user, content: 'Pending question.')])

      _, action, result = tool_turn(number: 1, result: 'First result.')
      _, other_action, other = tool_turn(number: 2, result: 'Second result.')
      parallel = action.with(tool_calls: action.tool_calls + other_action.tool_calls)
      current = shape == :result_only ? [result] : [parallel, other, result]
      turn = executor_for(messages: current, history_mode: :delta)
      FakeProvider.with_scenario(:text) { turn.call }
      sent = FakeProvider.calls.last.fetch(:messages)
      expect(sent.map(&:role)).to eq(%i[user assistant user] + current.map(&:role))
      expect(sent.take(3).map(&:text)).to eq(['Prior question.', 'Prior answer.', 'Retained.'])
      expect(sent.drop(3).map(&:tool_call_id)).to eq(current.map(&:tool_call_id))
      expect(turn.request.messages).to eq(current)
      expect(stored_messages.count { |row| row[:content] == 'Retained.' }).to eq(1)
    end
  end

  %i[unmatched duplicate mixed replay].each do |shape|
    it "does not attach stored dialogue to a #{shape} result packet" do
      seed_messages(messages: [message(role: :user, content: 'Earlier.'), message(role: :assistant, content: 'Answer.')])
      _, action, result = tool_turn(number: 1, result: 'Result.')
      current = case shape
                when :unmatched then [action, result.with(tool_call_id: 'other')]
                when :duplicate then [result, result]
                when :mixed then [result, message(role: :user, content: 'Pending.')]
                when :replay then [result]
                end
      turn = executor_for(messages: current, history_mode: shape == :replay ? :replay : :delta)
      FakeProvider.with_scenario(:text) { turn.call }
      expect(FakeProvider.calls.last.fetch(:messages).map(&:role)).to eq(current.map(&:role))
    end
  end

  %i[replay delta].each do |mode|
    it "keeps the earlier reply when a singleton repeats the same question in #{mode} mode" do
      question = message(role: :user, content: 'Any changes?')
      seed_messages(messages: [question, message(role: :assistant, content: 'No updates yet.')])
      turn = executor_for(messages: [question], history_mode: mode)
      FakeProvider.with_scenario(:text) { turn.call }
      sent = FakeProvider.calls.last.fetch(:messages)
      expect(sent.map(&:role)).to eq(%i[user assistant user])
      expect(sent.map(&:text)).to eq(['Any changes?', 'No updates yet.', 'Any changes?'])
    end
  end

  it 'replays an earlier answered question while omitting an equal pending note already supplied' do
    question = message(role: :user, content: 'Any changes?')
    seed_messages(messages: [question, message(role: :assistant, content: 'No updates yet.')])
    Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: question.text)
    turn = executor_for(messages: [question])
    FakeProvider.with_scenario(:text) { turn.call }
    sent = FakeProvider.calls.last.fetch(:messages)
    expect(sent.map(&:text)).to eq(['Any changes?', 'No updates yet.', 'Any changes?'])
  end

  it 'preserves same-name client tool calls, ordered arguments and result linkage across full replay' do
    calls = %w[first second].map do |suffix|
      Legion::Extensions::Llm::Canonical::ToolCall.build(id: "call-#{suffix}", name: 'read_file', arguments: { path: "#{suffix}.rb" }, source: :client)
    end
    history = [message(role: :user, content: 'Read both files.'), message(role: :assistant, content: nil, tool_calls: calls)]
    calls.each { |call| history << message(role: :tool, content: "result for #{call.id}", tool_call_id: call.id, name: call.name) }
    FakeProvider.with_scenario(:text) { executor_for(messages: history).call }
    original_ids = stored_messages.map { |row| row[:id] }
    history += [message(role: :assistant, content: 'Hello there.'), message(role: :user, content: 'Compare the files.')]
    FakeProvider.with_scenario(:text) { executor_for(messages: history).call }
    rows = stored_messages
    expect(rows.first(original_ids.size).map { |row| row[:id] }).to eq(original_ids)
    expect(rows.find { |row| row[:tool_calls] }[:tool_calls].map { |call| [call.id, call.name, call.arguments] }).to eq(calls.map { |call| [call.id, call.name, call.arguments] })
    expect(rows.select { |row| row[:role] == :tool }.map { |row| row[:tool_call_id] }).to eq(%w[call-first call-second])
    expect(rows.size).to eq(7)
  end

  it 'curates only the eligible older turn after a client replays complete tool history' do
    oldest = tool_turn(number: 1, result: "old file line\n" * 50)
    recent = [message(role: :user, content: 'question-2'), message(role: :assistant, content: 'answer-2')]
    current = tool_turn(number: 3, result: "new file line\n" * 50).first(3)
    seed_messages(messages: oldest + recent)
    old_tool = stored_messages.find { |row| row[:tool_call_id] == 'call_1' }
    Legion::Settings[:llm][:context_curation][:enabled] = true
    Legion::Settings[:llm][:context_curation][:tool_result_max_chars] = 100
    Legion::Settings[:llm][:context_curation][:preserve_recent_turns] = 2
    FakeProvider.with_scenario(:text) { executor_for(messages: oldest + recent + current).call }
    expect(Legion::LLM::Inference::Background.shutdown).to be true
    new_tool = stored_messages.find { |row| row[:tool_call_id] == 'call_3' }
    expect(stored_messages.size).to eq(10)
    expect(summarized_source_ids).to include(old_tool[:id])
    expect(summarized_source_ids).not_to include(new_tool[:id])
    expect(new_tool[:content]).to eq(current.last.content)
  end

  %i[call call_stream].each do |method|
    %i[delta replay full].each do |mode|
      it "bounds the next #{mode} request after a large tool via #{method} while retaining the complete result" do
        MatrixHelper.register_legion_tool!
        Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 64
        result = "#{'界🌎' * 40_000}original-tail"
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return(result)
        first = executor_for(messages: [message(role: :user, content: 'Use the echo tool.')])
        reply = FakeProvider.with_scenario(:server_tool_legion) do
          method == :call ? first.call : first.call_stream { |_chunk| nil }
        end
        expect(reply.tools.first.result).to eq(result)
        original = stored_messages
        expect(original[2]).to include(role: :tool, tool_call_id: 'call_fake_legion', content: result)

        messages = mode == :full ? original.map { |row| message(**row.slice(:role, :content, :tool_calls, :tool_call_id, :name)) } : []
        messages << message(role: :user, content: 'Explain that result.')
        later = executor_for(messages: messages, history_mode: mode == :delta ? :delta : :replay)
        answer = FakeProvider.with_scenario(:text) do
          method == :call ? later.call : later.call_stream { |_chunk| nil }
        end
        expect(answer.stop[:reason]).to eq(:end_turn)
        dispatched = FakeProvider.calls.last.fetch(:messages)
        expect(dispatched.select { |row| row.role == :system }.map(&:text).join).not_to include('[TRUNCATED:')
        expect(dispatched.reject { |row| row.role == :system }.map(&:role)).to eq(%i[user assistant tool assistant user])
        projected = dispatched.find { |row| row.role == :tool }
        expect(projected.tool_call_id).to eq('call_fake_legion')
        expect(projected.text).to include("#{result[0, 64]}\n\n[TRUNCATED:")
        expect(dispatched.map(&:text).join).not_to include('original-tail')
        expect(later.request.messages[2].text).to eq(result) if mode == :full
        expect(stored_messages.first(4)).to eq(original)
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      end
    end

    it "retains complete server tool pairs once across #{method} and client replay" do
      MatrixHelper.register_legion_tool!
      user = message(role: :user, content: 'Use the echo tool.')
      executor = executor_for(messages: [user])
      FakeProvider.with_scenario(:server_tool_legion) do
        method == :call ? executor.call : executor.call_stream { |_chunk| nil }
      end
      original = stored_messages
      expect(original.map { |row| row[:role] }).to eq(%i[user assistant tool assistant])
      expect(original[1][:tool_calls].map(&:id)).to eq(['call_fake_legion'])
      expect(original[2]).to include(tool_call_id: 'call_fake_legion', name: 'fake_legion_echo', content: 'echo:ping')
      replay = original.map do |row|
        message(**row.slice(:role, :content, :tool_calls, :tool_call_id, :name))
      end
      FakeProvider.with_scenario(:text) do
        executor_for(messages: [*replay, message(role: :user, content: 'Explain that result.')]).call
      end
      expect(stored_messages.first(4).map { |row| row[:id] }).to eq(original.map { |row| row[:id] })
      expect(stored_messages.map { |row| row[:role] }).to eq(%i[user assistant tool assistant user assistant])
      expect(stored_messages.count { |row| row[:tool_call_id] == 'call_fake_legion' }).to eq(1)
    end
  end

  { execute_native_tool_loop: :dispatch_provider_request, execute_native_streaming_tool_loop: :dispatch_tool_stream }.each do |method, dispatch|
    it "preserves the original setup error in #{method}" do
      executor = executor_for(messages: [message(role: :user, content: 'Start a lookup.')])
      allow(executor).to receive(:native_dispatch_messages).and_raise(IOError, 'unavailable input')

      expect { executor.send(method) { |_chunk| nil } }.to raise_error(IOError, 'unavailable input')
      expect(executor.send(:context_store_generated_messages)).to be_empty
    end

    it "keeps the first completed round and discards a partial second round in #{method}" do
      executor = executor_for(messages: [message(role: :user, content: 'Run two lookups.')])
      replies = %w[first second].map do |id|
        call = Legion::Extensions::Llm::Canonical::ToolCall.build(id: id, name: 'lookup', arguments: { query: id })
        double(text: '', stop_reason: :tool_use, tool_calls: [call])
      end
      allow(executor).to receive(dispatch).and_return(*replies)
      allow(executor).to receive(:client_passthrough_tool_call?).and_return(false)
      allow(executor).to receive(:dispatch_native_tool_call) do |call, *_|
        raise IOError, 'interrupted lookup' if call.id == 'second'

        { status: :ok, result: 'first result' }
      end

      expect { executor.send(method) { |_chunk| nil } }.to raise_error(IOError, 'interrupted lookup')
      history = executor.send(:context_store_generated_messages)
      expect(history.map(&:role)).to eq(%i[assistant tool])
      expect(history.first.tool_calls.map(&:id)).to eq(['first'])
      expect(history.last.tool_call_id).to eq('first')
    end
  end

  it 'counts actually persisted generated intermediates when preserving the recent curation boundary' do
    oldest = tool_turn(number: 1, result: "old file line\n" * 50)
    recent = tool_turn(number: 2, result: "recent file line\n" * 50)
    seed_messages(messages: oldest + recent)
    old_tool = stored_messages.find { |row| row[:tool_call_id] == 'call_1' }
    recent_tool = stored_messages.find { |row| row[:tool_call_id] == 'call_2' }
    Legion::Settings[:llm][:context_curation][:enabled] = true
    Legion::Settings[:llm][:context_curation][:tool_result_max_chars] = 100
    Legion::Settings[:llm][:context_curation][:preserve_recent_turns] = 2
    MatrixHelper.register_legion_tool!
    FakeProvider.with_scenario(:server_tool_legion) do
      executor_for(messages: [message(role: :user, content: 'question-3')]).call
    end
    expect(Legion::LLM::Inference::Background.shutdown).to be true
    expect(stored_messages.size).to eq(12)
    expect(stored_messages.last(4).map { |row| row[:role] }).to eq(%i[user assistant tool assistant])
    expect(stored_messages[-3][:tool_calls].map(&:id)).to eq(['call_fake_legion'])
    expect(stored_messages[-2]).to include(tool_call_id: 'call_fake_legion', content: 'echo:ping')
    expect(stored_messages.last[:content]).to eq('tool result observed: ping')
    expect(summarized_source_ids).to include(old_tool[:id])
    expect(summarized_source_ids).not_to include(recent_tool[:id])
    expect(stored_messages.find { |row| row[:id] == recent_tool[:id] }[:content]).to eq(recent_tool[:content])
  end

  it 'keeps compacted-away occurrences recognized while dispatching the full original input' do
    history = [message(role: :user, content: 'old question ' * 40), message(role: :assistant, content: 'old answer ' * 40),
               message(role: :user, content: 'recent question'), message(role: :assistant, content: 'recent answer')]
    seed_messages(messages: history)
    retained_ids = stored_messages.last(2).map { |row| row[:id] }
    enable_compaction
    history << message(role: :user, content: 'next question')
    FakeProvider.with_scenario(:text) { executor_for(messages: history).call }
    rows = stored_messages
    expect(rows.first[:metadata]).to include(original_count: 4, preserved: 2)
    expect(rows.map { |row| row[:content] }.join).to include('Earlier context summarized.')
    expect(rows.select { |row| %w[user assistant].include?(row[:role].to_s) }.map { |row| row[:content] }).to eq(['recent question', 'recent answer', 'next question', 'Hello there.'])
    expect(rows.map { |row| row[:id] }).to include(*retained_ids)
    expect(FakeProvider.calls.last[:messages].last(history.size).map(&:text)).to eq(history.map(&:text))
  end

  it 'finishes a follower request from committed history without duplicating a blocked summarizer' do
    release = nil
    owner = nil
    follower = nil
    release = Queue.new
    entered = Queue.new
    seed_messages(messages: [message(role: :user, content: 'old question ' * 40),
                             message(role: :assistant, content: 'old answer ' * 40),
                             message(role: :user, content: 'recent question'),
                             message(role: :assistant, content: 'recent answer')])
    original_ids = stored_messages.map { |row| row[:id] }
    enable_compaction
    first_summary = true
    allow(Legion::LLM).to receive(:chat_direct) do
      if first_summary
        first_summary = false
        entered << true
        release.pop
        Struct.new(:content).new('owner summary')
      else
        Struct.new(:content).new('follower prompt summary')
      end
    end
    owner = Thread.new { executor_for(messages: [message(role: :user, content: 'owner request')]).send(:step_context_load) }
    Timeout.timeout(10) { entered.pop }
    follower = Thread.new do
      executor = executor_for(messages: [message(role: :user, content: 'follower request')])
      response = FakeProvider.with_scenario(:text) { executor.call }
      [response, FakeProvider.calls.last[:messages].map(&:text).join("\n")]
    end
    response, prompt = Timeout.timeout(10) { follower.value }
    expect(response.message[:content]).to eq('Hello there.')
    expect(prompt).to include('old question ' * 40, 'old answer ' * 40, 'recent question', 'recent answer')
    expect(prompt).not_to include('follower prompt summary')
    expect(Legion::LLM).to have_received(:chat_direct).once
    expect(stored_messages.first(4).map { |row| row[:id] }).to eq(original_ids)
    expect(stored_messages.map { |row| row[:content] }).not_to include('follower prompt summary')
    follower_ids = stored_messages.last(2).map { |row| row[:id] }
    release << true
    Timeout.timeout(10) { owner.value }
    expect(stored_messages.map { |row| row[:content] }).to include('owner summary', 'follower request', 'Hello there.')
    expect(stored_messages.last(4).map { |row| row[:id] }).to eq(original_ids.last(2) + follower_ids)
    expect(Legion::LLM).to have_received(:chat_direct).once
  ensure
    release << true if release
    follower&.kill
    follower&.join
    owner&.kill
    owner&.join
  end

  it 'propagates invalid generated storage after one successful provider call without partial writes or a retry' do
    seed_messages(messages: [message(role: :user, content: 'previous question'), message(role: :assistant, content: 'previous answer')])
    original = stored_messages
    executor = executor_for(messages: [message(role: :user, content: 'new question')])
    allow(executor).to receive(:context_store_generated_messages).and_return([{ role: :tool, content: 'noncanonical' }])
    expect { FakeProvider.with_scenario(:text) { executor.call } }.to raise_error(ArgumentError)
    expect(FakeProvider.calls.size).to eq(1)
    expect(stored_messages).to eq(original)
  end

  [false, true].each do |retry_enabled|
    it "retains the complete pending prompt and freezes retries, archive_enabled=#{retry_enabled} (H06-H08/H13)" do
      enable_archival
      original = 4.times.map { |index| message(role: index.even? ? :user : :assistant, content: "retained-original-#{index}") }
      seed_messages(messages: original)
      initial_ids = stored_messages.map { |row| row[:id] }
      submissions = []
      confirm = false
      allow(Legion::Apollo::Local).to receive(:ingest).and_wrap_original do |real, **payload|
        submissions << payload
        result = real.call(**payload)
        confirm ? result : { success: true, mode: :async }
      end
      executor_for(messages: [message(role: :user, content: 'first server-managed request')]).send(:step_context_load)
      seed_messages(messages: [message(role: :user, content: 'concurrent pending tail')])
      before_retry = stored_messages
      Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = retry_enabled
      pending = executor_for(messages: [message(role: :user, content: 'next server-managed request')])
      FakeProvider.with_scenario(:text) { pending.call }
      expect(pending.enrichments['context:conversation_history'].map { |row| row[:id] }).to eq(before_retry.map { |row| row[:id] })
      expect(stored_messages.map { |row| row[:id] }).to include(*before_retry.map { |row| row[:id] })
      expect(submissions.size).to eq(retry_enabled ? 2 : 1)
      confirm = true
      Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = true
      retried = executor_for(messages: [message(role: :user, content: 'confirmation request')])
      retried.send(:step_context_load)
      expect(submissions).to all(eq(submissions.first))
      expect(archive_rows.count).to eq(1)
      expect(archive_rows.first[:content]).not_to include('concurrent pending tail', 'next server-managed request')
      expect(stored_messages.map { |row| row[:id] }).not_to include(*initial_ids.first(2))
      expect(stored_messages.map { |row| row[:id] }).to include(*initial_ids.last(2))
      expect(stored_messages.map { |row| row[:content] }).to include('concurrent pending tail', 'next server-managed request', 'Hello there.')
      expect(retried.context_accounting[:counts][:archived_history_message_count]).to eq(2)
    end
  end

  it 'keeps a successful compaction and its exact pending archive while preserving later appends (H10/H11)' do
    enable_archival
    enable_compaction
    history = [message(role: :user, content: 'old question ' * 40), message(role: :assistant, content: 'old answer ' * 40),
               message(role: :user, content: 'recent question'), message(role: :assistant, content: 'recent answer')]
    seed_messages(messages: history)
    retained_answer_id = stored_messages.last[:id]
    submissions = []
    allow(Legion::Apollo::Local).to receive(:ingest).and_wrap_original do |real, **payload|
      submissions << payload
      result = real.call(**payload)
      submissions.size == 1 ? { success: true, mode: :async } : result
    end
    executor_for(messages: [message(role: :user, content: 'server-managed request')]).send(:step_context_load)
    expect(stored_messages.map { |row| row[:content] }.join).to include('Earlier context summarized.')
    expect(stored_messages.map { |row| row[:content] }).not_to include(history.first.content)
    compacted_ids = stored_messages.first(2).map { |row| row[:id] }
    tail = Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: 'after compaction')
    retrying = executor_for(messages: [message(role: :user, content: 'next server-managed request')])
    retrying.send(:step_context_load)
    expect(submissions.size).to eq(2)
    expect(submissions.last).to eq(submissions.first)
    expect(archive_rows.count).to eq(1)
    expect(stored_messages.size).to eq(4)
    expect(stored_messages.map { |row| row[:content] }.join).to include('Earlier context summarized.')
    expect(stored_messages.map { |row| row[:id] } & compacted_ids).to eq([])
    expect(stored_messages.last(2).map { |row| row[:content] }).to eq(['recent answer', tail[:content]])
    expect(stored_messages[-2][:id]).to eq(retained_answer_id)
    expect(stored_messages.last[:id]).to eq(tail[:id])
    expect(Legion::LLM).to have_received(:chat_direct).once
  end

  [false, true].each do |retry_enabled|
    it "continues bounded independent compaction through uncertain archive retries, enabled=#{retry_enabled}" do
      enable_archival
      seed_messages(messages: 8.times.map { |index| message(role: :user, content: "original-#{index} " * 40) })
      original_ids = stored_messages.map { |row| row[:id] }
      submissions = []
      confirm = false
      allow(Legion::Apollo::Local).to receive(:ingest).and_wrap_original do |real, **payload|
        submissions << payload
        result = real.call(**payload)
        confirm ? result : { success: true, mode: :async }
      end
      executor_for(messages: [message(role: :user, content: 'prepare archive')]).send(:step_context_load)
      enable_compaction
      Legion::Settings[:llm][:conversation][:target_tokens] = 1
      Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = retry_enabled
      summary_number = 0
      allow(Legion::LLM).to receive(:chat_direct) do
        summary_number += 1
        Struct.new(:content).new("independent-summary-#{summary_number}")
      end

      3.times do |index|
        executor = executor_for(messages: [message(role: :user, content: "pending-turn-#{index}")])
        FakeProvider.with_scenario(:text) { executor.call }
        expect(stored_messages.size).to eq(6)
        expect(executor.enrichments['context:conversation_history'].map { |row| row[:content] })
          .to include("independent-summary-#{index + 1}")
        expect(stored_messages.last(2).map { |row| row[:content] }).to eq(["pending-turn-#{index}", 'Hello there.'])
      end
      expect(stored_messages.map { |row| row[:id] } & original_ids).to eq([])
      expect(submissions.size).to eq(retry_enabled ? 4 : 1)
      tail_ids = stored_messages.last(2).map { |row| row[:id] }
      confirm = true
      Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = true
      executor_for(messages: [message(role: :user, content: 'confirm archive')]).send(:step_context_load)
      expect(stored_messages.size).to eq(4)
      expect(stored_messages.map { |row| row[:content] }).to include('independent-summary-4')
      expect(stored_messages.last(2).map { |row| row[:id] }).to eq(tail_ids)
      expect(stored_messages.map { |row| row[:id] } & original_ids).to eq([])
      expect(submissions).to all(eq(submissions.first))
      expect(archive_rows.count).to eq(1)
      expect(archive_rows.first[:content]).not_to include('pending-turn-', 'independent-summary-')
      expect(Legion::LLM).to have_received(:chat_direct).exactly(4).times
    end
  end

  it 'does not roll back or resubmit confirmed archival when post-commit bookkeeping fails' do
    enable_archival
    seed_messages(messages: 4.times.map { |index| message(role: :user, content: "owned-#{index}") })
    original_ids = stored_messages.map { |row| row[:id] }
    executor = executor_for(messages: [message(role: :user, content: 'server-managed request')])
    allow(executor).to receive(:record_history_archive).and_raise(IOError, 'bookkeeping failed')
    expect { executor.send(:step_context_load) }.to raise_error(IOError, 'bookkeeping failed')
    expect(stored_messages.map { |row| row[:id] }).to eq(original_ids.last(2))
    expect(archive_rows.count).to eq(1)
    expect(Legion::Apollo::Local).not_to receive(:ingest)
    executor_for(messages: [message(role: :user, content: 'retry after bookkeeping failure')]).send(:step_context_load)
    expect(stored_messages.map { |row| row[:id] }).to eq(original_ids.last(2))
  end
end
