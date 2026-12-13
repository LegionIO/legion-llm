# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'sinatra/base'
require 'legion/llm/api/shared_helpers'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'
require 'legion/llm/api/anthropic/messages'

RSpec.describe 'legacy API delivery mode compatibility' do
  include Rack::Test::Methods

  let(:app) do
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      helpers Legion::Logging::Helper
      helpers Legion::LLM::API::SharedHelpers
      register Legion::LLM::API::OpenAI::ChatCompletions
      register Legion::LLM::API::OpenAI::Responses
      register Legion::LLM::API::Anthropic::Messages
    end
  end

  let(:pipeline_response) do
    double(
      'Inference::Response',
      routing: { model: 'test-model', provider: 'test' },
      tokens:  { input: 1, output: 1 },
      message: { content: 'ok' },
      tools:   [],
      stop:    { reason: 'end_turn' }
    )
  end

  let(:executor) do
    double('Executor', call: pipeline_response, call_responses: pipeline_response)
  end

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    Legion::Settings[:llm][:default_model] = 'test-model'
    @captured_requests = []
    allow(Legion::LLM::Inference::Executor).to receive(:new) do |request|
      @captured_requests << request
      executor
    end
  end

  def post_json(path, body, headers = {})
    post(path, Legion::JSON.dump(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers))
    expect(last_response.status).to eq(200), last_response.body
  end

  it 'keeps legacy Chat full-history input in replay mode while allowing explicit delta' do
    messages = [
      { role: 'system', content: [{ type: 'text', text: 'Keep this system annotation.' }] },
      { role: 'user', content: 'yes' },
      { role: 'user', content: 'deploy' },
      { role: 'user', content: 'yes' }
    ]

    post_json('/v1/chat/completions', { model: 'test-model', messages: messages })
    replay = @captured_requests.last
    post_json('/v1/chat/completions', { model: 'test-model', messages: messages, history_mode: 'delta' })
    delta = @captured_requests.last

    expect(replay.history_mode).to eq(:replay)
    expect(delta.history_mode).to eq(:delta)
    expect(delta.messages.map(&:role)).to eq(%i[user user user])
    expect(delta.system).to eq('Keep this system annotation.')
    expect(delta.extra).not_to have_key(:history_mode)
  end

  it 'keeps legacy Anthropic full-history input replay by default and validates explicit delta' do
    body = {
      model: 'test-model', max_tokens: 100,
      system: [{ type: 'text', text: 'Keep this annotation.' }],
      messages: [{ role: 'user', content: 'yes' }]
    }

    post_json('/v1/messages', body)
    replay = @captured_requests.last
    post_json('/v1/messages', body.merge(history_mode: 'delta'))
    delta = @captured_requests.last

    expect(replay.history_mode).to eq(:replay)
    expect(delta.history_mode).to eq(:delta)
    expect(delta.system).to eq('Keep this annotation.')
    expect(delta.messages.map(&:role)).to eq([:user])
    expect(delta.extra).not_to have_key(:history_mode)
  end

  it 'uses Responses body conversation or previous_response_id for delta, not headers alone' do
    input = [{ role: 'user', content: 'yes' }]

    post_json('/v1/responses', { model: 'test-model', input: input, conversation: 'conv-1' })
    conversation = @captured_requests.last
    post_json('/v1/responses', { model: 'test-model', input: input, previous_response_id: 'resp-1' })
    previous = @captured_requests.last
    post_json('/v1/responses', { model: 'test-model', input: input }, 'HTTP_X_LEGION_CONVERSATION_ID' => 'header-conv')
    header_only = @captured_requests.last

    expect(conversation.history_mode).to eq(:delta)
    expect(previous.history_mode).to eq(:delta)
    expect(header_only.history_mode).to eq(:replay)
  end
end
