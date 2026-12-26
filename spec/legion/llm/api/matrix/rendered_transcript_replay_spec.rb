# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'

RSpec.describe 'Exact replay of a delivered server tool transcript' do
  let(:person) { { type: :human, identity: 'reader', principal_id: 'reader-id', project: 'sample' } }
  let(:thread_id) { SecureRandom.uuid }
  let(:history) { Legion::LLM::Inference::Conversation }
  let(:history_key) { history.history_key(conversation_id: thread_id, requested_by: person) }
  let(:first) { { role: 'user', content: 'Echo this sample.' } }
  let(:second) { { role: 'user', content: 'What comes next?' } }
  let(:observed) { [] }
  let(:dialogue) { [] }
  let(:reply_ids) { [] }
  let(:displayed_pair) { [{ role: :user, content: first[:content] }, { role: :assistant, content: 'tool result observed: ping' }] }
  let(:path) { '/v1/chat/completions' }
  let(:stream) { false }
  let(:registered) { :namespaces }
  let(:app) do
    tree = registered
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      helpers Legion::Logging::Helper
      if tree == :namespaces
        register Sinatra::Namespace
        helpers Legion::LLM::API::Namespaces::Helpers
        namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
        register Legion::LLM::API::Namespaces::OpenAI::Chat::Completions
      else
        register Legion::LLM::API::Native::Helpers
        register Legion::LLM::API::Native::Inference
        register Legion::LLM::API::OpenAI::ChatCompletions
      end
    end
  end

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    Thread.current[:fake_server_tool_round] = 0
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_call_original
    stub_const('Legion::Identity::Request', Class.new)
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:response_conversation).and_return(nil)
    allow(Legion::Gaia).to receive(:observe_turn) do |**turn, &history_reader|
      observed << turn.fetch(:content)
      dialogue << history_reader.call(max_messages: 6, max_bytes: 8192)
      { observed: true, context_key: 'global' }
    end
    expect(Legion::Gaia).not_to receive(:record_response_applied)
  end

  after do
    Thread.current[:fake_server_tool_round] = 0
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def render(messages:, owner: person, scenario: :text, in_reply_to: nil, request_id: nil, tools: nil, previous_response_id: nil, instructions: nil, history_mode: 'replay', **)
    caller = double('verified request', to_caller_hash: { requested_by: owner })
    allow(Legion::Identity::Request).to receive(:from_env).and_return(caller)
    payload = { model: MatrixHelper::FAKE_MODEL, messages: messages, conversation_id: thread_id, history_mode: history_mode, stream: stream }
    payload[:tools] = tools if tools
    payload[:max_tokens] = 128 if path == '/v1/messages'
    if path == '/v1/responses'
      payload[:input] = payload.delete(:messages)
      payload.delete(:conversation_id)
      payload.delete(:history_mode) if previous_response_id
      payload[:previous_response_id] = previous_response_id if previous_response_id
      payload[:instructions] = instructions if instructions
    end
    payload.merge!(in_reply_to: in_reply_to, request_id: request_id).compact!
    callbacks = []
    env = Rack::MockRequest.env_for(
      path, method: 'POST', input: Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json',
      'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json', 'rack.response_finished' => callbacks
    )
    env['HTTP_THREAD_ID'] = thread_id if path == '/v1/responses'
    bytes = +''
    FakeProvider.with_scenario(scenario) do
      status, headers, body = app.call(env)
      body.each { |part| bytes << part }
      body.close if body.respond_to?(:close)
      expect(status).to eq(200)
      reply_ids << if stream && path == '/v1/responses'
                     MatrixHelper.parse_sse(bytes).filter_map { |_, event| event&.dig(:response, :id) }.last
                   elsif stream
                     MatrixHelper.parse_sse(bytes).filter_map { |_, event| event&.dig(:id) }.first
                   else
                     result = Legion::JSON.load(bytes)
                     result[:id] || result.dig(:data, :response_id)
                   end
      finish = lambda do |error: nil|
        callbacks.reverse_each { |callback| callback.call(env, status, headers, error) }
      end
      [assistant_text(bytes: bytes), finish]
    end
  end

  def assistant_text(bytes:, **)
    return MatrixHelper.parse_sse(bytes).filter_map { |_, event| event&.dig(:choices, 0, :delta, :content) }.join if stream

    payload = Legion::JSON.load(bytes)
    return payload.dig(:data, :content) if path == '/api/llm/inference'

    payload.dig(:choices, 0, :message, :content)
  end

  def follow_up(text:, owner: person, **)
    messages = [first, { role: 'assistant', content: text }, second]
    render(messages: messages, owner: owner).last.call
  end

  def exchange(**)
    render(messages: [first], scenario: :server_tool_legion).tap do |text, _|
      expect(text).to include('echo:ping', 'tool result observed: ping')
    end
  end

  def verify_replay
    sent = FakeProvider.calls.last.fetch(:messages)
    expect(sent.reject { |row| row.role == :system }.map(&:role)).to eq(%i[user assistant tool assistant user])
    expect(sent.select { |row| row.role == :system }.map(&:text).join).not_to include('echo:ping', 'tool result observed: ping', 'Tools used in this conversation')
    expect(sent.find { |row| row.role == :tool }).to have_attributes(name: 'fake_legion_echo', tool_call_id: 'call_fake_legion', text: 'echo:ping')
    expect(history.messages(history_key).count { |row| row[:role] == :tool }).to eq(1)
  end

  %i[namespaces legacy].each do |tree|
    context "with #{tree} Messages tool updates" do
      let(:path) { '/v1/messages' }
      let(:stream) { true }
      let(:app) do
        next MatrixHelper.app_class if tree == :namespaces

        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          register Legion::LLM::API::Native::Helpers
          register Legion::LLM::API::Anthropic::Messages
        end
      end

      before do
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_wrap_original do |original, **args|
          Legion::LLM::Tools::Progress.report(message: "Checking sources\n")
          Legion::LLM::Tools::Progress.report(message: "Review complete\n")
          original.call(**args)
        end
      end

      def assistant_text(bytes:, **)
        blocks = []
        inputs = Hash.new { |hash, index| hash[index] = +'' }
        MatrixHelper.parse_sse(bytes).each do |event, payload|
          case event
          when 'content_block_start' then blocks[payload[:index]] = payload.fetch(:content_block).dup
          when 'content_block_delta'
            blocks.fetch(payload[:index])[:text] += payload.dig(:delta, :text) if payload.dig(:delta, :type) == 'text_delta'
            inputs[payload[:index]] << payload.dig(:delta, :partial_json) if payload.dig(:delta, :type) == 'input_json_delta'
          when 'content_block_stop'
            index = payload[:index]
            blocks.fetch(index)[:input] = Legion::JSON.load(inputs.delete(index)) if inputs.key?(index)
          end
        end
        blocks
      end

      [true, false].each do |exact|
        it "retains only a verified question and answer after progress blocks, exact=#{exact}" do
          blocks, finish = render(messages: [first], scenario: :server_tool_legion)
          finish.call
          expect(blocks.map { |item| item[:type] }).to eq(%w[server_tool_use text text server_tool_result text])
          blocks[1][:text] = 'Edited status' unless exact
          follow_up(text: blocks)
          expect(observed).to eq(exact ? [first[:content], second[:content]] : [first[:content]])
          expect(dialogue).to eq(exact ? [[], displayed_pair] : [[]])
          verify_replay if exact
          expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
        end
      end

      %i[arguments name result id missing_action missing_result].each do |change|
        it "withholds a partial or changed server transcript, change=#{change}" do
          blocks, finish = render(messages: [first], scenario: :server_tool_legion)
          finish.call
          action = blocks.find { |row| row[:type] == 'server_tool_use' }
          result = blocks.find { |row| row[:type] == 'server_tool_result' }
          case change
          when :arguments then action[:input] = { value: 'other' }
          when :name then action[:name] = 'other'
          when :result then result[:content].first[:text] = 'edited result'
          when :id then result[:id] = 'other'
          when :missing_action then blocks.delete(action)
          when :missing_result then blocks.delete(result)
          end
          follow_up(text: blocks)
          expect(observed).to eq([first[:content]])
          expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
        end
      end
    end
  end

  %i[namespaces legacy].product([false, true]).each do |tree, streaming|
    context "with #{tree} Responses MCP replay, stream=#{streaming}" do
      let(:path) { '/v1/responses' }
      let(:stream) { streaming }
      let(:app) do
        next MatrixHelper.app_class if tree == :namespaces

        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          register Legion::LLM::API::Native::Helpers
          register Legion::LLM::API::OpenAI::Responses
        end
      end

      def assistant_text(bytes:, **)
        return Legion::JSON.load(bytes).fetch(:output) unless stream

        frames = MatrixHelper.parse_sse(bytes).filter_map(&:last)
        frames.find { |row| row[:type] == 'response.completed' }.dig(:response, :output)
      end

      it 'keeps the delivered pair for a Responses delta with an inline developer instruction' do
        render(messages: [first], scenario: :server_tool_legion).last.call
        rule = { type: 'message', role: 'developer', content: 'Use the report.' }
        render(messages: [rule, second], previous_response_id: reply_ids.last, request_id: 'next').last.call
        expect(dialogue).to eq([[], displayed_pair])
        expect(FakeProvider.calls.last.fetch(:messages).first.text).to include(rule[:content])
        verify_replay
      end

      it 'withholds loaded dialogue for a Responses delta containing a non-message item' do
        render(messages: [first], scenario: :server_tool_legion).last.call
        items = [{ role: 'system', content: 'Use the report.' }, { type: 'reasoning', id: 'reason', summary: [] }, second]
        render(messages: items, previous_response_id: reply_ids.last, request_id: 'next').last.call
        expect(observed).to eq([first[:content], second[:content]])
        expect(dialogue).to eq([[], []])
      end

      it 'keeps an actual new multi-message delta when only the last user wording repeats' do
        render(messages: [first], request_id: 'first').last.call
        new_pair = [{ role: 'user', content: 'Added context' }, { role: 'assistant', content: 'Added answer' }]
        render(messages: [*new_pair, first], request_id: 'second', previous_response_id: reply_ids.last).last.call
        visible = history.messages(history_key)
        expect(visible.map { |row| row[:role] }).to eq(%i[user assistant user assistant user assistant])
        expect(visible.select { |row| row[:role] == :user }.map { |row| row[:content] }).to eq([first[:content], 'Added context', first[:content]])
      end

      %i[exact arguments question result].each do |change|
        it "checks the whole generated exchange, change=#{change}" do
          items, finish = render(messages: [first], scenario: :server_tool_legion)
          finish.call
          action = items.find { |item| item[:type] == 'mcp_call' }
          expect(action).to include(name: 'fake_legion_echo')
          question = first.dup
          case change
          when :question then question[:content] = 'Different prompt.'
          when :arguments then action[:arguments] = Legion::JSON.dump({ value: 'different' })
          when :result then action[:output] = 'different'
          end
          render(messages: [question, *items, second]).last.call
          expect(observed).to eq(change == :exact ? [first[:content], second[:content]] : [first[:content]])
          expect(dialogue).to eq(change == :exact ? [[], displayed_pair] : [[]])
          verify_replay if change == :exact
          expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
        end
      end

      if streaming
        context 'with server tool progress on the completed response' do
          before do
            allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_wrap_original do |original, **args|
              Legion::LLM::Tools::Progress.report(message: "Checking sources\n")
              Legion::LLM::Tools::Progress.report(message: "Review complete\n")
              original.call(**args)
            end
          end

          it 'keeps an imported split answer when a failed MCP result exceeds the lane on the next delta' do
            Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 600
            failure = { error: 'Incomplete report.', report: '界' * 80_000 }
            payload = Legion::JSON.dump(failure)
            allow(MatrixHelper::FakeLegionEcho).to receive(:call) do |**|
              Legion::LLM::Tools::Progress.report(message: "Checking sources\n")
              Legion::LLM::Tools::Progress.report(message: "Review complete\n")
              failure
            end
            items, finish = render(messages: [first], scenario: :server_tool_legion)
            finish.call
            expect(items).to include(include(type: 'mcp_call', output: payload, status: 'failed'))
            history.reset!
            note = items.find { |item| item[:phase] == 'commentary' }
            note.delete(:phase)
            note[:content].first[:text] = 'Independent note.'
            question = { role: 'user', content: 'What did the note mean?' }
            render(messages: [first, *items, question], previous_response_id: reply_ids.last, request_id: 'resume').last.call
            render(messages: [second], previous_response_id: reply_ids.last, request_id: 'delta').last.call

            sent = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
            expect(sent.map(&:role)).to eq(%i[user assistant tool assistant assistant user assistant user])
            expect(sent[1].tool_calls).to contain_exactly(have_attributes(id: 'call_fake_legion', status: :error, result: nil))
            expect(sent[2].text.length).to be <= 600
            expect(Legion::JSON.load(sent[2].text)).to start_with('[TRUNCATED:')
            expect(sent[3..5].map(&:text)).to eq(['Independent note.', displayed_pair.last[:content], question[:content]])
            expect(history.messages(history_key).select { |row| row[:role] == :tool }.map { |row| row[:content] }).to eq([payload])
            expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
          end

          %i[original edited].each do |variant|
            it "retains the split answer after an unmarked assistant item on a cold delta, note=#{variant}" do
              items, finish = render(messages: [first], scenario: :server_tool_legion)
              finish.call
              history.reset!
              note = items.find { |item| item[:phase] == 'commentary' }
              note.delete(:phase)
              note[:content].first[:text] = 'The reading room opens at nine.' if variant == :edited
              text = note[:content].first[:text]
              part = items.last.fetch(:content).first
              answer = part.fetch(:text)
              items.last[:content] = [part.merge(text: answer[0...-9]), part.merge(text: answer[-9..])]
              question = { role: 'user', content: 'Why did you say “Checking sources”?' }
              render(messages: [first, *items, question], previous_response_id: reply_ids.last, request_id: 'resume').last.call
              sent = FakeProvider.calls.last.fetch(:messages)
              expect(sent.last(4).map(&:text)).to eq([text, "Review complete\n", answer, question[:content]])
              expect(dialogue.last).to be_empty

              render(messages: [second], previous_response_id: reply_ids.last, request_id: 'delta').last.call
              sent = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
              expect(sent.map(&:role)).to eq(%i[user assistant tool assistant assistant user assistant user])
              expect(sent[2]).to have_attributes(name: 'fake_legion_echo', tool_call_id: 'call_fake_legion', text: 'echo:ping')
              expect(sent[3..5].map(&:text)).to eq([text, answer, question[:content]])
              expect(sent.map(&:text).count(answer)).to eq(1)
              expect(sent.map(&:text)).not_to include("Review complete\n")
              expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
            end
          end

          [false, true].each do |cold|
            it "keeps the actual answer across two full Responses continuations and a delta, cold=#{cold}" do
              items, finish = render(messages: [first], scenario: :server_tool_legion, instructions: 'Initial rule.')
              finish.call
              expect(items.count { |item| item[:phase] == 'commentary' }).to eq(2)
              expect(reply_ids.last).to be_a(String)
              history.reset! if cold
              prior = [first, *items, second]
              output, finish = render(messages: prior, previous_response_id: reply_ids.last, request_id: 'second-request', instructions: 'Changed rule.')
              finish.call
              expect(FakeProvider.calls.last.fetch(:messages).first.text).to include('Changed rule.')
              expect(FakeProvider.calls.last.fetch(:messages).first.text).not_to include('Initial rule.')
              third = { role: 'user', content: 'What is the next check?' }
              render(messages: [*prior, *output, third], previous_response_id: reply_ids.last, request_id: 'third-request').last.call
              fourth = { role: 'user', content: 'Explain the check.' }
              render(messages: [fourth], previous_response_id: reply_ids.last, request_id: 'fourth-request').last.call
              delivered = FakeProvider.calls.last.fetch(:messages)
              expect(delivered.map(&:text).join).not_to include('Initial rule.', 'Changed rule.', 'Checking sources', 'Review complete')
              visible = delivered.reject { |row| row.role == :system }
              expect(visible.map(&:role)).to eq(%i[user assistant tool assistant user assistant user assistant user])
              expect(visible.fetch(2).text).to eq('echo:ping')
              expect(visible.fetch(3).text).to eq('tool result observed: ping')
              expect(visible.select { |row| row.role == :user }.map(&:text)).to eq([first, second, third, fourth].map { |row| row[:content] })
              expect(history.messages(history_key).count { |row| row[:role] == :tool }).to eq(1)
              expect(dialogue.fetch(1)).to eq(cold ? [] : displayed_pair)
              expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
            end
          end

          %i[exact submitted preamble].each do |mode|
            it "keeps the question and final answer without learning the progress items, mode=#{mode}" do
              if mode == :preamble
                allow(FakeProvider::Fixtures).to receive(:server_tool_legion_response).and_wrap_original do |original, model|
                  reply = original.call(model)
                  reply.tool_calls.empty? ? reply : reply.with(text: "I'll check the fixture.\n")
                end
              end
              items, finish = render(messages: [first], scenario: :server_tool_legion)
              finish.call
              expect(items.count { |item| item[:phase] == 'commentary' }).to eq(mode == :preamble ? 3 : 2)
              previous = history.replay_state(conversation_id: history_key).delivered_answer
              expect(previous[:progress_signature]).to match(/\Aprogress:[0-9a-f]{64}\z/)
              submission = mode == :submitted ? 'second-request' : nil
              render(messages: [first, *items, second], request_id: submission).last.call
              expect(observed).to eq([first[:content], second[:content]])
              expect(dialogue).to eq([[], displayed_pair])
              verify_replay
              retained = history.replay_state(conversation_id: history_key).binding_for(message_id: previous[:message_id])
              expect(retained[:progress_signature]).to eq(previous[:progress_signature])
              expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
            end
          end

          %i[text id phase status order missing duplicate arguments result disconnected].each do |change|
            it "requires the exact delivered progress and action, change=#{change}" do
              items, finish = render(messages: [first], scenario: :server_tool_legion)
              finish.call(error: change == :disconnected ? IOError.new('disconnected') : nil)
              progress = items.select { |item| item[:phase] == 'commentary' }
              expect(progress.size).to eq(2)
              action = items.find { |item| item[:type] == 'mcp_call' }
              case change
              when :text then progress.first[:content].first[:text] = 'Changed status'
              when :id then progress.first[:id] = 'different-item'
              when :phase then progress.first.delete(:phase)
              when :status then progress.first[:status] = 'incomplete'
              when :order then items[1], items[2] = items[2], items[1]
              when :missing then items.delete(progress.first)
              when :duplicate then items.insert(1, progress.first)
              when :arguments then action[:arguments] = Legion::JSON.dump({ value: 'different' })
              when :result then action[:output] = 'different'
              end
              render(messages: [first, *items, second]).last.call
              expect(observed).to eq([first[:content]])
              expect(dialogue).to eq([[]])
              expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
            end
          end
        end
      end
    end
  end

  routes = [['/v1/chat/completions', false], ['/v1/chat/completions', true], ['/api/llm/inference', false]]
  %i[namespaces legacy].product(routes).each do |tree, (route, streaming)|
    context "with #{tree} #{route} and stream=#{streaming}" do
      let(:registered) { tree }
      let(:path) { route }
      let(:stream) { streaming }

      it 'admits only the new question and retains the original generated history' do
        text, finish = exchange
        stored = history.messages(history_key)
        expect(stored.last[:content]).to eq('tool result observed: ping')
        2.times { finish.call }
        expect(history.messages(history_key)).to eq(stored)
        follow_up(text: text)
        verify_replay
        follow_up(text: text)

        expect(observed).to eq([first[:content], second[:content]])
        expect(dialogue).to eq([[], displayed_pair])
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
        expect(history.messages(history_key).map { |item| item[:content] }).not_to include(text)
      end

      if route == '/v1/chat/completions'
        it 'keeps the delivered pair when a Chat follow-up has only instructions before the new question' do
          exchange.last.call
          items = [{ role: 'system', content: 'Use the report.' }, { role: 'developer', content: 'Answer briefly.' }, second]
          render(messages: items, in_reply_to: reply_ids.last).last.call
          expect(observed).to eq([first[:content], second[:content]])
          expect(dialogue).to eq([[], displayed_pair])
          expect(FakeProvider.calls.last.fetch(:messages).first.text).to include('Use the report.', 'Answer briefly.')
          verify_replay
        end
      end

      it 'uses the delivered response ID for a one-message follow-up without another tool call' do
        exchange.last.call
        expect(reply_ids.last).not_to be_empty
        render(messages: [second], in_reply_to: reply_ids.last).last.call
        expect(observed).to eq([first[:content], second[:content]])
        expect(dialogue).to eq([[], displayed_pair])
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
      end

      it 'omits the pair when the replayed result was edited despite an independent new question' do
        text, finish = exchange
        finish.call
        altered = { role: 'assistant', content: text.sub('echo:ping', 'echo:changed') }
        render(messages: [first, altered, second], request_id: SecureRandom.uuid).last.call
        expect(observed).to eq([first[:content], second[:content]])
        expect(dialogue).to eq([[], []])
      end

      it 'rejects an edited server result' do
        text, finish = exchange
        finish.call
        follow_up(text: text.sub('echo:ping', 'echo:changed'))
        expect(observed).to eq([first[:content]])
      end

      it 'rejects a failed write, even after a second completion callback' do
        text, finish = exchange
        finish.call(error: Errno::EPIPE.new)
        finish.call
        follow_up(text: text)
        expect(observed).to eq([first[:content]])
      end
    end
  end

  it 'keeps distinct identified exchanges through similarity filtering while collapsing retries and ordinary duplicate notes' do
    Legion::Settings[:llm][:context_curation].merge!(enabled: true, dedup_enabled: true)
    note = 'The main desk is near the front entrance.'
    2.times { history.append(history_key, role: :user, content: note) }
    question = { role: 'user', content: 'When will the reading room open for visitors?' }
    answer = 'The reading room opens at nine.'
    allow(FakeProvider::Fixtures).to receive(:text_response).and_wrap_original do |original, model|
      original.call(model).with(text: answer)
    end

    render(messages: [question], request_id: 'one').last.call(error: Errno::EPIPE.new)
    render(messages: [question], request_id: 'one').last.call
    render(messages: [question], request_id: 'one').last.call
    render(messages: [question], request_id: 'two').last.call
    expect(Legion::LLM::Inference::Background.shutdown).to be(true)
    Legion::LLM::Inference::Background.start
    expect(history.raw_messages(history_key).any? { |row| row[:curation_marker] }).to be(true)

    render(messages: [second], request_id: 'three').last.call
    visible = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
    expect(visible.map(&:text)).to eq([note, question[:content], answer, question[:content], answer, second[:content]])
    expect(history.messages(history_key).count { |row| row[:content] == note }).to eq(2)
  end

  context 'with separate assistant items after an imported MCP round' do
    let(:message_type) { Legion::Extensions::Llm::Canonical::Message }
    let(:note) { message_type.build(role: :assistant, content: 'The caller added this note.') }
    let(:answer) { message_type.build(role: :assistant, content: 'The last answer has two parts.') }

    def batch(ids:, status: :success, **)
      calls = ids.map do |id|
        Legion::Extensions::Llm::Canonical::ToolCall.build(
          id: id, name: 'sample', arguments: { part: id }, source: :mcp, status: status, result: "Result #{id}"
        )
      end
      results = calls.reverse.map do |call|
        message_type.build(role: :tool, tool_call_id: call.id, name: call.name, content: call.result)
      end
      [message_type.build(role: :assistant, content: '', tool_calls: calls), *results]
    end

    it 'retains a parallel last round in its returned order and each following assistant item' do
      supplied = [message_type.build(**first), *batch(ids: ['a']), *batch(ids: %w[b c]), note, answer]
      history.ingest_turn(conversation_id: history_key, messages: supplied, generated_messages: [], assistant_message: nil)
      render(messages: [second], request_id: 'next').last.call
      sent = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
      expect(sent.map(&:role)).to eq(%i[user assistant tool assistant tool tool assistant assistant user])
      expect(sent.select { |row| row.role == :tool }.map(&:tool_call_id)).to eq(%w[a c b])
      expect(sent.last(3).map(&:text)).to eq([note.text, answer.text, second[:content]])
      expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
    end

    context 'with a native client returning the same calls in a different order' do
      let(:path) { '/api/llm/inference' }

      it 'does not restore a second copy of either result' do
        earlier = [message_type.build(**first), *batch(ids: %w[a b]), answer]
        history.ingest_turn(conversation_id: history_key, messages: earlier, generated_messages: [], assistant_message: nil)
        packet = batch(ids: %w[b a]).map { |row| row.to_h.slice(:role, :content, :name, :tool_calls, :tool_call_id) }
        render(messages: packet, history_mode: 'delta', request_id: 'return').last.call
        sent = FakeProvider.calls.last.fetch(:messages)
        expect(sent.select { |row| row.role == :tool }.map(&:tool_call_id)).to eq(%w[a b])
        expect(sent.flat_map { |row| Array(row.tool_calls).map(&:id) }).to eq(%w[b a])
        expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
      end
    end

    context 'with a native client returning a serialized assistant call' do
      let(:path) { '/api/llm/inference' }

      %i[echo changed result_only].each do |shape|
        it "matches calls stored as hashes, shape=#{shape}" do
          action, result = batch(ids: ['a'])
          action = action.with(content: 'Checking.')
          history.ingest_turn(conversation_id: history_key, messages: [message_type.build(**first)], generated_messages: [], assistant_message: action)
          history.ingest_turn(conversation_id: history_key, messages: [result, answer], generated_messages: [], assistant_message: nil)
          before = history.messages(history_key)
          expect(before[1][:tool_calls]).to eq(action.tool_calls.map(&:to_h))

          part = shape == :changed ? 'other' : 'a'
          call = { id: 'a', name: 'sample', arguments: { part: part } }
          packet = [{ role: 'assistant', content: action.text, tool_calls: [call] }, result.to_h.slice(:role, :name, :content, :tool_call_id)]
          packet.shift if shape == :result_only
          render(messages: packet, history_mode: 'delta', request_id: 'return').last.call
          sent = FakeProvider.calls.last.fetch(:messages)
          expected = { echo: ['a'], changed: %w[a other], result_only: [] }.fetch(shape)
          expect(sent.flat_map { |row| Array(row.tool_calls).map { |item| item.arguments[:part] } }).to eq(expected)
          expect(sent.select { |row| row.role == :tool }.map(&:text)).to eq([result.text] * (shape == :changed ? 2 : 1))
          expect(history.messages(history_key).first(before.size)).to eq(before)
          expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
        end
      end

      it 'does not promote a malformed stored call or interrupt the supplied packet' do
        history.append(history_key, role: :assistant, content: 'Unreadable.', tool_calls: [{ id: 'invalid' }])
        packet = batch(ids: ['a']).map { |row| row.to_h.slice(:role, :content, :name, :tool_calls, :tool_call_id) }
        render(messages: packet, history_mode: 'replay', request_id: 'return').last.call
        sent = FakeProvider.calls.last.fetch(:messages)
        expect(sent.flat_map { |row| Array(row.tool_calls).map(&:id) }).to eq(['a'])
        expect(sent.select { |row| row.role == :tool }.map(&:text)).to eq(['Result a'])
        expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
      end
    end

    %i[absent generated interrupted pending changed].each do |variant|
      it "declines an extra assistant item without matching input evidence, variant=#{variant}" do
        round = batch(ids: ['a'], status: variant == :pending ? :pending : :success)
        round[-1] = round.last.with(content: 'Edited result.') if variant == :changed
        supplied = [message_type.build(**first), *round, note]
        supplied << note.with(content: 'Removed.') if variant == :interrupted
        supplied << answer unless variant == :generated
        stored = history.ingest_turn(conversation_id: history_key, messages: supplied, generated_messages: [],
                                     assistant_message: variant == :generated ? answer : nil)
        allow(history).to receive(:replay_state).and_return(nil) if variant == :absent
        history.tombstone_item(conversation_id: history_key, item_id: stored[:request_messages][-2][:id]) if variant == :interrupted
        render(messages: [second], request_id: 'next').last.call
        sent = FakeProvider.calls.last.fetch(:messages)
        expect(sent.map(&:text)).not_to include(answer.text, 'Removed.')
        expect(sent.last.text).to eq(second[:content])
      end
    end
  end

  it 'accepts text blocks only when their canonical text exactly reproduces the transcript' do
    text, finish = exchange
    finish.call
    blocks = [text[0...10], text[10..]].map { |part| { type: 'text', text: part } }
    follow_up(text: blocks)
    expect(observed).to eq([first[:content], second[:content]])
  end

  %i[question answer].each do |shared|
    it "keeps an earlier confirmed pair when a shorter replay repeats only its #{shared}" do
      next_prompt = shared == :question ? first : second
      outputs = ['First answer.', shared == :answer ? 'First answer.' : 'Another answer.', 'Current reply.']
      allow(FakeProvider::Fixtures).to receive(:text_response).and_wrap_original do |original, model|
        original.call(model).with(text: outputs.shift)
      end
      earlier, finish = render(messages: [first], request_id: 'first-delivery')
      finish.call
      later, finish = render(messages: [next_prompt], request_id: 'second-delivery')
      finish.call
      current = { role: 'user', content: 'A different question.' }
      render(messages: [next_prompt, { role: 'assistant', content: later }, current], request_id: 'third-delivery').last.call
      visible = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
      expect(visible.map(&:role)).to eq(%i[user assistant user assistant user])
      expect(visible.map(&:text)).to eq([first[:content], earlier, next_prompt[:content], later, current[:content]])
    end
  end

  it 'keeps a new identical question distinct after an interrupted retry of a delivered answer' do
    output = ['Visible reply.', 'Unseen retry.', 'Independent reply.', 'Last reply.']
    allow(FakeProvider::Fixtures).to receive(:text_response).and_wrap_original do |original, model|
      original.call(model).with(text: output.shift)
    end
    earlier, finish = render(messages: [first], request_id: 'original')
    finish.call
    render(messages: [first], request_id: 'original').last.call(error: Errno::EPIPE.new)
    expect(history.messages(history_key, visible_only: true).map { |row| row[:content] }).to eq([first[:content], earlier])
    expect(history.raw_messages(history_key).map { |row| row[:content] }).to include('Unseen retry.')

    supplied = [first, { role: 'assistant', content: earlier }, first]
    render(messages: supplied, request_id: 'independent').last.call
    render(messages: [second], request_id: 'last').last.call
    visible = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
    expect(visible.map(&:text)).to eq([first[:content], earlier, first[:content], 'Independent reply.', second[:content]])
  end

  it 'retains just the latest unconfirmed answer on subsequent turns without granting delivery credit' do
    outputs = ['First reply.', 'Second reply.', 'Next reply.', 'Last reply.']
    allow(FakeProvider::Fixtures).to receive(:text_response).and_wrap_original do |original, model|
      original.call(model).with(text: outputs.shift)
    end
    2.times { render(messages: [first], request_id: 'interrupted').last.call(error: Errno::EPIPE.new) }
    render(messages: [second], request_id: 'other').last.call
    expect(dialogue.last).to be_empty
    current = { role: 'user', content: 'Another question.' }
    render(messages: [current], request_id: 'last').last.call
    visible = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
    expect(visible.map(&:text)).to eq([first[:content], 'Second reply.', second[:content], 'Next reply.', current[:content]])
    expect(dialogue.last.map { |row| row[:content] } & ['First reply.', 'Second reply.']).to be_empty
  end

  it 'uses the same unconfirmed client-tool answer after a later turn has replaced the pending handoff' do
    tools = [{ type: 'function', function: { name: 'fixture_probe', parameters: { type: 'object', properties: {} } } }]
    action = FakeProvider::Fixtures.tool_call(name: 'fixture_probe', args: {}, id: 'client-1')
    allow(FakeProvider::Fixtures).to receive(:tool_single_response).and_wrap_original do |original, model|
      original.call(model).with(tool_calls: [action])
    end
    output = ['First reply.', 'Second reply.', 'Next reply.', 'Last reply.']
    allow(FakeProvider::Fixtures).to receive(:text_response).and_wrap_original do |original, model|
      original.call(model).with(text: output.shift)
    end
    render(messages: [first], tools: tools, request_id: 'ask', scenario: :tool_single).last.call
    supplied = [first, { role: 'assistant', tool_calls: [{ type: 'function', id: action.id, function: { name: action.name, arguments: '{}' } }] },
                { role: 'tool', tool_call_id: action.id, content: 'Result.' }]
    2.times { render(messages: supplied, tools: tools, request_id: 'result').last.call(error: Errno::EPIPE.new) }
    render(messages: [second], request_id: 'next').last.call
    expect(dialogue.last).to be_empty
    render(messages: [{ role: 'user', content: 'Continue.' }], request_id: 'last').last.call
    sent = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
    expect(sent.map(&:role)).to eq(%i[user assistant tool assistant user assistant user])
    expect(sent.map(&:text).drop(2)).to eq(['Result.', 'Second reply.', second[:content], 'Next reply.', 'Continue.'])
  end

  context 'when native messages begin with a system instruction' do
    let(:path) { '/api/llm/inference' }

    %i[completed duplicate incomplete].each do |shape|
      it "separates a genuine new message from #{shape} client results in a delta" do
        render(messages: [first], request_id: 'earlier').last.call
        history.append(history_key, role: :user, content: 'Attached note.')
        result = { role: :tool, tool_call_id: 'one', content: 'First result.' }
        other = result.merge(tool_call_id: shape == :duplicate ? 'one' : 'two', content: 'Second result.')
        other[:status] = 'in_progress' if shape == :incomplete
        render(messages: [result, other, second], request_id: 'new', history_mode: 'delta').last.call
        sent = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
        prefix = shape == :completed ? [first[:content], 'Hello there.', 'Attached note.'] : []
        expect(sent.map(&:text)).to eq(prefix + ['First result.', 'Second result.', second[:content]])
        expect(sent.flat_map { |row| Array(row.tool_calls) }).to be_empty
        expect(observed).to eq([first[:content], second[:content]])
        expect(dialogue.last).to be_empty
      end
    end

    [%i[server_tool_legion server_tool_legion], %i[server_tool_legion text], %i[text server_tool_legion]].each do |original, retry_kind|
      it "restores only the delivered #{original} after a failed #{retry_kind} regeneration" do
        system = { role: 'system', content: 'Keep the original instruction.' }
        seed = { role: 'user', content: 'Set the baseline.' }
        render(messages: [system, seed], request_id: 'seed').last.call
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return('Initial result.', 'Other result.')
        accepted, finish = render(messages: [system, first], request_id: 'attempt', scenario: original)
        finish.call
        render(messages: [system, first], request_id: 'attempt', scenario: retry_kind).last.call(error: Errno::EPIPE.new)
        render(messages: [system, first, { role: 'assistant', content: accepted }, second], request_id: 'follow').last.call
        sent = FakeProvider.calls.last.fetch(:messages)
        expected = original == :text ? %i[system user assistant user assistant user] : %i[system user assistant user assistant tool assistant user]
        expect(sent.map(&:role)).to eq(expected)
        expect(sent.select { |row| row.role == :tool }.map(&:text)).to eq(original == :text ? [] : ['Initial result.'])
        expect(sent.first.text).not_to include('Other result.')
      end
    end

    %i[delivered interrupted earlier_reply_removed no_followup_id quote quote_after_failure].each do |mode|
      it "keeps one server result with the right answer after a retry (#{mode})" do
        system = { role: 'system', content: 'Keep the original instruction.' }
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return('Result one.', 'Result two.')
        outputs = ['First reply.', 'Second reply.']
        allow(FakeProvider::Fixtures).to receive(:server_tool_legion_response).and_wrap_original do |original, model|
          response = original.call(model)
          Array(response.tool_calls).any? ? response : response.with(text: outputs.shift)
        end
        render(messages: [system, first], request_id: 'first-contact', scenario: :server_tool_legion).last.call
        delivered = !%i[interrupted quote_after_failure].include?(mode)
        render(messages: [system, first], request_id: 'first-contact', scenario: :server_tool_legion).last.call(error: delivered ? nil : Errno::EPIPE.new)
        if mode == :earlier_reply_removed
          old = history.messages(history_key).find { |row| row[:role] == :assistant && row[:content] == 'First reply.' }
          history.tombstone_item(conversation_id: history_key, item_id: old.fetch(:id))
        end
        quoted = %i[quote quote_after_failure].include?(mode)
        follow_up = quoted ? second.merge(quoted: true) : second
        prior = observed.dup
        render(messages: [system, follow_up], request_id: mode == :no_followup_id ? nil : 'next-contact').last.call
        visible = FakeProvider.calls.last.fetch(:messages)
        expect(visible.map(&:role)).to eq(%i[system user assistant tool assistant user])
        expect(visible[3].text).to eq(delivered ? 'Result two.' : 'Result one.')
        expect(visible[4].text).to eq(delivered ? 'Second reply.' : 'First reply.')
        expect(visible.last.text).to eq(second[:content])
        expect(observed).to eq(prior) if quoted
        expect(history.messages(history_key).count { |row| row[:role] == :tool }).to eq(2)
      end
    end

    it 'keeps distinct unscoped deltas and quoted user text without creating a human observation' do
      owner = person.except(:principal_id)
      %w[one two].each do |id|
        render(messages: [first], owner: owner, history_mode: 'delta', request_id: id).last.call
      end
      render(messages: [second.merge(quoted: true)], owner: owner, history_mode: 'delta', request_id: 'quote').last.call
      visible = FakeProvider.calls.last.fetch(:messages)
      expect(visible.select { |row| row.role == :user }.map(&:text)).to eq([first[:content], first[:content], second[:content]])
      expect(observed).to be_empty
    end

    %i[full paired result_only].each do |shape|
      it "keeps one previous server result on a #{shape} client return after a failed retry" do
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return('Confirmed result.', 'Interrupted result.')
        render(messages: [first], request_id: 'original', scenario: :server_tool_legion).last.call
        render(messages: [first], request_id: 'original', scenario: :server_tool_legion).last.call(error: Errno::EPIPE.new)
        client = { name: 'fixture_hours', description: 'Read the fixture.', parameters: { type: 'object', properties: {} } }
        call = FakeProvider::Fixtures.tool_call(name: client[:name], args: {}, id: 'hours')
        allow(FakeProvider::Fixtures).to receive(:tool_single_response).and_wrap_original do |original, model|
          original.call(model).with(tool_calls: [call])
        end
        render(messages: [second], request_id: 'new', scenario: :tool_single, tools: [client]).last.call
        action = { role: 'assistant', content: '', tool_calls: [{ id: call.id, name: call.name, arguments: {} }] }
        result = { role: 'tool', tool_call_id: call.id, content: 'Client result.' }
        packet = { full: [second, action, result], paired: [action, result], result_only: [result] }.fetch(shape)
        prior = observed.dup
        render(messages: packet, request_id: 'new', tools: [client], history_mode: 'delta').last.call
        visible = FakeProvider.calls.last.fetch(:messages)
        expect(visible.select { |row| row.role == :tool }.map(&:text)).to eq(['Confirmed result.', 'Client result.'])
        expect(visible.count { |row| row.role == :user && row.text == first[:content] }).to eq(1)
        expect(observed).to eq(prior)
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).twice
      end
    end

    %i[id arguments arguments_only result exact result_only].each do |change|
      it "compares typed client returns against the delivered attempt, change=#{change}" do
        allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return('Original.', 'Failed retry.')
        render(messages: [first], request_id: 'original', scenario: :server_tool_legion).last.call
        render(messages: [first], request_id: 'original', scenario: :server_tool_legion).last.call(error: Errno::EPIPE.new)
        prior = observed.dup
        id = change == :id ? 'different' : 'call_fake_legion'
        value = %i[arguments arguments_only].include?(change) ? 'another' : 'ping'
        content = %i[arguments result].include?(change) ? 'Changed.' : 'Original.'
        action = { role: 'assistant', content: '', tool_calls: [{ id: id, name: 'fake_legion_echo', arguments: { value: value } }] }
        result = { role: 'tool', tool_call_id: id, name: 'fake_legion_echo', content: content }
        packet = change == :result_only ? [result] : [action, result]
        render(messages: packet, history_mode: 'delta', request_id: 'return').last.call
        visible = FakeProvider.calls.last.fetch(:messages)
        calls = visible.flat_map { |row| Array(row.tool_calls) }
        results = visible.select { |row| row.role == :tool }
        if change == :result_only
          expect(calls).to be_empty
        else
          expect(calls.map(&:id)).to eq(results.map(&:tool_call_id))
          expect(calls.last.arguments).to eq(value: value)
        end
        expect(results.map(&:text)).to eq(%i[id arguments arguments_only].include?(change) ? ['Original.', content] : [content])
        expect(observed).to eq(prior)
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).twice
      end
    end

    it 'keeps both identical contacts while excluding repeat deliveries of one submission' do
      system = { role: 'system', content: 'Keep the original instruction.' }
      first_answer, finish = render(messages: [system, first], request_id: 'first-contact')
      finish.call
      render(messages: [system, first], request_id: 'second-contact').last.call
      expect(history.messages(history_key).count { |row| row[:role] == :user }).to eq(2)
      render(messages: [system, first], request_id: 'second-contact').last.call
      retry_rows = FakeProvider.calls.last.fetch(:messages)
      expect(retry_rows.map(&:role)).to eq(%i[system user assistant user])
      expect(retry_rows.drop(1).map(&:text)).to eq([first[:content], first_answer, first[:content]])

      render(messages: [system, second], request_id: 'third-contact').last.call
      visible = FakeProvider.calls.last.fetch(:messages)
      expect(visible.map(&:role)).to eq(%i[system user assistant user assistant user])
      expect(visible.drop(1).map(&:text)).to eq([first[:content], first_answer, first[:content], first_answer, second[:content]])
    end

    it 'preserves a confirmed earlier exchange when the replayed answer repeats' do
      system = { role: 'system', content: 'Keep the original instruction.' }
      earlier, finish = render(messages: [system, first], request_id: 'first-delivery')
      finish.call
      later, finish = render(messages: [system, second], request_id: 'second-delivery')
      finish.call
      expect(earlier).to eq(later)
      current = { role: 'user', content: 'Another question.' }
      render(messages: [system, second, { role: 'assistant', content: later }, current], request_id: 'third-delivery').last.call
      visible = FakeProvider.calls.last.fetch(:messages)
      expect(visible.map(&:role)).to eq(%i[system user assistant user assistant user])
      expect(visible.first.text.scan(system[:content]).size).to eq(1)
      expect(visible.drop(1).map(&:text)).to eq([first[:content], earlier, second[:content], later, current[:content]])
    end
  end

  it 'does not inject a deleted server result through a retained tool summary' do
    history.create_conversation(history_key)
    render(messages: [first], scenario: :server_tool_legion).last.call
    saved = history.read_sticky_state(history_key).fetch(:tool_call_history)
    expect(saved.first[:result_signature]).to match(/\A[0-9a-f]{64}\z/)
    result = history.messages(history_key).find { |row| row[:role] == :tool }
    history.tombstone_item(conversation_id: history_key, item_id: result.fetch(:id))
    render(messages: [second], request_id: 'fresh-turn').last.call
    sent = FakeProvider.calls.last.fetch(:messages)
    expect(sent.map(&:text).join).not_to include('echo:ping', 'Tools used in this conversation')
    expect(sent.reject { |row| row.role == :system }.map(&:role)).to eq([:user])
  end

  it 'omits a duplicate sticky summary after a verified replay while leaving stored summaries intact' do
    history.create_conversation(history_key)
    text, finish = exchange
    finish.call
    saved = history.read_sticky_state(history_key).fetch(:tool_call_history)
    expect(saved.size).to eq(1)
    expect(saved.first).to include(runner: 'lex-fake_FakeRunner', result_signature: match(/\A[0-9a-f]{64}\z/))
    follow_up(text: text)
    verify_replay
    expect(history.read_sticky_state(history_key).fetch(:tool_call_history)).to eq(saved)
  end

  it 'continues a client tool turn after a large delivered server result without sending the original payload twice' do
    output = "#{'界' * 80_000}end-of-original"
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_return(output)
    text, finish = render(messages: [first], scenario: :server_tool_legion)
    finish.call
    expect(text).to include(output)
    supplied = [first, { role: 'assistant', content: text }, second]
    tools = [{ type: 'function', function: { name: 'fixture_probe', parameters: { type: 'object', properties: {} } } }]
    action = FakeProvider::Fixtures.tool_call(name: 'fixture_probe', args: {}, id: 'client-1')
    allow(FakeProvider::Fixtures).to receive(:tool_single_response).and_wrap_original do |original, model|
      original.call(model).with(tool_calls: [action])
    end
    render(messages: supplied, tools: tools, scenario: :tool_single).last.call
    supplied << { role: 'assistant', tool_calls: [{ type: 'function', id: action.id, function: { name: action.name, arguments: '{}' } }] }
    supplied << { role: 'tool', tool_call_id: action.id, content: 'Client result.' }
    render(messages: supplied, tools: tools).last.call
    sent = FakeProvider.calls.last.fetch(:messages).reject { |row| row.role == :system }
    expect(sent.map(&:role)).to eq(%i[user assistant tool assistant user assistant tool])
    expect(sent[2].text).to include('[TRUNCATED:')
    expect(sent.last.text).to eq('Client result.')
    expect(observed).to eq([first[:content], second[:content]])
    expect(history.messages(history_key)[2][:content]).to eq(output)
    expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
  end

  it 'retains exact canonical replay' do
    _, finish = exchange
    finish.call
    follow_up(text: history.messages(history_key).last[:content])
    expect(observed).to eq([first[:content], second[:content]])
    expect(dialogue).to eq([[], displayed_pair])
  end

  it 'keeps the reply separate from another same-name person or project' do
    text, finish = exchange
    finish.call
    follow_up(text: text, owner: person.merge(principal_id: 'another-reader'))
    follow_up(text: text, owner: person.merge(project: 'other-project'))
    expect(observed).to eq([first[:content]])
  end

  it 'requires completion before matching and ignores a late callback after a newer reply' do
    text, finish = exchange
    follow_up(text: text)
    finish.call
    expect(observed).to eq([first[:content]])
    expect(history.replay_state(conversation_id: history_key).entries.none? { |entry| entry[:rendered_signature] }).to be(true)
  end

  %i[first last].each do |position|
    it "ignores a late callback after deletion of the #{position} item" do
      _, finish = exchange
      target = history.messages(history_key).public_send(position)
      history.tombstone_item(conversation_id: history_key, item_id: target[:id])
      finish.call
      expect(history.replay_state(conversation_id: history_key).entries.none? { |entry| entry[:rendered_signature] }).to be(true)
    end
  end

  it 'cannot attach a late completion to a recreated conversation' do
    _, finish = exchange
    history.create_conversation(history_key)
    finish.call
    expect(history.replay_state(conversation_id: history_key).entries).to be_empty
  end
end
