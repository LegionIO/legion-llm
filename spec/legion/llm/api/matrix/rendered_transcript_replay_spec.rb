# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'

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

  def render(messages:, owner: person, scenario: :text, in_reply_to: nil, request_id: nil, **)
    caller = double('verified request', to_caller_hash: { requested_by: owner })
    allow(Legion::Identity::Request).to receive(:from_env).and_return(caller)
    payload = { model: MatrixHelper::FAKE_MODEL, messages: messages, conversation_id: thread_id, history_mode: 'replay', stream: stream }
    payload[:max_tokens] = 128 if path == '/v1/messages'
    payload.merge!(in_reply_to: in_reply_to, request_id: request_id).compact!
    callbacks = []
    env = Rack::MockRequest.env_for(
      path, method: 'POST', input: Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json',
      'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json', 'rack.response_finished' => callbacks
    )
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
        MatrixHelper.parse_sse(bytes).each do |event, payload|
          case event
          when 'content_block_start' then blocks[payload[:index]] = payload.fetch(:content_block).dup
          when 'content_block_delta'
            blocks.fetch(payload[:index])[:text] += payload.dig(:delta, :text) if payload.dig(:delta, :type) == 'text_delta'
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
          expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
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
        2.times { follow_up(text: text) }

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
