# frozen_string_literal: true

require_relative 'matrix_helper'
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
    allow(Legion::Gaia).to receive(:observe_turn) do |**turn|
      observed << turn.fetch(:content)
      { observed: true, context_key: 'global' }
    end
    expect(Legion::Gaia).not_to receive(:record_response_applied)
  end

  after do
    Thread.current[:fake_server_tool_round] = 0
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def render(messages:, owner: person, scenario: :text, **)
    caller = double('verified request', to_caller_hash: { requested_by: owner })
    allow(Legion::Identity::Request).to receive(:from_env).and_return(caller)
    payload = { model: MatrixHelper::FAKE_MODEL, messages: messages, conversation_id: thread_id, history_mode: 'replay', stream: stream }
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
        expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
        expect(history.messages(history_key).map { |item| item[:content] }).not_to include(text)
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
