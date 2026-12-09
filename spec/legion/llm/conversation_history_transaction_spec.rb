# frozen_string_literal: true

require 'spec_helper'
require 'timeout'
require 'legion/llm/context/curator'

RSpec.describe Legion::LLM::Inference::Conversation do
  let(:workers) { [] }
  let(:releases) { [] }

  before do
    described_class.reset!
    @conversation_limit = Legion::Settings[:llm][:conversation][:max_conversations]
  end

  after do
    releases.each { |queue| queue << true }
    workers.select(&:alive?).each do |worker|
      worker.kill
      Timeout.timeout(5) { worker.join }
    end
    Legion::Settings[:llm][:conversation][:max_conversations] = @conversation_limit
    described_class.reset!
  end

  def message(role:, content:)
    Legion::Extensions::Llm::Canonical::Message.build(role:, content:)
  end

  def start_worker(&block)
    workers << Thread.new do
      Thread.current.report_on_exception = false
      block.call
    end
    workers.last
  end

  def release_queue
    releases << Queue.new
    releases.last
  end

  def await_queue(queue:)
    Timeout.timeout(5) { queue.pop }
  end

  def await_worker(worker:)
    Timeout.timeout(5) { worker.value }
  end

  def archive_plan(snapshot:, retained: [])
    dropped = snapshot.messages.reject { |row| retained.any? { |keep| keep[:id] == row[:id] } }
    { backend: :local, payload: { content: dropped.map { |row| row[:content] }.join("\n"), metadata: { source: 'history' } },
      retained_messages: retained, dropped_messages: dropped, accounting: {} }
  end

  def expect_token_error(reason:, &)
    expect(&).to raise_error(described_class::InvalidHistoryTokenError) do |error|
      expect(error.reason).to eq(reason)
    end
  end

  it 'H01 detaches public graphs and freezes captured rows without freezing caller values' do
    content = { nested: ['value'] }
    row = described_class.append('detached', role: :user, content:)
    content[:nested] << 'caller change'
    row[:content][:nested] << 'returned change'
    described_class.store_metadata('detached', title: 'before')

    described_class.with_history_snapshot(conversation_id: 'detached') do |snapshot|
      described_class.raw_messages('detached').first[:content][:nested] << 'read change'
      described_class.append('detached', role: :user, content: 'later')
      expect(snapshot.messages.map { |entry| entry[:content] }).to eq([{ nested: ['value'] }])
      expect { snapshot.raw_messages.first[:content][:nested] << 'snapshot change' }.to raise_error(FrozenError)
      expect(snapshot.raw_messages.last[:role]).to eq(described_class::METADATA_ROLE)
    end
    expect(described_class.messages('detached').first[:content]).to eq(nested: ['value'])
  end

  it 'rejects cyclic and service values before creating a record' do
    cyclic = {}
    cyclic[:self] = cyclic
    expect { described_class.append('cycle', role: :user, content: cyclic) }.to raise_error(ArgumentError, /Cyclic/)
    expect { described_class.append('service', role: :user, content: Mutex.new) }.to raise_error(ArgumentError, /Unsupported/)
    expect(described_class.conversation_exists?('cycle')).to be false
    expect(described_class.conversation_exists?('service')).to be false
  end

  it 'H02 H03 preserves concurrent ingestion and internal rows outside the follow-on candidate' do
    first = described_class.append('commit', role: :user, content: 'first')
    second = described_class.append('commit', role: :assistant, content: 'second')
    old_metadata = described_class.store_metadata('commit', title: 'old')
    described_class.with_history_snapshot(conversation_id: 'commit') do |snapshot|
      writer = start_worker do
        receipt = described_class.ingest_turn(
          conversation_id: 'commit', messages: [message(role: :user, content: 'new')],
          generated_messages: [], assistant_message: message(role: :assistant, content: 'reply')
        )
        described_class.store_metadata('commit', title: 'new')
        receipt
      end
      receipt = await_worker(worker: writer)
      replacement = described_class.prepare_replacement(snapshot:, messages: snapshot.messages.reverse)
      follow_on = described_class.commit_replacement(snapshot:, replacement:)

      expect(follow_on.messages.map { |row| row[:id] }).to eq([second[:id], first[:id]])
      expect(follow_on.owned_regular_ids).to eq([second[:id], first[:id]])
      expect(follow_on.raw_messages.last[:id]).to eq(old_metadata[:id])
      expect(follow_on.raw_messages.size).to eq(3)
      stored = described_class.messages('commit')
      expect(stored.map { |row| row[:id] }).to eq(
        [second[:id], first[:id], receipt[:request_messages].first[:id], receipt[:assistant_message][:id]]
      )
      expect(described_class.read_metadata('commit')[:title]).to eq('new')
    end
  end

  it 'H04 serializes maintenance and captures the preceding committed projection' do
    described_class.append('serial', role: :user, content: 'old')
    pinned = Queue.new
    allow(described_class).to receive(:pin_record).and_wrap_original do |original, record|
      original.call(record)
      pinned << true if record[:conversation_id] == 'serial' && record[:pins] == 2
    end
    worker = nil
    described_class.with_history_snapshot(conversation_id: 'serial') do |snapshot|
      worker = start_worker do
        described_class.with_history_snapshot(conversation_id: 'serial', &:messages)
      end
      await_queue(queue: pinned)
      replacement = described_class.prepare_replacement(snapshot:, messages: [{ role: :system, content: 'compacted' }])
      described_class.commit_replacement(snapshot:, replacement:)
    end
    expect(await_worker(worker:).map { |row| row[:content] }).to eq(['compacted'])
  end

  it 'returns a detached read-only view without waiting for maintenance or granting mutation ownership' do
    original = described_class.append('readonly', role: :user, content: 'before')
    described_class.with_history_snapshot(conversation_id: 'readonly') do
      expect(described_class.with_history_snapshot(conversation_id: 'readonly', wait: false) { raise 'must not yield' }).to be_nil
      reader = start_worker do
        expect(described_class.with_history_snapshot(conversation_id: 'readonly', wait: false) { raise 'must not yield' }).to be_nil
        described_class.read_snapshot(conversation_id: 'readonly')
      end
      view = await_worker(worker: reader)
      described_class.append('readonly', role: :user, content: 'after')
      expect(view.messages.map { |row| row[:id] }).to eq([original[:id]])
      expect(view.owned_regular_ids).to eq([])
      expect { view.messages.first[:content].replace('mutation') }.to raise_error(FrozenError)
      expect_token_error(reason: :foreign) { described_class.prepare_replacement(snapshot: view, messages: []) }
    end
    expect(described_class.read_snapshot(conversation_id: 'absent')).to be_nil
    expect(described_class.conversation_exists?('absent')).to be false
    described_class.create_conversation('readonly')
    expect(described_class.messages('readonly')).to eq([])
  end

  it 'allows reads, internal writes and projection commits during alignment without losing a competing journal writer' do
    input = [message(role: :user, content: 'first'), message(role: :assistant, content: 'answer')]
    seed = described_class.ingest_turn(conversation_id: 'aligning', messages: input, generated_messages: [], assistant_message: nil)
    record = described_class.send(:lookup_record, 'aligning')
    state = record[:replay_state]
    entered = Queue.new
    waiting = Queue.new
    release = release_queue
    trace = TracePoint.new(:call) do |event|
      next unless event.self.equal?(state) && event.method_id == :align

      entered << true
      release.pop
    end
    aligning = start_worker do
      trace.enable(target_thread: Thread.current) do
        described_class.ingest_turn(conversation_id: 'aligning', messages: input + [message(role: :user, content: 'next')],
                                    generated_messages: [], assistant_message: nil)
      end
    end
    await_queue(queue: entered)
    allow(record[:replay_mutex]).to receive(:synchronize).and_wrap_original do |original, &block|
      waiting << true
      original.call(&block)
    end
    appending = start_worker { described_class.append('aligning', role: :user, content: 'direct') }
    await_queue(queue: waiting)
    maintaining = start_worker do
      expect(described_class.read_snapshot(conversation_id: 'aligning').messages.map { |row| row[:content] }).to eq(%w[first answer])
      described_class.store_metadata('aligning', title: 'available during alignment')
      described_class.append_internal_batch(conversation_id: 'aligning', generation: seed[:generation],
                                            messages: [{ role: :__curated__, content: 'internal survives' }])
      described_class.with_history_snapshot(conversation_id: 'aligning') do |snapshot|
        replacement = described_class.prepare_replacement(snapshot:, messages: snapshot.messages.last(1))
        described_class.commit_replacement(snapshot:, replacement:)
      end
    end
    await_worker(worker: maintaining)
    release << true
    receipt = await_worker(worker: aligning)
    direct = await_worker(worker: appending)
    expect(receipt[:request_messages].map { |row| row[:content] }).to eq(['next'])
    expect(described_class.messages('aligning').map { |row| row[:content] }).to eq(%w[answer next direct])
    expect(described_class.read_metadata('aligning')[:title]).to eq('available during alignment')
    expect(described_class.raw_messages('aligning')).to include(include(content: 'internal survives'))
    replay = described_class.ingest_turn(conversation_id: 'aligning',
                                         messages: input + [message(role: :user, content: 'next'), message(role: :user, content: 'direct')],
                                         generated_messages: [], assistant_message: nil)
    expect(replay[:request_messages]).to eq([])
    expect(replay[:matched_message_ids]).to include(direct[:id], seed[:request_messages].first[:id])
  ensure
    trace&.disable
  end

  it 'H10 keeps a concurrent tail outside compaction-followed-by-archive ownership' do
    described_class.append('compact', role: :user, content: 'old')
    described_class.with_history_snapshot(conversation_id: 'compact') do |snapshot|
      tail = described_class.append('compact', role: :user, content: 'tail')
      replacement = described_class.prepare_replacement(snapshot:, messages: [{ role: :system, content: 'summary' }])
      compacted = described_class.commit_replacement(snapshot:, replacement:)
      intent = described_class.begin_archive(snapshot: compacted, plan: archive_plan(snapshot: compacted))
      expect(intent.payload[:content]).to eq('summary')
      expect(intent.owned_regular_ids).not_to include(tail[:id])
      expect(described_class.attempt_archive(snapshot: compacted, intent_id: intent.operation_id) { true }).to be true
      follow_on = described_class.commit_archive(snapshot: compacted, intent_id: intent.operation_id)
      expect(follow_on.messages).to eq([])
      expect(described_class.messages('compact').map { |row| row[:id] }).to eq([tail[:id]])
    end
  end

  it 'H06 H08 retries frozen coverage and preserves both entry-time and later tails' do
    described_class.append('retry', role: :user, content: 'old')
    intent = nil
    described_class.with_history_snapshot(conversation_id: 'retry') do |snapshot|
      plan = archive_plan(snapshot:)
      intent = described_class.begin_archive(snapshot:, plan:)
      plan[:payload][:content].replace('caller mutation')
      expect { intent.operation_id.replace('changed identity') }.to raise_error(FrozenError)
      expect { intent.dropped_message_ids.first.replace('changed coverage') }.to raise_error(FrozenError)
      expect(described_class.attempt_archive(snapshot:, intent_id: intent.operation_id) { false }).to be false
    end
    entry_tail = described_class.append('retry', role: :user, content: 'entry tail')
    described_class.with_history_snapshot(conversation_id: 'retry') do |snapshot|
      late_tail = described_class.append('retry', role: :assistant, content: 'late tail')
      expect(described_class.attempt_archive(snapshot:, intent_id: intent.operation_id) do |payload:, backend:|
        expect(payload).to equal(intent.payload)
        expect(payload[:content]).to eq('old')
        expect(backend).to eq(:local)
        true
      end).to be true
      follow_on = described_class.commit_archive(snapshot:, intent_id: intent.operation_id)
      expect(follow_on.messages.map { |row| row[:id] }).to eq([entry_tail[:id]])
      expect(described_class.messages('retry').map { |row| row[:id] }).to eq([entry_tail[:id], late_tail[:id]])
      expect(described_class.pending_archive(snapshot: follow_on)).to be_nil
    end
  end

  it 'confirms frozen archival without restoring superseded retention or deleting unarchived owned rows' do
    rows = %w[archived folded old-retained].map { |text| described_class.append('superseded', role: :user, content: text) }
    original_intent = nil
    described_class.with_history_snapshot(conversation_id: 'superseded') do |snapshot|
      plan = archive_plan(snapshot:, retained: snapshot.messages.last(1))
      plan[:dropped_messages] = snapshot.messages.first(1)
      plan[:payload][:content] = 'archived'
      original_intent = described_class.begin_archive(snapshot:, plan:)
      described_class.attempt_archive(snapshot:, intent_id: original_intent.operation_id) { false }
    end
    described_class.tombstone_item(conversation_id: 'superseded', item_id: rows[1][:id])
    described_class.with_history_snapshot(conversation_id: 'superseded') do |snapshot|
      prepared = described_class.prepare_replacement(snapshot:,
                                                     messages: [snapshot.messages[1], snapshot.messages[0], { role: :system, content: 'latest summary' }])
      compacted = described_class.commit_replacement(snapshot:, replacement: prepared)
      intent = described_class.pending_archive(snapshot: compacted)
      expect(intent.projection_superseded).to be true
      %i[generation operation_id status backend payload owned_regular_ids prepared_retained_rows dropped_message_ids accounting].each do |field|
        expect(intent.public_send(field)).to eq(original_intent.public_send(field))
      end
      late = described_class.append('superseded', role: :user, content: 'late append')
      described_class.store_metadata('superseded', title: 'latest metadata')
      described_class.attempt_archive(snapshot: compacted, intent_id: intent.operation_id) do |payload:, backend:|
        expect(payload).to equal(original_intent.payload)
        expect(backend).to eq(:local)
        true
      end
      follow_on = described_class.commit_archive(snapshot: compacted, intent_id: intent.operation_id)
      expect(follow_on.messages.map { |row| row[:content] }).to eq(['folded', 'latest summary'])
      expect(follow_on.messages.first).to include(id: rows[1][:id], __deleted__: true)
      expect(described_class.messages('superseded').map { |row| row[:content] }).to eq(['folded', 'latest summary', 'late append'])
      expect(described_class.messages('superseded').last[:id]).to eq(late[:id])
      expect(described_class.read_metadata('superseded')[:title]).to eq('latest metadata')
      expect(described_class.pending_archive(snapshot: follow_on)).to be_nil
    end
  end

  it 'H14 preserves current tombstones and parent links while retaining nonresident journal identities' do
    first = described_class.append('visibility', role: :user, content: 'old')
    retained = described_class.append('visibility', role: :assistant, content: 'kept')
    intent = nil
    described_class.with_history_snapshot(conversation_id: 'visibility') do |snapshot|
      intent = described_class.begin_archive(snapshot:, plan: archive_plan(snapshot:, retained: [snapshot.messages.last]))
      described_class.attempt_archive(snapshot:, intent_id: intent.operation_id) { false }
    end
    described_class.tombstone_item(conversation_id: 'visibility', item_id: retained[:id])
    described_class.migrate_parent_links!('visibility')
    described_class.with_history_snapshot(conversation_id: 'visibility') do |snapshot|
      described_class.attempt_archive(snapshot:, intent_id: intent.operation_id) { true }
      described_class.commit_archive(snapshot:, intent_id: intent.operation_id)
    end
    stored = described_class.messages('visibility').first
    expect(stored).to include(id: retained[:id], parent_id: first[:id], __deleted__: true)
    replay = described_class.ingest_turn(
      conversation_id: 'visibility', messages: [message(role: :user, content: 'old'), message(role: :assistant, content: 'kept')],
      generated_messages: [], assistant_message: nil
    )
    expect(replay[:request_messages]).to eq([])
    expect(replay[:matched_message_ids]).to eq([first[:id], retained[:id]])
  end

  it 'H15 rejects legacy replacement while an archive is pending without canceling coverage' do
    described_class.append('pending', role: :user, content: 'old')
    described_class.with_history_snapshot(conversation_id: 'pending') do |snapshot|
      intent = described_class.begin_archive(snapshot:, plan: archive_plan(snapshot:))
      expect { described_class.replace('pending', []) }.to raise_error(described_class::PendingArchiveError)
      expect(described_class.pending_archive(snapshot:)).to equal(intent)
      expect(described_class.messages('pending').map { |row| row[:content] }).to eq(['old'])
    end
  end

  it 'H16 protects held and waiting leases under LRU pressure and drains excess on unpin' do
    Legion::Settings[:llm][:conversation][:max_conversations] = 1
    described_class.append('pinned', role: :user, content: 'old')
    entered = Queue.new
    waiting = Queue.new
    release = release_queue
    allow(described_class).to receive(:pin_record).and_wrap_original do |original, record|
      original.call(record)
      waiting << true if record[:conversation_id] == 'pinned' && record[:pins] == 2
    end
    first = start_worker do
      described_class.with_history_snapshot(conversation_id: 'pinned') do
        entered << true
        release.pop
      end
    end
    await_queue(queue: entered)
    second = start_worker { described_class.with_history_snapshot(conversation_id: 'pinned', &:messages) }
    await_queue(queue: waiting)
    described_class.with_history_snapshot(conversation_id: 'other', create: true) do
      expect(described_class.conversation_exists?('pinned')).to be true
      expect(described_class.conversation_exists?('other')).to be true
    end
    expect(described_class.conversation_exists?('other')).to be false
    release << true
    await_worker(worker: first)
    expect(await_worker(worker: second).first[:content]).to eq('old')
    described_class.append('third', role: :user, content: 'newer')
    expect(described_class.conversation_exists?('pinned')).to be false
  end

  %i[reset recreate].each do |operation|
    it "H17 waits for active pins before #{operation} and rejects old generations afterward" do
      entered = Queue.new
      condition = described_class.send(:registry_cv)
      allow(condition).to receive(:wait).and_wrap_original do |original, *args|
        entered << true
        original.call(*args)
      end
      generation = nil
      worker = nil
      described_class.with_history_snapshot(conversation_id: 'epoch', create: true) do |snapshot|
        generation = snapshot.generation
        worker = start_worker do
          operation == :reset ? described_class.reset! : described_class.create_conversation('epoch')
        end
        await_queue(queue: entered)
        described_class.append('epoch', role: :user, content: 'before release')
        expect(described_class.messages('epoch', expected_generation: generation).first[:content]).to eq('before release')
      end
      await_worker(worker:)
      expect(described_class.messages('epoch', expected_generation: generation)).to be_nil
      fresh = described_class.with_history_snapshot(conversation_id: 'epoch', create: true, &:generation)
      expect(fresh).not_to eq(generation)
      expect(described_class.messages('epoch')).to eq([])
    end
  end

  %i[read_sticky_state skill_state skill_cancelled?].each do |reader|
    %i[reset recreate].each do |operation|
      it "H17 pins #{reader} until its read finishes before #{operation}" do
        described_class.create_conversation('state-read')
        described_class.write_sticky_state('state-read', { tools: ['kept'] })
        described_class.set_skill_state('state-read', skill_key: 'skill', resume_at: 2)
        described_class.cancel_skill!('state-read') if reader == :skill_cancelled?
        state_key = { read_sticky_state: :sticky_state, skill_state: :skill_state, skill_cancelled?: :skill_cancelled }.fetch(reader)
        expected = { read_sticky_state: { tools: ['kept'] }, skill_state: { skill_key: 'skill', resume_at: 2 }, skill_cancelled?: true }.fetch(reader)
        empty = { read_sticky_state: {}, skill_state: nil, skill_cancelled?: false }.fetch(reader)
        entered = Queue.new
        lifecycle_events = Queue.new
        release = release_queue
        record = described_class.send(:lookup_record, 'state-read')
        pause_read = true
        allow(record).to receive(:[]).and_wrap_original do |original, key|
          if pause_read && key == state_key
            pause_read = false
            entered << true
            release.pop
          end
          original.call(key)
        end
        condition = described_class.send(:registry_cv)
        allow(condition).to receive(:wait).and_wrap_original do |original, *args|
          lifecycle_events << :waiting
          original.call(*args)
        end
        reading = start_worker { described_class.public_send(reader, 'state-read') }
        await_queue(queue: entered)
        ending = start_worker do
          operation == :reset ? described_class.reset! : described_class.create_conversation('state-read')
          lifecycle_events << :finished
        end
        expect(await_queue(queue: lifecycle_events)).to eq(:waiting)
        release << true
        expect(await_worker(worker: reading)).to eq(expected)
        await_worker(worker: ending)
        expect(described_class.public_send(reader, 'state-read')).to eq(empty)
      end
    end
  end

  it 'H17 H18 rejects self-reset, recreation and nested maintenance without releasing the outer lease' do
    described_class.create_conversation('other-lease')
    described_class.with_history_snapshot(conversation_id: 'self', create: true) do |snapshot|
      { reset: -> { described_class.reset! }, recreate: -> { described_class.create_conversation('self') },
        maintenance: -> { described_class.with_history_snapshot(conversation_id: 'self') { raise 'must not yield' } } }.each do |operation, call|
        expect(&call).to raise_error(described_class::ReentrantHistoryOperationError) { |error| expect(error.operation).to eq(operation) }
      end
      expect do
        described_class.with_history_snapshot(conversation_id: 'other-lease') { raise 'must not yield' }
      end.to raise_error(described_class::ReentrantHistoryOperationError) { |error| expect(error.operation).to eq(:maintenance) }
      expect(described_class.with_history_snapshot(conversation_id: 'absent') { raise 'must not yield' }).to be_nil
      described_class.append('child-write', role: :user, content: 'nested child write')
      expect(described_class.messages('child-write').first[:content]).to eq('nested child write')
      expect(described_class.pending_archive(snapshot:)).to be_nil
      described_class.append('self', role: :user, content: 'still active')
    end
    expect(described_class.messages('self').first[:content]).to eq('still active')
  end

  it 'H18 rejects foreign, expired, consumed, stale prepared and foreign-row tokens before mutation' do
    expect_token_error(reason: :foreign) { described_class.pending_archive(snapshot: Object.new) }
    expired = described_class.with_history_snapshot(conversation_id: 'expired', create: true) { |view| view }
    expect_token_error(reason: :expired) { described_class.pending_archive(snapshot: expired) }
    described_class.append('tokens', role: :user, content: 'original')
    foreign = described_class.with_history_snapshot(conversation_id: 'different', create: true) do |other|
      described_class.prepare_replacement(snapshot: other, messages: [])
    end
    described_class.with_history_snapshot(conversation_id: 'tokens') do |snapshot|
      expect_token_error(reason: :foreign_row) do
        described_class.prepare_replacement(snapshot:, messages: [{ id: 'foreign-row', role: :user, content: 'wrong' }])
      end
      worker = start_worker { described_class.pending_archive(snapshot:) }
      expect_token_error(reason: :foreign) { await_worker(worker:) }
      prepared = described_class.prepare_replacement(snapshot:, messages: snapshot.messages)
      expect_token_error(reason: :foreign) { described_class.commit_replacement(snapshot:, replacement: foreign) }
      follow_on = described_class.commit_replacement(snapshot:, replacement: prepared)
      expect_token_error(reason: :consumed) { described_class.pending_archive(snapshot:) }
      expect_token_error(reason: :ownership_changed) { described_class.commit_replacement(snapshot: follow_on, replacement: prepared) }
      forged = follow_on.dup
      forged.instance_variable_set(:@generation, 'wrong-generation')
      expect_token_error(reason: :generation_mismatch) { described_class.pending_archive(snapshot: forged) }
      expect(described_class.messages('tokens').map { |row| row[:content] }).to eq(['original'])
    end
  end

  it 'H19 allocates synthetic rows without manufacturing client occurrences' do
    original = described_class.append('synthetic', role: :user, content: 'old')
    replacement_id = nil
    described_class.with_history_snapshot(conversation_id: 'synthetic') do |snapshot|
      prepared = described_class.prepare_replacement(snapshot:, messages: [{ role: :system, content: 'summary' }])
      follow_on = described_class.commit_replacement(snapshot:, replacement: prepared)
      replacement_id = follow_on.messages.first[:id]
      expect(replacement_id).not_to eq(original[:id])
      expect(follow_on.messages.first[:created_at]).to be_a(Time)
    end
    input = [message(role: :system, content: 'summary'), message(role: :user, content: 'next')]
    admitted = described_class.ingest_turn(conversation_id: 'synthetic', messages: input, generated_messages: [], assistant_message: nil)
    expect(admitted[:request_messages].map { |row| row[:content] }).to eq(%w[summary next])
    expect(admitted[:request_messages].first[:id]).not_to eq(replacement_id)
    replay = described_class.ingest_turn(conversation_id: 'synthetic', messages: input, generated_messages: [], assistant_message: nil)
    expect(replay[:request_messages]).to eq([])
  end

  %i[handoff before_commit].each do |window|
    it "H09 commits confirmed archival when interrupted during #{window}" do
      described_class.append('interrupt', role: :user, content: 'old')
      entered = Queue.new
      release = release_queue
      backend_calls = 0
      seam = window == :handoff ? :publish_archive_confirmation : :commit_archive
      first = true
      allow(described_class).to receive(seam).and_wrap_original do |original, **kwargs|
        if first
          first = false
          entered << true
          release.pop
        end
        original.call(**kwargs)
      end
      worker = start_worker do
        described_class.with_history_snapshot(conversation_id: 'interrupt') do |snapshot|
          intent = described_class.begin_archive(snapshot:, plan: archive_plan(snapshot:))
          described_class.attempt_archive(snapshot:, intent_id: intent.operation_id) do
            backend_calls += 1
            true
          end
          described_class.commit_archive(snapshot:, intent_id: intent.operation_id)
        end
      end
      await_queue(queue: entered)
      worker.raise(RuntimeError, 'deferred interruption')
      release << true
      expect { await_worker(worker:) }.to raise_error(RuntimeError, 'deferred interruption')
      expect(described_class.messages('interrupt')).to eq([])
      described_class.with_history_snapshot(conversation_id: 'interrupt') do |snapshot|
        expect(described_class.pending_archive(snapshot:)).to be_nil
      end
      expect(backend_calls).to eq(1)
    end
  end

  it 'H22 rekeys valid summaries in both locations and leaves stale or ID-less summaries inert' do
    source = described_class.append('branch-summary', role: :user, content: 'verbose source')
    %w[stale idless valid].each do |kind|
      source_id = { 'valid' => source[:id], 'stale' => 'nonresident', 'idless' => nil }.fetch(kind)
      described_class.append(
        'branch-summary', role: described_class::CURATED_ROLE, source_id:, source_seq: source[:seq],
        content: Legion::JSON.dump({ type: 'curated_message', source_id:, source_seq: source[:seq], content: "#{kind} summary" })
      )
    end
    last = described_class.raw_messages('branch-summary').last
    child = described_class.branch('branch-summary', from_message_id: last[:id])
    child_source = described_class.messages(child).first
    raw = described_class.raw_messages(child)
    valid = raw.find { |row| row[:source_id] == child_source[:id] }
    expect(child_source[:id]).not_to eq(source[:id])
    expect(Legion::JSON.parse(valid[:content])[:source_id]).to eq(child_source[:id])
    curated = Legion::LLM::Context::Curator.new(conversation_id: child).curated_messages(raw_messages: raw)
    expect(curated.map { |row| row[:content] }).to eq(['valid summary'])
  end

  it 'H23 discards complete delayed batches after recreation or eviction without creating absent records' do
    receipt = described_class.ingest_turn(
      conversation_id: 'generation', messages: [message(role: :user, content: 'hello')],
      generated_messages: [], assistant_message: nil
    )
    batch = [{ role: described_class::CURATED_ROLE, content: 'summary one' },
             { role: described_class::METADATA_ROLE, content: 'summary two' }]
    expect(described_class.append_internal_batch(conversation_id: 'generation', generation: receipt[:generation], messages: batch)).to be true
    described_class.create_conversation('generation')
    expect(described_class.append_internal_batch(conversation_id: 'generation', generation: receipt[:generation], messages: batch)).to be false
    expect(described_class.raw_messages('generation')).to eq([])
    Legion::Settings[:llm][:conversation][:max_conversations] = 1
    fresh = described_class.with_history_snapshot(conversation_id: 'generation', &:generation)
    described_class.append('newer', role: :user, content: 'new epoch')
    expect(described_class.append_internal_batch(conversation_id: 'generation', generation: fresh, messages: batch)).to be false
    expect(described_class.conversation_exists?('generation')).to be false
  end
end
