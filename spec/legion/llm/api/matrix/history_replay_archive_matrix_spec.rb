# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/apollo'
require 'sequel'
require 'sequel/extensions/migration'
require 'timeout'

RSpec.describe '[matrix] history replay and confirmed archival', type: :request do
  include Rack::Test::Methods

  let(:app) { MatrixHelper.app_class }
  let(:db) { Sequel.sqlite }
  let(:conversation_id) { SecureRandom.uuid }
  let(:archive_intents) { {} }
  let(:confirmed_coverage) { [] }

  before do
    MatrixHelper.configure_for_fake!
    Legion::LLM::Inference::Conversation.reset!
    Legion::Settings.register_library(:apollo, Legion::Apollo::Settings.default)
    Legion::Settings[:llm][:rag][:enabled] = false
    Legion::Settings[:llm][:context_curation][:enabled] = false
    Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = false
    Legion::Settings[:llm][:context_curation][:target_context_tokens] = 1
    Legion::Settings[:llm][:context_curation][:archive_preserve_recent] = 2
    Legion::Settings[:llm][:conversation][:auto_compact] = false
    allow(Legion::Apollo::Local).to receive(:started?).and_return(true)
    allow(Legion::Apollo::Local).to receive(:db).and_return(db)
    allow(Legion::Apollo::Local).to receive(:generate_embedding).and_return([nil, nil])
    Sequel::Migrator.run(db, Legion::Apollo::Local::MIGRATION_PATH, table: :schema_migrations_apollo_local)
    allow(Legion::LLM::Inference::Conversation).to receive(:begin_archive).and_wrap_original do |original, **arguments|
      original.call(**arguments).tap { |intent| archive_intents[intent.operation_id] = intent }
    end
    allow(Legion::LLM::Inference::Conversation).to receive(:commit_archive).and_wrap_original do |original, **arguments|
      original.call(**arguments).tap do
        intent = archive_intents.fetch(arguments[:intent_id])
        confirmed_coverage << intent.dropped_message_ids
      end
    end
  end

  after do
    Legion::LLM::Inference::Background.shutdown
    Legion::LLM::Inference::Background.start
    Legion::LLM::Inference::Conversation.reset!
    db.disconnect
    MatrixHelper.restore_started_state!
  end

  def history_request(dialect:, streaming:, messages:)
    body = { model: 'fake-default', stream: streaming }
    path = case dialect
           when :chat
             body.merge!(messages: messages, max_tokens: 2048)
             '/v1/chat/completions'
           when :responses
             body.merge!(input: messages, max_output_tokens: 2048)
             '/v1/responses'
           when :messages
             body.merge!(messages: messages, max_tokens: 2048)
             '/v1/messages'
           end
    FakeProvider.with_scenario(streaming ? :stream_text : :text) do
      post path, Legion::JSON.dump(body),
           'CONTENT_TYPE' => 'application/json', 'HTTP_X_LEGION_CONVERSATION_ID' => conversation_id
    end
    expect(last_response.status).to eq(200), last_response.body
    if streaming
      events = MatrixHelper.parse_sse(last_response.body)
      expect(events.filter_map { |name, data| data unless name == '[DONE]' }.size).to eq(events.count { |name, _data| name != '[DONE]' })
      expect(events.filter_map(&:last)).to all(be_a(Hash))
      case dialect
      when :chat
        expect(events.map(&:first)).to include('[DONE]')
        events.filter_map { |_name, data| data&.dig(:choices, 0, :delta, :content) }.join
      when :responses
        expect(events.filter_map { |_name, data| data&.dig(:type) }).to include('response.completed')
        events.filter_map { |_name, data| data[:delta] if data && data[:type] == 'response.output_text.delta' }.join
      when :messages
        expect(events.map(&:first)).to include('message_stop')
        events.filter_map { |_name, data| data.dig(:delta, :text) if data && data.dig(:delta, :type) == 'text_delta' }.join
      end
    else
      body = Legion::JSON.load(last_response.body)
      case dialect
      when :chat then body.dig(:choices, 0, :message, :content)
      when :responses then body[:output].select { |item| item[:type] == 'message' }.flat_map { |item| item[:content] }.map { |part| part[:text] }.join
      when :messages then body[:content].select { |part| part[:type] == 'text' }.map { |part| part[:text] }.join
      end
    end
  end

  %i[chat responses messages].each do |dialect|
    [false, true].each do |streaming|
      [ArgumentError, TypeError, NoMethodError].each do |error_class|
        it "returns the completed #{dialect} response after a curation admission #{error_class}, stream=#{streaming}" do
          Legion::Settings[:llm][:context_curation][:enabled] = true
          allow(Legion::LLM::Inference::Background).to receive(:post).and_wrap_original do |original, workload:, **kwargs, &task|
            raise error_class, 'curation admission unavailable' if workload == :curation

            original.call(workload: workload, **kwargs, &task)
          end

          expect(history_request(dialect: dialect, streaming: streaming, messages: [{ role: :user, content: 'complete this turn' }]))
            .to eq('Hello there.')
          rows = Legion::LLM::Inference::Conversation.messages(conversation_id)
          expect(rows.map { |row| row.values_at(:role, :content) }).to eq(
            [[:user, 'complete this turn'], [:assistant, 'Hello there.']]
          )
          expect(FakeProvider.calls.size).to eq(1)
        end
      end

      it "stores eight growing full histories once through #{dialect}, stream=#{streaming} (R01)" do
        history = []
        original_ids = []
        8.times do |index|
          history << { role: :user, content: "unique-user-turn-#{index + 1}." }
          text = history_request(dialect: dialect, streaming: streaming, messages: history)
          expect(text).to eq('Hello there.')
          history << { role: :assistant, content: text }
          stored = Legion::LLM::Inference::Conversation.messages(conversation_id)
          expect(stored.map { |row| row.values_at(:role, :content) }).to eq(history.map { |row| row.values_at(:role, :content) })
          expect(stored.first(original_ids.size).map { |row| row[:id] }).to eq(original_ids)
          original_ids = stored.map { |row| row[:id] }
        end
      end

      it "archives disjoint prefixes through #{dialect}, stream=#{streaming} (#207)" do
        Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = true
        history = []
        6.times do |index|
          history << { role: :user, content: "unique-user-turn-#{index + 1}." }
          text = history_request(dialect: dialect, streaming: streaming, messages: history)
          expect(text).to eq('Hello there.')
          history << { role: :assistant, content: text }
        end
        stored = Legion::LLM::Inference::Conversation.messages(conversation_id)
        archives = db[:local_knowledge].order(:id).all
        expect(stored.map { |row| row.values_at(:role, :content) }).to eq(history.last(4).map { |row| row.values_at(:role, :content) })
        expect(archives.size).to eq(4)
        all_content = archives.map { |row| row[:content] } + stored.map { |row| row[:content] }
        6.times { |index| expect(all_content.join("\n").scan("unique-user-turn-#{index + 1}.").size).to eq(1) }
        expect(all_content.join("\n").scan('Hello there.').size).to eq(6)
        archives.each do |row|
          expect(Legion::JSON.load(row[:tags])).to include('llm_conversation_history', "conversation:#{conversation_id}")
        end
        dropped_ids = confirmed_coverage.flatten
        expect(dropped_ids.uniq).to eq(dropped_ids)
        expect(dropped_ids.size).to eq(8)
        expect(dropped_ids & stored.map { |row| row[:id] }).to be_empty
      end

      %i[delta suffix client_summary].each do |mode|
        it "preserves archived occurrences across full/#{mode}/full through #{dialect}, stream=#{streaming}" do
          Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = true
          history = []
          summary = { role: :user, content: 'client-compacted-earlier-context.' }
          6.times do |index|
            history << { role: :user, content: "mixed-user-turn-#{index + 1}." }
            input = if index == 2
                      case mode
                      when :delta then history.last(1)
                      when :suffix then history.drop(2)
                      when :client_summary then [summary] + history.drop(2)
                      end
                    elsif index == 4 && mode == :client_summary
                      [summary] + history.drop(2)
                    else
                      history
                    end
            text = history_request(dialect: dialect, streaming: streaming, messages: input)
            expect(text).to eq('Hello there.')
            history << { role: :assistant, content: text }
          end
          stored = Legion::LLM::Inference::Conversation.messages(conversation_id)
          archive_text = db[:local_knowledge].order(:id).select_map(:content).join("\n")
          combined = "#{archive_text}\n#{stored.map { |row| row[:content] }.join("\n")}"
          6.times { |index| expect(combined.scan("mixed-user-turn-#{index + 1}.").size).to eq(1) }
          expect(combined.scan('Hello there.').size).to eq(6)
          expect(combined.scan(summary[:content]).size).to eq(1) if mode == :client_summary
          dropped_ids = confirmed_coverage.flatten
          expect(dropped_ids.uniq).to eq(dropped_ids)
          expect(dropped_ids & stored.map { |row| row[:id] }).to be_empty
          expect(stored.map { |row| row[:id] }.uniq.size).to eq(stored.size)
        end
      end
    end
  end

  it 'recognizes an actual Anthropic split-text echo as the stored assistant occurrence' do
    history = [{ role: :user, content: 'first question' }]
    answer = history_request(dialect: :messages, streaming: false, messages: history)
    expect(answer).to eq('Hello there.')
    original_ids = Legion::LLM::Inference::Conversation.messages(conversation_id).map { |row| row[:id] }
    history += [
      { role: :assistant, content: [{ type: 'text', text: 'Hello' }, { type: 'text', text: ' there.' }] },
      { role: :user, content: 'second question' }
    ]
    expect(history_request(dialect: :messages, streaming: true, messages: history)).to eq(answer)
    rows = Legion::LLM::Inference::Conversation.messages(conversation_id)
    expect(rows.map { |row| row[:content] }).to eq(['first question', answer, 'second question', answer])
    expect(rows.first(2).map { |row| row[:id] }).to eq(original_ids)
  end

  it 'preserves a concurrent append while actual SQLite archival is awaiting acknowledgment (H05)' do
    release = nil
    worker = nil

    Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = true
    4.times { |index| Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: "archive-owned-#{index}") }
    request = Legion::LLM::Inference::Request.build(messages: [{ role: :user, content: 'latest request' }], conversation_id: conversation_id)
    executor = Legion::LLM::Inference::Executor.new(request)
    persisted = Queue.new
    release = Queue.new
    allow(Legion::Apollo::Local).to receive(:ingest).and_wrap_original do |original, **payload|
      result = original.call(**payload)
      persisted << result
      release.pop
      result
    end
    worker = Thread.new { executor.send(:step_context_load) }
    expect(Timeout.timeout(10) { persisted.pop }).to include(success: true)
    appended = Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: 'concurrent append survives')
    receipt = Legion::LLM::Inference::Conversation.ingest_turn(
      conversation_id: conversation_id,
      messages: [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'concurrent ingest survives')],
      generated_messages: [], assistant_message: Legion::Extensions::Llm::Canonical::Message.build(role: :assistant, content: 'concurrent answer survives')
    )
    Legion::LLM::Inference::Conversation.append_internal_batch(
      conversation_id: conversation_id, generation: receipt[:generation],
      messages: [{ role: :__curated__, content: Legion::JSON.dump({ type: 'curation_marker', curated_count: 0 }), curation_marker: true }]
    )
    internal = Legion::LLM::Inference::Conversation.store_metadata(conversation_id, title: 'concurrent metadata survives')
    release << true
    Timeout.timeout(10) { worker.value }
    expect(Legion::LLM::Inference::Conversation.messages(conversation_id)).to include(include(id: appended[:id], content: appended[:content]))
    expect(Legion::LLM::Inference::Conversation.raw_messages(conversation_id)).to include(include(id: internal[:id], content: internal[:content]))
    expected_ids = receipt[:request_messages].map { |row| row[:id] } + [receipt[:assistant_message][:id]]
    expect(Legion::LLM::Inference::Conversation.messages(conversation_id).map { |row| row[:id] }).to include(*expected_ids)
    expect(Legion::LLM::Inference::Conversation.raw_messages(conversation_id)).to include(include(curation_marker: true))
    expect(db[:local_knowledge].count).to eq(1)
    expect(db[:local_knowledge].first[:content]).not_to include(appended[:content])
  ensure
    release << true if release
    worker.kill if worker&.alive?
    worker&.join
  end
end
