# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/inference/conversation/replay_state'

RSpec.describe Legion::LLM::Inference::Conversation::ReplayState do
  let(:canonical) { Legion::Extensions::Llm::Canonical }

  def message(role:, content: nil, tool_calls: nil, **attributes)
    canonical::Message.build(role:, content:, tool_calls:, **attributes)
  end

  def binding_for(id, signature: id, origin: :input)
    { message_id: id, signature:, origin: }
  end

  def state(*ids)
    described_class.new(entries: ids.map { |id| binding_for(id) })
  end

  describe '.signature' do
    it 'R17 normalizes argument key insertion order without changing call identity' do
      first = canonical::ToolCall.build(id: 'call-1', name: 'lookup', arguments: { b: 2, a: 1 })
      second = canonical::ToolCall.build(id: 'call-1', name: 'lookup', arguments: { a: 1, b: 2 })

      expect(described_class.signature(message: message(role: :assistant, tool_calls: [first]))).to eq(
        described_class.signature(message: message(role: :assistant, tool_calls: [second]))
      )
      expect(described_class.signature(message: message(role:       :assistant,
                                                        tool_calls: [canonical::ToolCall.build(id: 'call-2', name: 'lookup', arguments: { a: 1, b: 2 })]))).not_to eq(
                                                          described_class.signature(message: message(role: :assistant, tool_calls: [first]))
                                                        )
    end

    it 'R18 preserves media and source semantics rather than extracted text' do
      image_a = canonical::ContentBlock.image(data: 'abc', media_type: 'image/png')
      image_b = canonical::ContentBlock.image(data: 'xyz', media_type: 'image/png')

      expect(described_class.signature(message: message(role: :user, content: image_a))).not_to eq(
        described_class.signature(message: message(role: :user, content: image_b))
      )
    end

    it 'R19 collapses plain text blocks and ignores cache controls' do
      split = [canonical::ContentBlock.text('Hello', cache_control: { type: :ephemeral }),
               canonical::ContentBlock.text(' there.')]
      joined = canonical::ContentBlock.text('Hello there.')

      expect(described_class.signature(message: message(role: :user, content: split))).to eq(
        described_class.signature(message: message(role: :user, content: joined))
      )
      annotated = canonical::ContentBlock.build(type: :text, text: 'Hello there.', metadata: { citation: 'x' })
      expect(described_class.signature(message: message(role: :user, content: split))).not_to eq(
        described_class.signature(message: message(role: :user, content: annotated))
      )
    end

    it 'R26 excludes top-level metadata and status-only changes' do
      first = message(role: :assistant, content: 'answer', status: :created, metadata: { trace: 'a' })
      second = message(role: :assistant, content: 'answer', status: :done, metadata: { trace: 'b' })

      expect(described_class.signature(message: first)).to eq(described_class.signature(message: second))
      expect(second.metadata).to eq(trace: 'b')
      expect(second.status).to eq(:done)
    end

    it 'rejects normalized key collisions before a signature is produced' do
      arguments = { 'same' => 1, same: 2 }
      call = canonical::ToolCall.build(id: 'call-collision', name: 'lookup', arguments: arguments)

      expect { described_class.signature(message: message(role: :assistant, tool_calls: [call])) }
        .to raise_error(ArgumentError, /conflicting canonical key/)
    end

    it 'rejects cycles and unsupported values' do
      cyclic = {}
      cyclic[:self] = cyclic
      cycle_call = canonical::ToolCall.build(id: 'call-cycle', name: 'lookup', arguments: cyclic)
      proc_call = canonical::ToolCall.build(id: 'call-proc', name: 'lookup', arguments: { callback: proc {} })

      expect { described_class.signature(message: message(role: :assistant, tool_calls: [cycle_call])) }
        .to raise_error(ArgumentError, /cyclic/)
      expect { described_class.signature(message: message(role: :assistant, tool_calls: [proc_call])) }
        .to raise_error(ArgumentError, /unsupported/)
    end

    it 'requires a canonical message instead of silently fingerprinting a stored row' do
      expect { described_class.signature(message: { role: :user, content: 'hello' }) }
        .to raise_error(ArgumentError, /Canonical::Message/)
    end
  end

  describe '.legacy_signature' do
    it 'keeps JSON-like stored tool-call Hash projections opaque' do
      attributes = { role: :assistant, content: '', tool_calls: [{ id: 'call-1', name: 'lookup', arguments: { q: 'x' } }] }

      expect(described_class.legacy_signature(attributes: attributes)).to be_nil
    end

    it 'accepts an already-canonical ToolCall object' do
      call = canonical::ToolCall.build(id: 'call-1', name: 'lookup', arguments: { q: 'x' })
      attributes = { role: :assistant, content: '', tool_calls: [call] }
      canonical_message = message(role: :assistant, content: '', tool_calls: [call])

      expect(described_class.legacy_signature(attributes: attributes)).to eq(
        described_class.signature(message: canonical_message)
      )
    end

    it 'returns nil for opaque custom roles and JSON-like content' do
      expect(described_class.legacy_signature(attributes: { role: :custom, content: 'hello' })).to be_nil
      expect(described_class.legacy_signature(attributes: { role: :user, content: { text: 'hello' } })).to be_nil
      expect(described_class.legacy_signature(attributes: { role: :user, content: 'hello', tool_calls: [{ name: 'bad' }] })).to be_nil
    end
  end

  describe 'immutable entries' do
    it 'freezes entries and binding values and resolves by message ID' do
      replay = state('m-1')

      expect(replay).to be_frozen
      expect(replay.entries).to be_frozen
      expect(replay.entries.first).to be_frozen
      expect(replay.binding_for(message_id: 'm-1')).to equal(replay.entries.first)
      expect { replay.entries << binding_for('m-2') }.to raise_error(FrozenError)
      expect { replay.entries.first[:origin] = :opaque }.to raise_error(FrozenError)
    end

    it 'rejects duplicate IDs and invalid origins before constructing state' do
      expect { described_class.new(entries: [binding_for('m-1'), binding_for('m-1')]) }
        .to raise_error(ArgumentError, /duplicate/)
      expect { described_class.new(entries: [binding_for('m-1', origin: :unknown)]) }
        .to raise_error(ArgumentError, /invalid replay binding/)
    end
  end

  def dense_reference_pairs(signatures:, journal:)
    return [] if signatures.size < 2

    prefix = 0
    while prefix < signatures.size && prefix < journal.size &&
          !signatures[prefix].nil? && signatures[prefix] == journal[prefix]
      prefix += 1
    end
    fixed = (0...prefix).map { |index| [index, index] }
    return fixed if prefix == signatures.size

    rightmost = []
    journal_index = journal.size - 1
    (signatures.size - 1).downto(prefix) do |incoming_index|
      break if signatures[incoming_index].nil?

      journal_index -= 1 while journal_index >= prefix && journal[journal_index] != signatures[incoming_index]
      break if journal_index < prefix

      rightmost << [incoming_index, journal_index]
      journal_index -= 1
    end
    return fixed + rightmost.reverse if rightmost.size == signatures.size - prefix

    fixed + dense_reference_hirschberg(
      incoming: signatures[prefix..], journal: journal[prefix..] || [],
      incoming_offset: prefix, journal_offset: prefix
    )
  end

  def dense_reference_lengths(incoming:, journal:)
    matrix = Array.new(incoming.size + 1) { Array.new(journal.size + 1, 0) }
    incoming.each_with_index do |signature, row|
      journal.each_with_index do |other, column|
        matrix[row + 1][column + 1] = if signature && signature == other
                                        matrix[row][column] + 1
                                      else
                                        [matrix[row][column + 1], matrix[row + 1][column]].max
                                      end
      end
    end
    matrix.last
  end

  def dense_reference_hirschberg(incoming:, journal:, incoming_offset:, journal_offset:)
    return [] if incoming.empty? || journal.empty?

    if incoming.size == 1
      index = journal.rindex { |signature| incoming.first && signature == incoming.first }
      return index ? [[incoming_offset, journal_offset + index]] : []
    end
    midpoint = incoming.size / 2
    forward = dense_reference_lengths(incoming: incoming.take(midpoint), journal:)
    backward = dense_reference_lengths(incoming: incoming.drop(midpoint).reverse, journal: journal.reverse)
    split = (0..journal.size).max_by { |index| [forward[index] + backward[journal.size - index], index] }
    dense_reference_hirschberg(incoming: incoming.take(midpoint), journal: journal.take(split),
                               incoming_offset:, journal_offset:) +
      dense_reference_hirschberg(incoming: incoming.drop(midpoint), journal: journal.drop(split),
                                 incoming_offset: incoming_offset + midpoint, journal_offset: journal_offset + split)
  end

  describe '#align' do
    it 'R04 uses the common-prefix fast path and a suffix replay without allocating copies' do
      replay = state('u1', 'a1', 'u2', 'a2')

      expect(replay.align(signatures: %w[u1 a1 u2])).to eq([[0, 0], [1, 1], [2, 2]])
      expect(replay.align(signatures: %w[u2 a2])).to eq([[0, 2], [1, 3]])
    end

    it 'R08 aligns partial overlap and appends only unmatched positions' do
      replay = state('u1', 'a1')

      expect(replay.align(signatures: %w[other u1 a1])).to eq([[1, 0], [2, 1]])
    end

    it 'R09 is deterministic for reordered histories and remains monotonic' do
      replay = state('u1', 'a1')

      pairs = replay.align(signatures: %w[a1 u1])
      expect(pairs).to eq([[0, 1]])
      expect(pairs.map(&:first)).to eq(pairs.map(&:first).sort)
      expect(pairs.map(&:last)).to eq(pairs.map(&:last).sort)
    end

    it 'R10 uses each repeated occurrence at most once' do
      replay = described_class.new(entries: [binding_for('first', signature: 'same'),
                                             binding_for('second', signature: 'same'), binding_for('tail')])

      expect(replay.align(signatures: %w[same same tail])).to eq([[0, 0], [1, 1], [2, 2]])
      expect(replay.align(signatures: %w[same tail])).to eq([[0, 0], [1, 2]])
    end

    it 'R11 does not match a singleton, even when the signature is known' do
      expect(state('same').align(signatures: ['same'])).to eq([])
    end

    it 'R12 treats an identical ambiguous multi-message exchange as contextual history' do
      replay = state('u1', 'a1')

      expect(replay.align(signatures: %w[u1 a1])).to eq([[0, 0], [1, 1]])
    end

    it 'never matches nil opaque markers' do
      replay = described_class.new(entries: [binding_for('opaque', signature: nil, origin: :opaque), binding_for('known')])

      expect(replay.align(signatures: [nil, 'known'])).to eq([[1, 1]])
    end

    it 'uses the rightmost equal journal occurrence for a one-element Hirschberg range' do
      replay = described_class.new(entries: [binding_for('left'), binding_for('first', signature: 'same'),
                                             binding_for('second', signature: 'same'), binding_for('right')])

      expect(replay.align(signatures: %w[unmatched same])).to eq([[1, 2]])
    end
    it 'matches an independent dense oracle across deterministic small histories' do
      alphabet = %w[a b] + [nil]
      inputs = (0..4).flat_map { |length| alphabet.repeated_permutation(length).to_a }
      inputs.each do |incoming|
        inputs.each do |journal|
          replay = described_class.new(entries: journal.each_with_index.map do |signature, index|
            signature ? binding_for("journal-#{index}", signature:) : binding_for("opaque-#{index}", signature: nil, origin: :opaque)
          end)
          expected = dense_reference_pairs(signatures: incoming, journal:)

          expect(replay.align(signatures: incoming)).to eq(expected), "incoming=#{incoming.inspect} journal=#{journal.inspect}"
        end
      end
    end

    it 'keeps changed prefixes out of the exact replay suffix' do
      journal = %w[a b c d e f]
      replay = state(*journal)
      incoming = %w[changed-1 changed-2 a b c d e f]

      expect(replay.align(signatures: incoming)).to eq([[2, 0], [3, 1], [4, 2], [5, 3], [6, 4], [7, 5]])
    end

    it 'preserves right-biased reverse and duplicate alignments' do
      journal = %w[a b c d e]
      replay = state(*journal)

      expect(replay.align(signatures: %w[e d c b a])).to eq([[0, 4]])

      replay = described_class.new(entries: %w[a a a b].each_with_index.map { |signature, index| binding_for("repeat-#{index}", signature:) })
      expect(replay.align(signatures: %w[changed a a b])).to eq([[1, 1], [2, 2], [3, 3]])
    end

    it 'keeps opaque incoming and journal markers unmatchable' do
      replay = described_class.new(entries: [binding_for('a'), binding_for('opaque', signature: nil, origin: :opaque),
                                             binding_for('b')])

      expect(replay.align(signatures: [nil, 'a', nil, 'b'])).to eq([[1, 0], [3, 2]])
    end

    it 'keeps sparse reversed and duplicate alignments identical to dense length-row splitting' do
      journal = Array.new(48) { |index| "value-#{index}" }
      replay = state(*journal)
      expect(replay.align(signatures: ['unmatched', *journal.reverse])).to eq([[1, 47]])

      journal[40] = journal[10]
      replay = described_class.new(entries: journal.each_with_index.map { |signature, index| binding_for("row-#{index}", signature:) })
      incoming = ['unmatched', *journal.rotate(15)]
      expect(replay.align(signatures: incoming)).to eq(dense_reference_pairs(signatures: incoming, journal:))
    end
  end

  describe '#merge' do
    it 'R07 places late generated output immediately after its final bound input' do
      replay = state('u1', 'a1', 'u2', 'u3')
      input = %w[u1 a1 u2]
      input_bindings = input.map { |id| binding_for("incoming-#{id}", signature: id) }
      input_bindings[0] = replay.entries[0]
      input_bindings[1] = replay.entries[1]
      input_bindings[2] = replay.entries[2]
      generated = binding_for('a2b', signature: 'a2b', origin: :generated)

      merged = replay.merge(input_bindings:, matches: [[0, 0], [1, 1], [2, 2]], generated_bindings: [generated])

      expect(merged.entries.map { |entry| entry[:message_id] }).to eq(%w[u1 a1 u2 a2b u3])
    end

    it 'R14 appends empty-input generated markers at the journal tail' do
      replay = state('u1')
      generated = binding_for('generated', signature: nil, origin: :opaque)

      merged = replay.merge(input_bindings: [], matches: [], generated_bindings: [generated])

      expect(merged.entries.map { |entry| entry[:message_id] }).to eq(%w[u1 generated])
      expect(merged.entries.last[:signature]).to be_nil
    end

    it 'R08 inserts unmatched runs before the next matched occurrence' do
      replay = state('u1', 'a1')
      input = [replay.entries[0], binding_for('new', signature: 'new'), replay.entries[1]]

      merged = replay.merge(input_bindings: input, matches: [[0, 0], [2, 1]], generated_bindings: [])

      expect(merged.entries.map { |entry| entry[:message_id] }).to eq(%w[u1 new a1])
    end

    it 'R08 places generation after a new input tail without moving the old journal remainder' do
      replay = state('u1', 'a1', 'omitted')
      input = [replay.entries[0], replay.entries[1], binding_for('u2')]
      generated = binding_for('a2', origin: :generated)

      merged = replay.merge(input_bindings: input, matches: [[0, 0], [1, 1]], generated_bindings: [generated])

      expect(merged.entries.map { |entry| entry[:message_id] }).to eq(%w[u1 a1 omitted u2 a2])
      expect(merged.align(signatures: %w[u1 a1 u2 a2])).to eq([[0, 0], [1, 1], [2, 3], [3, 4]])
    end

    it 'keeps the old state unchanged and rejects inconsistent matches' do
      replay = state('u1')
      input = [binding_for('new', signature: 'other')]

      expect { replay.merge(input_bindings: input, matches: [[0, 0]], generated_bindings: []) }
        .to raise_error(ArgumentError, /inconsistent/)
      expect(replay.entries.map { |entry| entry[:message_id] }).to eq(['u1'])
    end
  end
end

RSpec.describe Legion::LLM::Inference::Conversation do
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:conversation_id) { 'replay-reconciliation' }

  before { described_class.reset! }

  def message(role:, content: nil, tool_calls: nil, **attributes)
    canonical::Message.build(role:, content:, tool_calls:, **attributes)
  end

  def ingest(messages:, generated_messages: [], assistant_message: nil)
    described_class.ingest_turn(conversation_id:, messages:, generated_messages:, assistant_message:)
  end

  def row_ids(receipt, key = :request_messages)
    receipt.fetch(key).map { |row| row.fetch(:id) }
  end

  it 'R01 preserves IDs across eight growing full replays' do
    prior = []
    previous_ids = []
    8.times do |index|
      prior += [message(role: :user, content: "u#{index}"), message(role: :assistant, content: "a#{index}")]
      ingest(messages: prior)
      current_ids = described_class.messages(conversation_id).map { |row| row[:id] }
      expect(current_ids.first(previous_ids.size)).to eq(previous_ids)
      expect(current_ids.size).to eq((index + 1) * 2)
      previous_ids = current_ids
    end
  end

  it 'R02 recognizes an archived/replaced prefix without resurrecting payload rows' do
    seed = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1')])
    described_class.replace(conversation_id, [])

    receipt = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1')])

    expect(receipt[:matched_message_ids]).to include(*row_ids(seed))
    expect(receipt[:request_messages]).to eq([])
    expect(described_class.messages(conversation_id)).to eq([])
  end

  it 'R03 keeps a singleton delta as a distinct occurrence while full replay reuses it' do
    first = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1')])
    delta = ingest(messages: [message(role: :user, content: 'u2')])
    replay = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1'), message(role: :user, content: 'u2')])

    expect(delta[:request_messages].size).to eq(1)
    expect(replay[:request_messages]).to eq([])
    expect(replay[:matched_message_ids]).to include(*row_ids(first), *row_ids(delta))
  end

  it 'R04 recognizes full, suffix, and full delivery modes' do
    first = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1'),
                              message(role: :user, content: 'u2'), message(role: :assistant, content: 'a2')])
    suffix = ingest(messages: [message(role: :user, content: 'u2'), message(role: :assistant, content: 'a2')])
    replay = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1'),
                               message(role: :user, content: 'u2'), message(role: :assistant, content: 'a2')])

    expect(suffix[:request_messages]).to eq([])
    expect(replay[:request_messages]).to eq([])
    expect(replay[:matched_message_ids]).to include(*row_ids(first))
  end

  it 'R05 admits a client summary and retained suffix once across compacted switches' do
    original = [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1'),
                message(role: :user, content: 'u2'), message(role: :assistant, content: 'a2')]
    ingest(messages: original)
    summary = message(role: :user, content: 'summary: earlier context')
    compacted = ingest(messages: [summary, original[2], original[3]])
    full = ingest(messages: original)
    again = ingest(messages: [summary, original[2], original[3]])

    expect(compacted[:request_messages].map { |row| row[:content] }).to eq(['summary: earlier context'])
    expect(full[:request_messages]).to eq([])
    expect(again[:request_messages]).to eq([])
    expect(again[:matched_message_ids]).to include(*row_ids(compacted))
  end

  it 'R06 does not append a shorter historical input after a longer request' do
    long = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1'),
                             message(role: :user, content: 'u2'), message(role: :assistant, content: 'a2')])
    short = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1')])

    expect(short[:request_messages]).to eq([])
    expect(described_class.messages(conversation_id).map { |row| row[:id] }).to eq(row_ids(long))
  end

  it 'R07 places a late alternate response so the continuation can replay' do
    ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1'),
                      message(role: :user, content: 'u2')])
    late = ingest(messages:          [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1'),
                                      message(role: :user, content: 'u2')],
                  assistant_message: message(role: :assistant, content: 'a2b'))
    continuation = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1'),
                                     message(role: :user, content: 'u2'), message(role: :assistant, content: 'a2b'),
                                     message(role: :user, content: 'u3'), message(role: :assistant, content: 'a3'),
                                     message(role: :user, content: 'u4')])

    expect(late[:assistant_message]).not_to be_nil
    expect(continuation[:request_messages]).to include(hash_including(content: 'u3'), hash_including(content: 'a3'), hash_including(content: 'u4'))
    expect(continuation[:matched_message_ids]).to include(*row_ids(late), late[:assistant_message][:id])
  end

  it 'R08 appends only unmatched positions in a partial overlap' do
    seed = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1')])
    partial = ingest(messages: [message(role: :user, content: 'u0'), message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1')])

    expect(partial[:request_messages].map { |row| row[:content] }).to eq(['u0'])
    expect(partial[:matched_message_ids]).to include(*row_ids(seed))
  end

  it 'R09 preserves a first reordered history and makes its replay idempotent' do
    first = ingest(messages: [message(role: :user, content: 'u1'), message(role: :assistant, content: 'a1')])
    reordered = ingest(messages: [message(role: :assistant, content: 'a1'), message(role: :user, content: 'u1')])
    replay = ingest(messages: [message(role: :assistant, content: 'a1'), message(role: :user, content: 'u1')])

    expect(reordered[:request_messages]).not_to be_empty
    expect(replay[:request_messages]).to eq([])
    expect(replay[:matched_message_ids]).not_to be_empty
    expect(described_class.messages(conversation_id).map { |row| row[:id] }).to include(*row_ids(first))
  end

  it 'R10 preserves multiplicity for repeated signatures' do
    first = ingest(messages: [message(role: :user, content: 'same'), message(role: :user, content: 'same'), message(role: :assistant, content: 'tail')])
    replay = ingest(messages: [message(role: :user, content: 'same'), message(role: :user, content: 'same'), message(role: :assistant, content: 'tail')])

    expect(first[:request_messages].size).to eq(3)
    expect(replay[:request_messages]).to eq([])
    expect(described_class.messages(conversation_id).size).to eq(3)
  end

  it 'R11 treats every repeated singleton as an explicit new occurrence' do
    first = ingest(messages: [message(role: :user, content: 'repeat')])
    second = ingest(messages: [message(role: :user, content: 'repeat')])

    expect(row_ids(first)).not_to eq(row_ids(second))
    expect(second[:matched_message_ids]).to eq([])
  end

  it 'R12 applies the contextual-history policy to an identical multi-message exchange' do
    ingest(messages: [message(role: :user, content: 'yes'), message(role: :assistant, content: 'OK')])
    replay = ingest(messages: [message(role: :user, content: 'yes'), message(role: :assistant, content: 'OK')])

    expect(replay[:request_messages]).to eq([])
  end

  it 'preserves every explicit multi-message delta and recognizes those occurrences on later replay' do
    turns = %w[yes deploy yes].map do |text|
      [message(role: :system, content: 'instructions'), message(role: :user, content: text)]
    end
    receipts = turns.map do |messages|
      described_class.ingest_turn(conversation_id:, messages:, history_mode: :delta,
                                  generated_messages: [], assistant_message: nil)
    end
    expect(receipts.flat_map { |receipt| row_ids(receipt) }.uniq.size).to eq(6)
    expect(described_class.messages(conversation_id).map { |row| row[:content] })
      .to eq(%w[instructions yes instructions deploy instructions yes])
    replay = ingest(messages: turns.flatten)
    expect(replay[:request_messages]).to eq([])
    expect(replay[:matched_message_ids]).to eq(receipts.flat_map { |receipt| row_ids(receipt) })

    pair = [message(role: :user, content: 'one'), message(role: :user, content: 'two')]
    2.times do
      described_class.ingest_turn(conversation_id:, messages: pair, history_mode: :delta,
                                  generated_messages: [], assistant_message: nil)
    end
    expect(described_class.messages(conversation_id).last(4).map { |row| row[:content] }).to eq(%w[one two one two])
  end

  it 'rejects an unsupported delivery mode before creating conversation state' do
    expect do
      described_class.ingest_turn(conversation_id:, messages: [], history_mode: :guess,
                                  generated_messages: [], assistant_message: nil)
    end.to raise_error(ArgumentError, /history_mode/)
    expect(described_class.conversation_exists?(conversation_id)).to be false
  end

  it 'R13 stores generated output for empty input without clearing identity' do
    first = ingest(messages: [], generated_messages: [message(role: :assistant, content: 'A0')])
    second = ingest(messages: [], generated_messages: [message(role: :assistant, content: 'A1')])

    expect(first[:request_messages]).to eq([])
    expect(first[:generated_messages].size).to eq(1)
    expect(second[:generated_messages].size).to eq(1)
    expect(described_class.messages(conversation_id).map { |row| row[:content] }).to include('A0', 'A1')
  end

  it 'R14 admits an empty-input generated marker when a client later supplies it' do
    first = ingest(messages: [], generated_messages: [message(role: :assistant, content: 'A0')])
    admitted = ingest(messages: [message(role: :assistant, content: 'A0'), message(role: :user, content: 'U1')])
    replay = ingest(messages: [message(role: :assistant, content: 'A0'), message(role: :user, content: 'U1')])

    expect(admitted[:request_messages].map { |row| row[:content] }).to eq(%w[A0 U1])
    expect(replay[:request_messages]).to eq([])
    expect(first[:generated_messages].first[:id]).not_to eq(admitted[:request_messages].first[:id])
  end

  it 'R15 admits an omitted generated intermediate once when supplied by the client' do
    ingest(messages: [message(role: :user, content: 'U1')])
    supplied = ingest(messages: [message(role: :user, content: 'U1'), message(role: :tool, content: 'T1'),
                                 message(role: :assistant, content: 'A1')])
    replay = ingest(messages: [message(role: :user, content: 'U1'), message(role: :tool, content: 'T1'),
                               message(role: :assistant, content: 'A1')])

    expect(supplied[:request_messages].map { |row| row[:content] }).to eq(%w[T1 A1])
    expect(replay[:request_messages]).to eq([])
  end

  it 'R16 does not fabricate a binding for an unstored tool-only assistant' do
    call = canonical::ToolCall.build(id: 'call-tool-only', name: 'lookup', arguments: { q: 'x' })
    response = ingest(messages: [message(role: :user, content: 'U1')], assistant_message: message(role: :assistant, tool_calls: [call]))
    echo = ingest(messages: [message(role: :user, content: 'U1'), message(role: :assistant, tool_calls: [call])])

    expect(response[:assistant_message]).to be_nil
    expect(echo[:request_messages].size).to eq(1)
  end

  it 'R17 keeps same-name calls distinct when IDs, arguments, and linkage differ' do
    first_call = canonical::ToolCall.build(id: 'call-1', name: 'lookup', arguments: { q: 'one' })
    second_call = canonical::ToolCall.build(id: 'call-2', name: 'lookup', arguments: { q: 'two' })
    first = ingest(messages: [message(role: :assistant, tool_calls: [first_call]), message(role: :tool, content: 'one', tool_call_id: 'call-1')])
    second = ingest(messages: [message(role: :assistant, tool_calls: [second_call]), message(role: :tool, content: 'two', tool_call_id: 'call-2')])

    expect(second[:request_messages].size).to eq(2)
    expect(first[:request_messages].map { |row| row[:id] } & second[:request_messages].map { |row| row[:id] }).to be_empty
  end

  it 'R18 preserves distinct media occurrences through ingest' do
    first = ingest(messages: [message(role: :user, content: canonical::ContentBlock.image(data: 'a', media_type: 'image/png'))])
    second = ingest(messages: [message(role: :user, content: canonical::ContentBlock.image(data: 'b', media_type: 'image/png'))])

    expect(second[:request_messages].size).to eq(1)
    expect(row_ids(first)).not_to eq(row_ids(second))
  end

  it 'R19 replays split plain text blocks with cache controls' do
    content = [canonical::ContentBlock.text('Hello', cache_control: { type: :ephemeral }), canonical::ContentBlock.text(' there.')]
    first = ingest(messages: [message(role: :user, content: 'prefix'), message(role: :user, content:)])
    replay = ingest(messages: [message(role: :user, content: 'prefix'),
                               message(role: :user, content: canonical::ContentBlock.text('Hello there.'))])

    expect(first[:request_messages].size).to eq(2)
    expect(replay[:request_messages]).to eq([])
  end

  it 'R20 rejects invalid canonical input atomically' do
    seed = ingest(messages: [message(role: :user, content: 'stable')])
    cyclic = {}
    cyclic[:self] = cyclic
    call = canonical::ToolCall.build(id: 'bad', name: 'lookup', arguments: cyclic)

    expect { ingest(messages: [message(role: :user, content: 'stable'), message(role: :assistant, tool_calls: [call])]) }
      .to raise_error(ArgumentError)
    expect(described_class.messages(conversation_id).map { |row| row[:id] }).to eq(row_ids(seed))
  end

  it 'R21 retains direct append identity while reconciling a full replay' do
    first = ingest(messages: [message(role: :user, content: 'U1'), message(role: :assistant, content: 'A1')])
    direct = described_class.append(conversation_id, role: :user, content: 'direct')
    replay = ingest(messages: [message(role: :user, content: 'U1'), message(role: :assistant, content: 'A1')])

    expect(replay[:request_messages]).to eq([])
    expect(described_class.messages(conversation_id).map { |row| row[:id] }).to include(*row_ids(first), direct[:id])
  end

  it 'R22 retains an opaque custom append without matching its marker' do
    first = ingest(messages: [message(role: :user, content: 'U1'), message(role: :assistant, content: 'A1')])
    opaque = described_class.append(conversation_id, role: :custom, content: { custom: 'payload' })
    replay = ingest(messages: [message(role: :user, content: 'U1'), message(role: :assistant, content: 'A1')])

    expect(replay[:request_messages]).to eq([])
    expect(described_class.messages(conversation_id).map { |row| row[:id] }).to include(*row_ids(first), opaque[:id])
  end

  it 'R23 branches with fresh IDs while preserving replay identity order' do
    first = ingest(messages: [message(role: :user, content: 'U1'), message(role: :assistant, content: 'A1')])
    child_id = described_class.branch(conversation_id, from_message_id: first[:request_messages].last[:id])
    child_rows = described_class.messages(child_id)

    expect(child_rows.map { |row| row[:id] } & row_ids(first)).to be_empty
    expect(child_rows.map { |row| row[:content] }).to eq(%w[U1 A1])
  end

  it 'R24 reuses a tombstoned occurrence in contextual replay' do
    first = ingest(messages: [message(role: :user, content: 'U1'), message(role: :assistant, content: 'A1')])
    described_class.tombstone_item(conversation_id:, item_id: first[:request_messages].first[:id])
    replay = ingest(messages: [message(role: :user, content: 'U1'), message(role: :assistant, content: 'A1')])

    expect(replay[:request_messages]).to eq([])
    expect(replay[:matched_message_ids]).to include(*row_ids(first))
  end

  it 'R25 gives concurrent identical ingestions one input set and distinct generated outputs' do
    release = Queue.new
    receipts = Queue.new
    threads = 2.times.map do
      Thread.new do
        release.pop
        receipts << ingest(messages:           [message(role: :user, content: 'U1'), message(role: :assistant, content: 'A1')],
                           generated_messages: [message(role: :tool, content: 'generated')])
      end
    end
    2.times { release << true }
    threads.each(&:join)
    results = 2.times.map { receipts.pop }

    expect(results.sum { |receipt| receipt[:request_messages].size }).to eq(2)
    generated_ids = results.flat_map { |receipt| row_ids(receipt, :generated_messages) }
    expect(generated_ids.uniq.size).to eq(2)
  end

  it 'R26 preserves live provider and audit fields while excluding them from identity' do
    first = ingest(messages: [message(role: :user, content: 'question'),
                              message(role: :assistant, content: 'answer', provider: :one, model: 'm1', metadata: { audit: 'a' })])
    replay = ingest(messages: [message(role: :user, content: 'question'),
                               message(role: :assistant, content: 'answer', provider: :two, model: 'm2', metadata: { audit: 'b' })])

    expect(replay[:request_messages]).to eq([])
    stored = described_class.messages(conversation_id).last
    expect(stored[:content]).to eq('answer')
    expect(first[:request_messages].last[:id]).to eq(stored[:id])
  end
end
