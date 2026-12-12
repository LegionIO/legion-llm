# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/apollo'
require 'sequel'
require 'sequel/extensions/migration'
require 'timeout'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/namespaces/openai/conversations/items'

RSpec.describe '[matrix] history replay and confirmed archival', type: :request do
  include Rack::Test::Methods

  let(:app) { MatrixHelper.app_class }
  let(:db) { Sequel.sqlite }
  let(:conversation_id) { SecureRandom.uuid }
  let(:archive_intents) { {} }
  let(:confirmed_coverage) { [] }
  let(:native_app) do
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      register Sinatra::Namespace
      helpers Legion::LLM::API::Namespaces::Helpers
      namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
      register Legion::LLM::API::Namespaces::OpenAI::Conversations::Items
    end
  end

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

  def native_history_request(surface:, streaming:, messages:)
    FakeProvider.with_scenario(streaming ? :stream_text : :text) do
      if surface == :ruby
        if streaming
          chunks = []
          response = Legion::LLM.chat(messages: messages, conversation_id: conversation_id, stream: true) { |chunk| chunks << chunk }
          expect(chunks.filter_map(&:delta).join).to eq('Hello there.')
        else
          response = Legion::LLM.chat(messages: messages, conversation_id: conversation_id)
        end
        response.message[:content]
      else
        session = Rack::Test::Session.new(Rack::MockSession.new(native_app))
        session.post('/api/llm/inference', Legion::JSON.dump({ messages: messages, conversation_id: conversation_id, stream: streaming }),
                     'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => streaming ? 'text/event-stream' : 'application/json')
        expect(session.last_response.status).to eq(200), session.last_response.body
        if streaming
          events = MatrixHelper.parse_sse(session.last_response.body)
          expect(events.map(&:first)).not_to include('error')
          completed = events.select { |event| event.first == 'done' }
          expect(completed.size).to eq(1)
          completed.first.last[:content]
        else
          Legion::JSON.load(session.last_response.body).dig(:data, :content)
        end
      end
    end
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

  %i[native ruby].each do |surface|
    [false, true].each do |streaming|
      it "reconciles default full-history #{surface} delivery before and after archival, stream=#{streaming}" do
        history = [{ role: :system, content: 'Keep the original conversation instructions.' }]
        original_ids = []
        6.times do |index|
          history << { role: :user, content: "native-full-history-#{index}" }
          text = native_history_request(surface: surface, streaming: streaming, messages: history)
          expect(text).to eq('Hello there.')
          history << { role: :assistant, content: text }
          stored = Legion::LLM::Inference::Conversation.messages(conversation_id)
          expect(stored.map { |row| row.values_at(:role, :content) }).to eq(history.map { |row| row.values_at(:role, :content) })
          expect(stored.first(original_ids.size).map { |row| row[:id] }).to eq(original_ids)
          original_ids = stored.map { |row| row[:id] }
        end

        Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = true
        history << { role: :user, content: 'native-full-history-after-archive' }
        text = native_history_request(surface: surface, streaming: streaming, messages: history)
        expect(text).to eq('Hello there.')
        history << { role: :assistant, content: text }
        stored = Legion::LLM::Inference::Conversation.messages(conversation_id)
        expect(stored.map { |row| row.values_at(:role, :content) }).to eq(history.last(4).map { |row| row.values_at(:role, :content) })
        expect(confirmed_coverage.flatten).to eq(original_ids.first(original_ids.size - 2))
        expect(db[:local_knowledge].count).to eq(1)
      end
    end

    %i[system user].each do |prefix_role|
      it "stores explicit delta turns through #{surface} with a #{prefix_role} prefix" do
        allow(Legion::LLM::Call::DaemonClient).to receive(:available?).and_return(false)
        session = Rack::Test::Session.new(Rack::MockSession.new(native_app))
        expected = []
        %w[yes deploy yes].each do |text|
          prefix = prefix_role == :system ? [{ type: 'text', text: 'Keep every new turn.', cache_control: { type: 'ephemeral' } }] : 'Keep every new turn.'
          messages = [{ role: prefix_role, content: prefix }, { role: :user, content: text }]
          original_input = Legion::JSON.dump(messages)
          FakeProvider.with_scenario(:text) do
            if surface == :native
              session.post('/api/llm/inference', Legion::JSON.dump({ messages: messages, conversation_id: conversation_id, history_mode: :delta }),
                           'CONTENT_TYPE' => 'application/json')
              expect(session.last_response.status).to eq(200), session.last_response.body
              expect(Legion::JSON.load(session.last_response.body).dig(:data, :content)).to eq('Hello there.')
            else
              Legion::LLM.chat(messages: messages, conversation_id: conversation_id, history_mode: :delta)
            end
          end
          expected.push([prefix_role, 'Keep every new turn.'], [:user, text])
          expected << [:assistant, 'Hello there.']
          expect(Legion::LLM::Inference::Conversation.messages(conversation_id).map { |row| row.values_at(:role, :content) }).to eq(expected)
          dispatched = FakeProvider.calls.last[:messages]
          expect([dispatched.last.role, dispatched.last.text]).to eq([:user, text])
          if prefix_role == :system
            systems = dispatched.select { |message| message.role == :system }
            expect(systems.size).to eq(1)
            expect(systems.first.text).to end_with('Keep every new turn.')
            instruction = systems.first.content.find { |block| block.text == 'Keep every new turn.' }
            expect(instruction.cache_control).to eq(type: 'ephemeral')
          else
            expect(dispatched.last(2).map { |msg| [msg.role, msg.text] }).to eq([[:user, 'Keep every new turn.'], [:user, text]])
          end
          expect(Legion::JSON.dump(messages)).to eq(original_input)
        end
      end
    end
  end

  %i[nested flat].product([false, true]).each do |tool_shape, streaming|
    it "reconciles default native client-tool round replays, tools=#{tool_shape}, stream=#{streaming}" do
      session = Rack::Test::Session.new(Rack::MockSession.new(native_app))
      history = [{ role: :system, content: 'Use the declared client tool.' }, { role: :user, content: 'List the directory.' }]
      payload = {
        messages: history, conversation_id: conversation_id, stream: streaming, client_tool_passthrough: true,
        tools: [{ name: 'bash', description: 'Client shell', parameters: { type: 'object', properties: { command: { type: 'string' } } } }]
      }
      deliver = lambda do |scenario|
        FakeProvider.with_scenario(scenario) do
          session.post('/api/llm/inference', Legion::JSON.dump(payload),
                       'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => streaming ? 'text/event-stream' : 'application/json')
        end
        expect(session.last_response.status).to eq(200), session.last_response.body
        if streaming
          events = MatrixHelper.parse_sse(session.last_response.body)
          expect(events.map(&:first)).not_to include('error')
          events.find { |event| event.first == 'done' }.last
        else
          Legion::JSON.load(session.last_response.body).fetch(:data)
        end
      end

      first = deliver.call(:tool_single)
      expect(first[:requires_tool_result]).to be true
      expect(first[:tool_calls].size).to eq(1)
      tool_id = first[:tool_calls].first[:id]
      original_ids = Legion::LLM::Inference::Conversation.messages(conversation_id).map { |row| row[:id] }
      replayed_calls = first[:tool_calls]
      replayed_calls = replayed_calls.map { |call| { id: call[:id], name: call.dig(:function, :name), arguments: call.dig(:function, :arguments) } } if tool_shape == :flat
      history << { role: :assistant, content: first[:content], tool_calls: replayed_calls }
      history << { role: :tool, tool_call_id: tool_id, content: 'directory-result' }

      second = deliver.call(:text)
      expect(second[:content]).to eq('Hello there.')
      stored = Legion::LLM::Inference::Conversation.messages(conversation_id)
      expect(stored.map { |row| row[:role] }).to eq(%i[system user assistant tool assistant])
      expect(stored.first(original_ids.size).map { |row| row[:id] }).to eq(original_ids)
      second_ids = stored.map { |row| row[:id] }
      history << { role: :assistant, content: second[:content] }
      history << { role: :user, content: 'Acknowledge the result again.' }

      expect(deliver.call(:text)[:content]).to eq('Hello there.')
      stored = Legion::LLM::Inference::Conversation.messages(conversation_id)
      expect(stored.map { |row| row[:role] }).to eq(%i[system user assistant tool assistant user assistant])
      expect(stored.first(second_ids.size).map { |row| row[:id] }).to eq(second_ids)
      expect(stored.count { |row| row[:role] == :tool && row[:content] == 'directory-result' }).to eq(1)

      session.get("/v1/conversations/#{conversation_id}/items")
      expect(session.last_response.status).to eq(200), session.last_response.body
      items = Legion::JSON.load(session.last_response.body).fetch(:data)
      tool_item = items.find { |item| item[:id] == second_ids[2] }
      expect(tool_item[:content]).to include(
        type: 'tool_use', id: tool_id, name: 'bash',
        input: Legion::JSON.load(first[:tool_calls].first.dig(:function, :arguments))
      )
      session.get("/v1/conversations/#{conversation_id}/items/#{tool_item[:id]}")
      expect(session.last_response.status).to eq(200), session.last_response.body
      expect(Legion::JSON.load(session.last_response.body)).to eq(tool_item)
    end
  end

  it 'preserves caller instructions and injects history once per actual server-tool round' do
    Legion::LLM::Inference::Conversation.append(conversation_id, role: :user, content: 'prior question')
    Legion::LLM::Inference::Conversation.append(conversation_id, role: :assistant, content: 'prior answer')
    MatrixHelper.register_legion_tool!
    messages = [{ role: :system, content: 'Keep these caller instructions.' }, { role: :user, content: 'Execute the echo tool.' }]
    request = Legion::LLM::Inference::Request.build(messages: messages, conversation_id: conversation_id)
    response = FakeProvider.with_scenario(:server_tool_legion) { Legion::LLM::Inference::Executor.new(request).call }
    expect(response.message[:content]).to eq('tool result observed: ping')
    expect(FakeProvider.calls.size).to eq(2)
    FakeProvider.calls.each do |call|
      systems = call[:messages].select { |message| message.role == :system }.map(&:text)
      expect(systems.size).to eq(1)
      expect(systems.first.scan('Keep these caller instructions.').size).to eq(1)
      expect(systems.count { |text| text.include?('prior question') && text.include?('prior answer') }).to eq(1)
    end
  ensure
    MatrixHelper.unregister_legion_tool!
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

  %i[chat responses messages].each do |dialect|
    [false, true].each do |streaming|
      it "completes a #{dialect} request before another request's SQLite acknowledgment, stream=#{streaming} (H05)" do
        release = nil
        worker = nil
        follower = nil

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
        follower = Thread.new do
          text = history_request(dialect: dialect, streaming: streaming, messages: [{ role: :user, content: 'follower completes first' }])
          [text, FakeProvider.calls.last[:messages].map(&:text).join("\n")]
        end
        text, prompt = Timeout.timeout(10) { follower.value }
        expect(text).to eq('Hello there.')
        expect(prompt).to include('archive-owned-0', 'archive-owned-3', 'concurrent append survives')
        expect(Legion::Apollo::Local).to have_received(:ingest).once
        follower_ids = Legion::LLM::Inference::Conversation.messages(conversation_id).last(2).map { |row| row[:id] }
        release << true
        Timeout.timeout(10) { worker.value }
        expect(Legion::LLM::Inference::Conversation.messages(conversation_id)).to include(include(id: appended[:id], content: appended[:content]))
        expect(Legion::LLM::Inference::Conversation.raw_messages(conversation_id)).to include(include(id: internal[:id], content: internal[:content]))
        expected_ids = receipt[:request_messages].map { |row| row[:id] } + [receipt[:assistant_message][:id]]
        expect(Legion::LLM::Inference::Conversation.messages(conversation_id).map { |row| row[:id] }).to include(*expected_ids)
        expect(Legion::LLM::Inference::Conversation.raw_messages(conversation_id)).to include(include(curation_marker: true))
        expect(db[:local_knowledge].count).to eq(1)
        expect(db[:local_knowledge].first[:content]).not_to include(appended[:content])
        expect(Legion::LLM::Inference::Conversation.messages(conversation_id).last(2).map { |row| row[:id] }).to eq(follower_ids)
        expect(db[:local_knowledge].first[:content]).not_to include('follower completes first')
      ensure
        release << true if release
        follower.kill if follower&.alive?
        follower&.join
        worker.kill if worker&.alive?
        worker&.join
      end
    end
  end
end
