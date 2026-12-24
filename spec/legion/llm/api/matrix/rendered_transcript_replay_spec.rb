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

  def render(messages:, owner: person, scenario: :text, in_reply_to: nil, request_id: nil, tools: nil, **)
    caller = double('verified request', to_caller_hash: { requested_by: owner })
    allow(Legion::Identity::Request).to receive(:from_env).and_return(caller)
    payload = { model: MatrixHelper::FAKE_MODEL, messages: messages, conversation_id: thread_id, history_mode: 'replay', stream: stream }
    payload[:tools] = tools if tools
    payload[:max_tokens] = 128 if path == '/v1/messages'
    if path == '/v1/responses'
      payload[:input] = payload.delete(:messages)
      payload.delete(:conversation_id)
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
      reply_ids << if stream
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

  it 'accepts text blocks only when their canonical text exactly reproduces the transcript' do
    text, finish = exchange
    finish.call
    blocks = [text[0...10], text[10..]].map { |part| { type: 'text', text: part } }
    follow_up(text: blocks)
    expect(observed).to eq([first[:content], second[:content]])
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
