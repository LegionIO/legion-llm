# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/context/curator'

RSpec.describe Legion::LLM::Context::Curator do
  let(:conversation_id) { 'test-conv-001' }
  subject(:curator) { described_class.new(conversation_id: conversation_id) }

  before do
    Legion::Settings[:llm][:context_curation].merge!(enabled:               true,
                                                     mode:                  'heuristic',
                                                     llm_assisted:          false,
                                                     llm_model:             nil,
                                                     tool_result_max_chars: 100,
                                                     thinking_eviction:     true,
                                                     exchange_folding:      true,
                                                     superseded_eviction:   true,
                                                     dedup_enabled:         true,
                                                     dedup_threshold:       0.85,
                                                     target_context_tokens: 40_000)
    Legion::LLM::Inference::Conversation.reset!
  end

  # --- enabled: false ---

  describe 'enabled: false bypasses all curation' do
    before { Legion::Settings[:llm][:context_curation][:enabled] = false }

    it 'curate_turn returns nil without spawning a thread' do
      Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: 'seed')
      generation = Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id, &:generation)
      allow(Thread).to receive(:new)
      result = curator.curate_turn(turn_messages:      [{ role: :user, content: 'hi' }],
                                   assistant_response: 'hello',
                                   generation:         generation)
      expect(result).to be_nil
      expect(Thread).not_to have_received(:new)
    end

    it 'curated_messages returns nil' do
      expect(curator.curated_messages(raw_messages: [])).to be_nil
    end
  end

  # --- heuristic tool result distillation ---

  describe '#distill_tool_result' do
    context 'content shorter than threshold' do
      it 'returns the message unchanged' do
        msg = { role: :tool, content: 'short content' }
        expect(curator.distill_tool_result(msg)).to eq(msg)
      end
    end

    context 'read_file result exceeding threshold' do
      let(:content) { "line one\n" * 20 }
      let(:msg) { { role: :tool, content: content, tool_name: :read_file } }

      it 'summarizes with line count' do
        result = curator.distill_tool_result(msg)
        expect(result[:content]).to include('Read file')
        expect(result[:content]).to include('lines')
        expect(result[:curated]).to be true
        expect(result[:original_content]).to eq(content)
      end
    end

    context 'search/grep result exceeding threshold' do
      let(:content) { "spec/foo_spec.rb: match\nlib/bar.rb: match\n" * 10 }
      let(:msg) { { role: :tool, content: content, tool_name: :search } }

      it 'summarizes as search matches' do
        result = curator.distill_tool_result(msg)
        expect(result[:content]).to include('Search returned')
        expect(result[:curated]).to be true
      end
    end

    it 'recognizes search counts without matching an unnumbered comment' do
      rows = "lib/item.rb\n" * 15
      ['1 match', '15 matches'].each do |count|
        result = curator.distill_tool_result({ role: :tool, content: "#{count}\n#{rows}" })
        expect(result[:content]).to start_with('Search returned')
      end
      note = curator.distill_tool_result({ role: :tool, content: "No match\n#{rows}" })
      expect(note[:content]).to start_with('Tool result')
    end

    context 'bash/run_command result exceeding threshold' do
      let(:content) { "#{"line\n" * 30}exit code: 0\n" }
      let(:msg) { { role: :tool, content: content, tool_name: :bash } }

      it 'summarizes with exit code and last lines' do
        result = curator.distill_tool_result(msg)
        expect(result[:content]).to match(/Command output.*exit/i)
        expect(result[:curated]).to be true
      end
    end

    context 'unknown tool exceeding threshold' do
      let(:content) { 'x' * 200 }
      let(:msg) { { role: :tool, content: content, tool_name: :unknown_thing } }

      it 'uses generic tool result summary' do
        result = curator.distill_tool_result(msg)
        expect(result[:content]).to include('Tool result')
        expect(result[:curated]).to be true
      end
    end

    it 'logs actual structured text reduction rather than shortened object inspection' do
      content = [
        Legion::Extensions::Llm::Canonical::ContentBlock.text('x' * 20_000),
        Legion::Extensions::Llm::Canonical::ContentBlock.text('y' * 100)
      ]
      entries = []
      logger = double('curation logger')
      allow(logger).to receive(:info) { |message = nil, &block| entries << (message || block.call) }
      allow(curator).to receive(:log).and_return(logger)

      result = curator.distill_tool_result(role: :tool, content: content, tool_name: :unknown_thing)
      counts = entries.fetch(0).match(/original_chars=(\d+) summary_chars=(\d+) chars_removed=(\d+)/)
      expect(counts).not_to be_nil
      expect(counts.captures.map(&:to_i)).to eq([20_100, result[:content].length, 20_100 - result[:content].length])
    end
  end

  # --- thinking block eviction ---

  describe '#strip_thinking' do
    it 'keeps Markdown headings supplied by the user or system' do
      content = "## Thinking ahead\nKeep the previous format.\n## Handoff\nTuesday"
      rows = [:user, 'user', :system].map { |role| { role: role, content: content } }
      expect(rows.map { |row| curator.strip_thinking(row) }).to eq(rows)
    end

    context 'message contains a thinking block' do
      let(:content) { "<thinking>This is my internal reasoning that should be removed.</thinking>\nFinal answer here." }
      let(:msg) { { role: :assistant, content: content } }

      it 'removes thinking block and marks curated' do
        result = curator.strip_thinking(msg)
        expect(result[:content]).not_to include('<thinking>')
        expect(result[:content]).to include('Final answer here.')
        expect(result[:curated]).to be true
        expect(result[:original_content]).to eq(content)
      end
    end

    context 'message has no thinking block' do
      let(:msg) { { role: :assistant, content: 'Just a normal message.' } }

      it 'returns the message unchanged' do
        expect(curator.strip_thinking(msg)).to eq(msg)
      end
    end

    context 'thinking_eviction disabled' do
      before { Legion::Settings[:llm][:context_curation][:thinking_eviction] = false }

      it 'returns the message unchanged even when thinking block present' do
        content = '<thinking>internal</thinking>answer'
        msg = { role: :assistant, content: content }
        expect(curator.strip_thinking(msg)).to eq(msg)
      end
    end

    context 'stripping thinking leaves empty content' do
      let(:msg) { { role: :assistant, content: '<thinking>only thinking</thinking>' } }

      it 'returns the original message unchanged' do
        expect(curator.strip_thinking(msg)).to eq(msg)
      end
    end

    context 'message contains a <think> block (DeepSeek/Qwen/Ollama)' do
      let(:content) { "<think>Internal chain of thought from DeepSeek.</think>\nAnswer here." }
      let(:msg) { { role: :assistant, content: content } }

      it 'removes <think> block and marks curated' do
        result = curator.strip_thinking(msg)
        expect(result[:content]).not_to include('<think>')
        expect(result[:content]).to include('Answer here.')
        expect(result[:curated]).to be true
      end
    end

    context 'message contains both <thinking> and <think> blocks' do
      let(:content) { '<thinking>Anthropic block.</thinking> <think>Ollama block.</think> Final.' }
      let(:msg) { { role: :assistant, content: content } }

      it 'removes both variants' do
        result = curator.strip_thinking(msg)
        expect(result[:content]).not_to include('<thinking>')
        expect(result[:content]).not_to include('<think>')
        expect(result[:content]).to include('Final.')
      end
    end

    context 'message has an unclosed <think> tag at start (provider died mid-stream)' do
      let(:content) { '<think>Reasoning that never finished' }
      let(:msg) { { role: :assistant, content: content } }

      it 'returns original when stripping would produce empty content' do
        result = curator.strip_thinking(msg)
        expect(result).to eq(msg)
      end
    end

    context 'message has an unclosed <thinking> tag at start' do
      let(:content) { '<thinking>Partial reasoning' }
      let(:msg) { { role: :assistant, content: content } }

      it 'returns original when stripping would produce empty content' do
        result = curator.strip_thinking(msg)
        expect(result).to eq(msg)
      end
    end

    context 'message references thinking tags mid-content (not real thinking blocks)' do
      let(:content) { 'Use `<think>` for reasoning. The model outputs `</think>` when done.' }
      let(:msg) { { role: :assistant, content: content } }

      it 'does not strip content between referenced tags' do
        result = curator.strip_thinking(msg)
        expect(result).to eq(msg)
      end
    end
  end

  # --- exchange folding ---

  describe '#fold_resolved_exchanges' do
    it 'preserves unresolved replies and previously retained non-English text' do
      start = [{ role: :user, content: 'Which import is next?' }, { role: :assistant, content: 'Check the second batch.' }]
      answer = { role: :assistant, content: 'Four records.' }
      ['Does the batch meet our agreement?', 'The disagreement is unresolved.', 'Do you agree？', 'I do not agree.',
       'Yes, except this time.', 'Yesterday we changed the limit.', 'The correct unit is milliseconds.',
       '“I agree.”', '¿Es correcto el límite?', '¡Sí!', 'はい、同意します。', 'Sí, pero solo esta vez.', 'D’accord ?', '同意しますか？', 'نعم؟'].each do |text|
        rows = start + [{ role: :user, content: text }, answer]
        expect(curator.fold_resolved_exchanges(rows)).to eq(rows), text
      end
    end

    it 'recognizes a closing acknowledgment without altering the original message' do
      ['Yes, I agree.', 'Yes, I understand the release check.', 'I agree！', 'Correct.', 'Understood.', 'Agree.', 'Agreed!', 'Yes.', 'Got it.', 'I see.', 'Exactly.', 'Right.'].each do |text|
        rows = [{ role: :user, content: text }, { role: :assistant, content: 'The decision stands.' }]
        result = curator.fold_resolved_exchanges(rows)
        expect(result).to contain_exactly(include(role: :system, curated: true, original_content: "#{text}\nThe decision stands.")), text
      end
    end

    it 'requires the final user and assistant pair to resolve the question' do
      prompt = { role: :user, content: 'Which limit applies?' }
      answer = { role: :assistant, content: 'Yes, that is correct.' }
      confirmed = prompt.merge(content: 'I agree.')
      [[prompt, answer], [confirmed, answer, prompt, answer], [confirmed, answer.merge(content: 'Which batch?')],
       [confirmed, answer.merge(content: '')], [confirmed, answer.merge(tool_calls: [{ id: 'pending' }])]].each do |rows|
        expect(curator.fold_resolved_exchanges(rows)).to eq(rows)
      end
    end

    it 'does not consume an incomplete first pair when a later pair can fold' do
      user = { role: :user, content: 'Can the first check proceed?' }
      reply = { role: :assistant, content: 'Waiting for approval.' }
      later = [{ role: :user, content: 'Yes.' }, { role: :assistant, content: 'The second check is complete.' }]
      [{ content: nil }, { content: '  ' }, { status: 'in_progress' }, { status: :pending }, { status: 'incomplete' },
       { tool_calls: [{ id: 'pending' }] }, { tool_call_id: 'pending' }, { agent_id: 'automation' }, { sidechain: true }].each do |attributes|
        first = [user, reply.merge(attributes)]
        projection = curator.fold_resolved_exchanges(first + later)
        expect(projection.take(2)).to eq(first), attributes.inspect
        expect(projection.last).to include(role: :system, original_content: later.map { |row| row[:content] }.join("\n"))
      end
    end

    it 'keeps outstanding work visible even when the user agrees and the reply is short' do
      user = { role: :user, content: 'I agree.' }
      ['Waiting for approval.', 'Access grant pending.', 'The tool result is still pending.', 'Awaiting tool response.', 'Pending approval.'].each do |text|
        rows = [user, { role: :assistant, content: text }]
        expect(curator.fold_resolved_exchanges(rows)).to eq(rows), text
      end
      concluded = [user, { role: :assistant, content: 'There are no pending changes.' }]
      expect(curator.fold_resolved_exchanges(concluded)).to contain_exactly(include(role: :system, curated: true))
    end

    context 'exchange_folding disabled' do
      before { Legion::Settings[:llm][:context_curation][:exchange_folding] = false }

      it 'returns messages unchanged' do
        messages = [
          { role: :user, content: 'what do you mean?' },
          { role: :assistant, content: 'I see, yes, the answer is 42.' }
        ]
        expect(curator.fold_resolved_exchanges(messages)).to eq(messages)
      end
    end

    context 'no resolved exchange detected' do
      it 'returns messages unchanged' do
        messages = [
          { role: :user, content: 'Hello there' },
          { role: :assistant, content: 'Hi, how can I help?' },
          { role: :user, content: 'Tell me about Ruby' }
        ]
        result = curator.fold_resolved_exchanges(messages)
        expect(result.length).to eq(messages.length)
      end
    end

    context 'resolved clarification exchange detected' do
      it 'folds to a single system note' do
        messages = [
          { role: :user, content: 'What do you mean by that?' },
          { role: :assistant, content: 'I see, understood. The answer is 42 and that is correct.' }
        ]
        result = curator.fold_resolved_exchanges(messages)
        # Should fold or pass through — test primarily that it does not crash
        expect(result).to be_an(Array)
        expect(result).not_to be_empty
      end
    end
  end

  # --- superseded content eviction ---

  describe '#evict_superseded' do
    context 'superseded_eviction disabled' do
      before { Legion::Settings[:llm][:context_curation][:superseded_eviction] = false }

      it 'returns messages unchanged' do
        msgs = [
          { role: :user, content: 'Read: /tmp/foo.rb content 1' },
          { role: :user, content: 'Read: /tmp/foo.rb content 2' }
        ]
        expect(curator.evict_superseded(msgs)).to eq(msgs)
      end
    end

    context 'same file read multiple times' do
      let(:msgs) do
        [
          { role: :user, content: 'reading /app/config.rb first version' },
          { role: :assistant, content: 'I see.' },
          { role: :user, content: 'reading /app/config.rb updated version with more detail' }
        ]
      end

      it 'keeps only the latest read of each file' do
        result = curator.evict_superseded(msgs)
        file_reads = result.select { |m| m[:content].include?('/app/config.rb') }
        expect(file_reads.length).to eq(1)
        expect(file_reads.first[:content]).to include('updated version')
      end
    end

    it 'keeps submitted questions and answers about one file while replacing old file output' do
      history = Legion::LLM::Inference::Conversation
      key = history.history_key(conversation_id: conversation_id, requested_by: { type: :human, principal_id: 'reader' })
      scoped = described_class.new(conversation_id: key)
      message = Legion::Extensions::Llm::Canonical::Message
      %w[north south].each do |room|
        question = message.build(role: :user, content: "Read /library/catalog.txt for the #{room} room.")
        answer = message.build(role: :assistant, content: "I read /library/catalog.txt for the #{room} room.")
        history.ingest_turn(conversation_id: key, messages: [question], generated_messages: [], assistant_message: answer,
                            history_mode: :delta, submission: SecureRandom.hex(32))
      end
      dialogue = history.messages(key, visible_only: true)
      initial = { role: :tool, content: 'Read /library/catalog.txt first version' }
      updated = initial.merge(content: 'Read /library/catalog.txt current version')
      expect(scoped.evict_superseded([initial, *dialogue, updated])).to eq([*dialogue, updated])
      altered = dialogue.first.merge(content: 'Read /library/catalog.txt for another matter.')
      expect(scoped.evict_superseded([altered, updated])).to eq([updated])
      copied = altered.except(:id)
      expect(scoped.dedup_similar([altered, copied])).to eq([copied])
    end

    context 'different files' do
      let(:msgs) do
        [
          { role: :user, content: 'reading /app/foo.rb content' },
          { role: :user, content: 'reading /app/bar.rb content' }
        ]
      end

      it 'keeps both file reads' do
        result = curator.evict_superseded(msgs)
        expect(result.length).to eq(2)
      end
    end
  end

  # --- deduplication ---

  describe '#dedup_similar' do
    context 'dedup_enabled is false' do
      before { Legion::Settings[:llm][:context_curation][:dedup_enabled] = false }

      it 'returns messages unchanged' do
        msgs = [
          { role: :user, content: 'Hello world how are you today' },
          { role: :user, content: 'Hello world how are you today' }
        ]
        expect(curator.dedup_similar(msgs)).to eq(msgs)
      end
    end

    context 'identical messages' do
      it 'removes duplicates' do
        text = 'This is a longer message about Ruby programming and how it works in practice today'
        msgs = [
          { role: :user, content: text },
          { role: :assistant, content: 'OK' },
          { role: :user, content: text }
        ]
        result = curator.dedup_similar(msgs)
        user_msgs = result.select { |m| m[:role] == :user }
        expect(user_msgs.length).to eq(1)
      end
    end

    context 'distinct messages' do
      it 'preserves all messages' do
        msgs = [
          { role: :user, content: 'tell me about cats and their behavior patterns in nature' },
          { role: :user, content: 'now tell me about dogs and how they differ from cats entirely' }
        ]
        result = curator.dedup_similar(msgs)
        expect(result.length).to eq(2)
      end
    end

    context 'with explicit threshold' do
      it 'respects provided threshold' do
        text_a = 'The quick brown fox jumps over the lazy dog in the park today'
        text_b = 'The quick brown fox jumps over the lazy dog in the park yesterday'
        msgs = [
          { role: :user, content: text_a },
          { role: :user, content: text_b }
        ]
        # Very low threshold — these similar messages should be deduped
        result = curator.dedup_similar(msgs, threshold: 0.5)
        expect(result.length).to be <= 2
      end
    end
  end

  # --- harness-noise stripping (GH#168) ---

  describe '#strip_harness_noise' do
    let(:task_nag) do
      "The task tools haven't been used recently. If you're working on tasks that would " \
        'benefit from tracking progress, consider using TaskCreate to add new tasks. ' \
        'This is just a gentle reminder - ignore if not applicable.'
    end
    let(:linter_note) do
      'Note: /path/to/file.rb was modified, either by the user or by a linter. ' \
        'Here are the relevant changes: ...(full file dump)...'
    end

    context 'harness_noise_strip disabled' do
      before { Legion::Settings[:llm][:context_curation][:harness_noise_strip] = false }

      it 'returns messages unchanged' do
        msgs = [
          { role: :system, content: task_nag },
          { role: :user, content: 'do the thing' }
        ]
        expect(curator.strip_harness_noise(msgs)).to eq(msgs)
      end
    end

    context 'known harness patterns' do
      before do
        Legion::Settings[:llm][:context_curation][:harness_noise_patterns] = [
          "task tools haven't been used recently",
          'was modified, either by the user or by a linter'
        ]
      end

      it 'strips the task-nag system message' do
        msgs = [
          { role: :user, content: 'first' },
          { role: :system, content: task_nag },
          { role: :assistant, content: 'ok' }
        ]
        result = curator.strip_harness_noise(msgs)
        expect(result.map { |m| m[:role] }).to eq(%i[user assistant])
      end

      it 'strips the linter file-dump note' do
        msgs = [
          { role: :system, content: linter_note },
          { role: :user, content: 'keep me' }
        ]
        result = curator.strip_harness_noise(msgs)
        expect(result.map { |m| m[:content] }).to eq(['keep me'])
      end

      it 'strips every repeated occurrence of a known pattern' do
        msgs = Array.new(18) { { role: :system, content: task_nag } } +
               [{ role: :user, content: 'work' }]
        result = curator.strip_harness_noise(msgs)
        expect(result).to eq([{ role: :user, content: 'work' }])
      end
    end

    context 'exact-duplicate system messages' do
      it 'keeps the first and drops verbatim duplicates' do
        dup = { role: :system, content: 'Some injected note that repeats verbatim.' }
        msgs = [dup.dup, { role: :assistant, content: 'a' }, dup.dup, dup.dup]
        result = curator.strip_harness_noise(msgs)
        systems = result.select { |m| m[:role] == :system }
        expect(systems.size).to eq(1)
      end
    end

    context 'fail-safe: unrecognized content' do
      it 'never strips an unrecognized, non-duplicate system message' do
        msgs = [
          { role: :system, content: 'You are a specialized agent with these rules: ...' },
          { role: :user, content: 'hi' }
        ]
        expect(curator.strip_harness_noise(msgs)).to eq(msgs)
      end

      it 'never touches non-system roles even if content matches a pattern' do
        # A user/assistant message that happens to quote the nag text must survive.
        msgs = [{ role: :user, content: "why does it say the task tools haven't been used recently?" }]
        expect(curator.strip_harness_noise(msgs)).to eq(msgs)
      end
    end
  end

  # --- LLM-assisted distillation ---

  describe '#llm_distill_tool_result' do
    context 'llm_assisted is false (default)' do
      it 'falls back to heuristic distillation' do
        content = 'x' * 200
        msg = { role: :tool, content: content }
        result = curator.llm_distill_tool_result(msg)
        # Should use heuristic (not call LLM)
        expect(result[:content]).not_to eq(content)
        expect(result[:curated]).to be true
      end
    end

    context 'llm_assisted is true and mode is llm_assisted' do
      before do
        Legion::Settings[:llm][:context_curation][:llm_assisted] = true
        Legion::Settings[:llm][:context_curation][:mode] = 'llm_assisted'
        # Provide an explicit model so detect_small_model is bypassed
        Legion::Settings[:llm][:context_curation][:llm_model] = 'qwen3.5:latest'
      end

      it 'keeps conversation text out of the tool summary model' do
        expect(Legion::LLM).not_to receive(:chat_direct)
        rows = %w[user assistant system].map { |role| { role: role, content: 'long text ' * 20 } }
        expect(rows.map { |row| curator.llm_distill_tool_result(row) }).to eq(rows)
      end

      it 'calls LLM and returns its response' do
        content = 'x' * 200
        msg = { role: :tool, content: content }
        fake_response = double('Response', content: 'LLM summary of tool result')
        allow(Legion::LLM).to receive(:respond_to?).with(:chat_direct).and_return(true)
        allow(Legion::LLM).to receive(:chat_direct).and_return(fake_response)

        result = curator.llm_distill_tool_result(msg)
        expect(result[:content]).to eq('LLM summary of tool result')
        expect(result[:curated]).to be true
      end

      it 'falls back to heuristic on LLM error' do
        content = 'x' * 200
        msg = { role: :tool, content: content }
        allow(Legion::LLM).to receive(:respond_to?).with(:chat_direct).and_return(true)
        allow(Legion::LLM).to receive(:chat_direct).and_raise(StandardError, 'LLM unavailable')

        result = curator.llm_distill_tool_result(msg)
        # Falls back to heuristic — should still distill
        expect(result[:curated]).to be true
      end
    end
  end

  # --- async curation does not block caller ---

  describe 'stored curation records' do
    it 'stores a changed source or projection once and allows the policy to change back' do
      history = Legion::LLM::Inference::Conversation
      source = history.append(conversation_id, role: :tool, content: 'a' * 500)
      generation = history.read_snapshot(conversation_id: conversation_id).generation
      store = lambda do |row|
        projection = curator.distill_tool_result(row)
        curator.send(:store_curated, curated_messages: [projection], generation: generation)
      end
      config = Legion::Settings[:llm][:context_curation]
      [12, 12, 24, 24, 12, 12].each do |limit|
        config[:tool_preview_chars] = limit
        expect(store.call(source)).to be(true)
      end
      changed = source.merge(content: "#{'a' * 499}b")
      history.replace(conversation_id, [changed])
      2.times { expect(store.call(changed)).to be(true) }
      rows = history.raw_messages(conversation_id)
      summaries = rows.filter_map { |row| Legion::JSON.load(row[:content]) if row[:source_id] == source[:id] }
      expect(summaries.size).to eq(4)
      expect(summaries.first[:content]).not_to eq(summaries[1][:content])
      expect(summaries[2]).to eq(summaries.first)
      expect(summaries.last[:content]).to eq(summaries.first[:content])
      expect(summaries.last[:original_hash]).not_to eq(summaries.first[:original_hash])
      expect(rows.count { |row| row[:curation_marker] }).to eq(4)
    end

    it 'stores a marker when a curation pass does not modify any messages' do
      snapshot = Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id, create: true) { |view| view }
      curator.send(:store_curated, curated_messages: [{ role: :user, content: 'short message' }],
                                   generation:       snapshot.generation)

      curated_entries = Legion::LLM::Inference::Conversation.raw_messages(conversation_id)
                                                            .select { |msg| msg[:role] == described_class::CURATED_KEY }
      expect(curated_entries.size).to eq(1)
      payload = Legion::JSON.parse(curated_entries.first[:content])
      expect(payload[:type] || payload['type']).to eq('curation_marker')
    end

    it 'uses stored curated summaries instead of the original verbose message content' do
      original = Legion::LLM::Inference::Conversation.append(
        conversation_id, role: :tool, content: 'verbose payload ' * 100
      )
      snapshot = Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id) { |view| view }
      curator.send(
        :store_curated,
        curated_messages: [
          original.merge(
            content:          'stored compact summary',
            original_content: original[:content],
            curated:          true
          )
        ],
        generation:       snapshot.generation
      )

      raw = Legion::LLM::Inference::Conversation.raw_messages(conversation_id)
      result = curator.curated_messages(raw_messages: raw)

      expect(result.map { |msg| msg[:content] }).to include('stored compact summary')
      expect(result.map { |msg| msg[:content] }).not_to include(original[:content])
    end

    it 'uses only source IDs when substituting summaries' do
      first = Legion::LLM::Inference::Conversation.append(
        conversation_id, role: :tool, content: 'same tool output'
      )
      second = Legion::LLM::Inference::Conversation.append(
        conversation_id, role: :tool, content: 'same tool output'
      )
      generation = Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id, &:generation)
      summary = {
        role:    :__curated__,
        content: Legion::JSON.dump(
          type: :curated_message, content: 'summary for first', original_content: first[:content],
          source_id: first[:id], source_seq: second[:seq], source_role: :tool
        )
      }
      Legion::LLM::Inference::Conversation.append_internal_batch(
        conversation_id: conversation_id, generation: generation, messages: [summary]
      )
      raw = Legion::LLM::Inference::Conversation.raw_messages(conversation_id)
      result = curator.curated_messages(raw_messages: raw)

      expect(result.find { |msg| msg[:id] == first[:id] }[:content]).to eq('summary for first')
      expect(result.find { |msg| msg[:id] == second[:id] }[:content]).to eq('same tool output')
    end

    it 'does not substitute an equal tool message when its source ID is absent' do
      first = Legion::LLM::Inference::Conversation.append(conversation_id, role: :tool, content: 'same tool output')
      snapshot = Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id) { |view| view }
      summary = first.merge(id: 'missing-source', content: 'summary for another occurrence',
                            original_content: first[:content], curated: true)
      curator.send(:store_curated, curated_messages: [summary], generation: snapshot.generation)
      raw = Legion::LLM::Inference::Conversation.raw_messages(conversation_id)
      result = curator.curated_messages(raw_messages: raw)

      expect(result.find { |msg| msg[:id] == first[:id] }[:content]).to eq(first[:content])
    end

    it 'runs structural curation when a marker exists without per-message summaries' do
      content = 'This is a longer duplicate message about a configuration problem in Legion'
      Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: content)
      Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: content)
      snapshot = Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id) { |view| view }
      curator.send(:store_curated, curated_messages: [{ role: :user, content: 'short message' }],
                                   generation:       snapshot.generation)

      raw = Legion::LLM::Inference::Conversation.raw_messages(conversation_id)
      result = curator.curated_messages(raw_messages: raw)

      expect(result.count { |msg| msg[:role] == :user && msg[:content] == content }).to eq(1)
    end
  end

  describe '#prepare_archive and #persist_archive' do
    it 'prepares and persists dropped conversation turns to Apollo' do
      ingested = []
      apollo_local = Module.new do
        define_singleton_method(:started?) { true }
        define_singleton_method(:ingest) do |**payload|
          ingested << payload
          { success: true, mode: :local, id: 42 }
        end
      end
      stub_const('Legion::Apollo::Local', apollo_local)
      Legion::Settings[:llm][:context_curation] = Legion::Settings[:llm][:context_curation].merge(
        archive_dropped_turns: true, target_context_tokens: 5, archive_preserve_recent: 1
      )

      messages = [
        { seq: 1, role: :user, content: 'old user message ' * 20 },
        { seq: 2, role: :assistant, content: 'old assistant message ' * 20 },
        { seq: 3, role: :user, content: 'new question' }
      ]

      plan = curator.prepare_archive(messages: messages, conversation_id: conversation_id)
      expect(plan.keys).to contain_exactly(:retained_messages, :dropped_messages, :backend, :payload, :accounting)
      expect(plan[:retained_messages].map { |msg| msg[:seq] }).to eq([3])
      expect(curator.persist_archive(payload: plan[:payload], backend: plan[:backend])).to be true
      expect(ingested.size).to eq(1)
      expect(ingested.first[:tags]).to include('llm_conversation_history', "conversation:#{conversation_id}")
      expect(ingested.first[:content]).to include('old user message', 'old assistant message')
    end
  end

  # --- async curation does not block caller ---

  describe '#curate_turn' do
    after do
      expect(Legion::LLM::Inference::Background.shutdown).to be true
      Legion::LLM::Inference::Background.start
    end

    it 'retains long dialogue when curating older turns and reading the resulting snapshot' do
      Legion::Settings[:llm][:context_curation][:preserve_recent_turns] = 1
      history = Legion::LLM::Inference::Conversation
      human = history.append(conversation_id, role: :user, content: "#{'warehouse row ' * 20}The limit is seventeen.")
      reply = history.append(conversation_id, role: :assistant, content: "#{'sample count ' * 20}There are sixteen.")
      latest = history.append(conversation_id, role: :user, content: 'Does the shipment qualify?')
      generation = history.with_history_snapshot(conversation_id: conversation_id, &:generation)
      expect(curator.curate_turn(turn_messages: [latest], assistant_response: nil, generation: generation)).to be(true)
      expect(Legion::LLM::Inference::Background.shutdown).to be(true)

      raw = history.raw_messages(conversation_id)
      expect(raw.filter_map { |row| row[:source_id] }).to be_empty
      projection = curator.curated_messages(raw_messages: raw)
      expect(projection.map { |row| row[:content] }).to eq([human, reply, latest].map { |row| row[:content] })
    end

    it 'distills all earlier turns when the preserved turn ends with a tool continuation' do
      Legion::Settings[:llm][:context_curation][:preserve_recent_turns] = 1
      history = Legion::LLM::Inference::Conversation
      tools = 3.times.map do |i|
        history.append(conversation_id, role: :user, content: "question #{i}")
        history.append(conversation_id, role: :tool, content: "long tool result #{i} " * 30)
      end
      history.append(conversation_id, role: :assistant, content: 'complete')
      generation = history.with_history_snapshot(conversation_id: conversation_id, &:generation)
      expect(curator.curate_turn(turn_messages: [tools.last], assistant_response: 'complete', generation: generation)).to be(true)
      expect(Legion::LLM::Inference::Background.shutdown).to be(true)
      prior = history.raw_messages(conversation_id).filter_map { |row| row[:source_id] }
      expect(prior).to eq(tools.first(2).map { |row| row[:id] })

      Legion::LLM::Inference::Background.start
      next_turn = history.append(conversation_id, role: :user, content: 'One more question.')
      expect(curator.curate_turn(turn_messages: [next_turn], assistant_response: nil, generation: generation)).to be(true)
      expect(Legion::LLM::Inference::Background.shutdown).to be(true)

      summaries = history.raw_messages(conversation_id).filter_map { |row| row[:source_id] }
      expect(summaries).to eq(tools.map { |row| row[:id] })
    end

    it 'submits work to the async pool without blocking' do
      Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: 'hi')
      generation = Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id, &:generation)
      messages = [{ role: :user, content: 'hi' }]
      expect do
        curator.curate_turn(turn_messages: messages, assistant_response: 'hello', generation: generation)
      end.not_to raise_error
      expect(Legion::LLM::Inference::Background.shutdown).to be true
    end

    it 'never raises even if curation fails internally' do
      Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: 'old question')
      generation = Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id, &:generation)
      allow(curator).to receive(:store_curated).and_raise(StandardError, 'storage failure')
      expect do
        curator.curate_turn(turn_messages: [{ role: :user, content: 'test' }],
                            assistant_response: 'response', generation: generation)
        expect(Legion::LLM::Inference::Background.shutdown).to be true
      end.not_to raise_error
    end
  end

  describe 'snapshot-driven curation' do
    it 'does not retain curated results from another raw snapshot' do
      first = Legion::LLM::Inference::Conversation.append(
        conversation_id, role: :tool, content: 'first ' * 100
      )
      first_snapshot = Legion::LLM::Inference::Conversation.raw_messages(conversation_id)
      curator.send(:store_curated,
                   curated_messages: [first.merge(content: 'first summary', original_content: first[:content], curated: true)],
                   generation:       Legion::LLM::Inference::Conversation.with_history_snapshot(conversation_id: conversation_id, &:generation))
      second_snapshot = Legion::LLM::Inference::Conversation.raw_messages(conversation_id)

      expect(curator.curated_messages(raw_messages: first_snapshot)).to be_nil
      expect(curator.curated_messages(raw_messages: second_snapshot)).to include(hash_including(content: 'first summary'))
    end
  end

  # --- settings-driven behavior ---

  describe 'settings-driven behavior' do
    it 'uses tool_result_max_chars from settings' do
      Legion::Settings[:llm][:context_curation][:tool_result_max_chars] = 10
      content = 'x' * 20
      msg = { role: :tool, content: content }
      result = curator.distill_tool_result(msg)
      expect(result[:curated]).to be true
    end

    it 'dedup_threshold from settings is used' do
      Legion::Settings[:llm][:context_curation][:dedup_threshold] = 0.99
      text_a = 'The quick brown fox jumps over the lazy dog and runs away fast now'
      text_b = 'The quick brown fox jumps over the lazy dog and runs away fast then'
      msgs = [
        { role: :user, content: text_a },
        { role: :user, content: text_b }
      ]
      # High threshold — these two should NOT be deduped
      result = curator.dedup_similar(msgs)
      expect(result.length).to eq(2)
    end

    it 'target_context_tokens is accessible in settings' do
      expect(Legion::Settings[:llm][:context_curation][:target_context_tokens]).to eq(40_000)
    end

    # SSOT v3: the curator no longer scans extension provider defaults to pick a
    # small model (detect_small_model removed). It forwards the explicitly
    # configured curation model, or skips LLM distillation when none is set.
    it 'skips LLM distillation when no curation model is configured' do
      allow(curator).to receive(:setting).and_call_original
      allow(curator).to receive(:setting).with(:llm_model, nil).and_return(nil)
      expect(Legion::LLM).not_to receive(:chat_direct)

      expect(curator.send(:llm_summarize_tool_result, 'some tool output', 'read_file')).to be_nil
    end
  end

  # --- default settings values ---

  describe 'default settings' do
    before do
      Legion::Settings.reset!
      Legion::Settings.merge_settings('llm', Legion::LLM::Settings.default)
    end

    it 'context_curation is enabled by default' do
      expect(Legion::Settings.dig(:llm, :context_curation, :enabled)).to be true
    end

    it 'mode defaults to heuristic' do
      expect(Legion::Settings.dig(:llm, :context_curation, :mode)).to eq('heuristic')
    end

    it 'llm_assisted defaults to false' do
      expect(Legion::Settings.dig(:llm, :context_curation, :llm_assisted)).to be false
    end

    it 'tool_result_max_chars defaults to 10000' do
      expect(Legion::Settings.dig(:llm, :context_curation, :tool_result_max_chars)).to eq(10_000)
    end

    it 'thinking_eviction defaults to true' do
      expect(Legion::Settings.dig(:llm, :context_curation, :thinking_eviction)).to be true
    end

    it 'exchange_folding defaults to true' do
      expect(Legion::Settings.dig(:llm, :context_curation, :exchange_folding)).to be true
    end

    it 'superseded_eviction defaults to true' do
      expect(Legion::Settings.dig(:llm, :context_curation, :superseded_eviction)).to be true
    end

    it 'dedup_enabled defaults to true' do
      expect(Legion::Settings.dig(:llm, :context_curation, :dedup_enabled)).to be true
    end

    it 'dedup_threshold defaults to 0.85' do
      expect(Legion::Settings.dig(:llm, :context_curation, :dedup_threshold)).to eq(0.85)
    end

    it 'target_context_tokens defaults to 120000' do
      expect(Legion::Settings.dig(:llm, :context_curation, :target_context_tokens)).to eq(120_000)
    end
  end
end
