# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'sinatra/base'
require 'sinatra/namespace'

RSpec.describe 'Legion::LLM::API::Namespaces::Native::Inference' do
  include Rack::Test::Methods

  before do
    require 'legion/llm/api/shared_helpers'
    require 'legion/llm/api/namespaces/helpers'
    require 'legion/llm/api/translators/openai_response'
    require 'legion/llm/api/namespaces/native/inference'
  end

  let(:app) do
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      register Sinatra::Namespace
      helpers Legion::LLM::API::Namespaces::Helpers

      namespace '/api/llm/inference' do
        register Legion::LLM::API::Namespaces::Native::Inference
      end
    end
  end

  let(:mock_pipeline_response) do
    double(
      'Inference::Response',
      message:         { content: 'Hello, world!' },
      routing:         { model: 'llama3.2', provider: 'ollama', instance: 'local', tier: 'local' },
      tokens:          { input: 15, output: 25 },
      stop:            double('Stop', dig: 'end_turn'),
      conversation_id: 'conv-abc',
      enrichments:     nil,
      timeline:        [],
      thinking:        nil,
      timestamps:      {}
    )
  end

  let(:mock_executor) do
    instance_double(Legion::LLM::Inference::Executor, call: mock_pipeline_response)
  end

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM::Inference::Executor).to receive(:new).and_return(mock_executor)
    allow(Legion::LLM::API::Translators::OpenAIResponse).to receive(:build_tool_calls).and_return([])
  end

  describe 'POST /api/llm/inference' do
    let(:valid_body) do
      {
        messages: [{ role: 'user', content: 'Hello' }]
      }
    end

    it 'returns 200 with response payload' do
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(200)
      result = Legion::JSON.load(last_response.body)
      expect(result[:data][:content]).to eq('Hello, world!')
      expect(result[:data][:model]).to eq('llama3.2')
    end
    it 'defaults native delivery to replay and preserves every supplied message' do
      captured_request = nil
      allow(Legion::LLM::Inference::Request).to receive(:build).and_wrap_original do |original, **kwargs|
        captured_request = original.call(**kwargs)
      end
      messages = [
        { role: 'system', content: [{ type: 'text', text: 'Keep this annotation.' }] },
        { role: 'user', content: 'yes' },
        { role: 'user', content: 'deploy' },
        { role: 'user', content: 'yes' }
      ]

      post '/api/llm/inference',
           Legion::JSON.dump(messages: messages),
           'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(200)
      expect(captured_request.history_mode).to eq(:replay)
      expect(captured_request.messages.map(&:role)).to eq(%i[system user user user])
      expect(captured_request.messages.first.content.first.text).to eq('Keep this annotation.')
    end

    it 'carries explicit native delta mode without putting it in provider extras' do
      captured_request = nil
      allow(Legion::LLM::Inference::Request).to receive(:build).and_wrap_original do |original, **kwargs|
        captured_request = original.call(**kwargs)
      end

      post '/api/llm/inference',
           Legion::JSON.dump(messages: [{ role: 'user', content: 'yes' }], history_mode: 'delta'),
           'CONTENT_TYPE' => 'application/json'

      expect(last_response.status).to eq(200)
      expect(captured_request.history_mode).to eq(:delta)
      expect(captured_request.extra).not_to have_key(:history_mode)
    end

    it 'returns 400 when messages is missing' do
      post '/api/llm/inference',
           Legion::JSON.dump({ model: 'llama3.2' }),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(400)
      result = Legion::JSON.load(last_response.body)
      expect(result[:error][:code]).to eq('missing_fields')
    end

    it 'returns 400 when messages is not an array' do
      post '/api/llm/inference',
           Legion::JSON.dump({ messages: 'not an array' }),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(400)
      result = Legion::JSON.load(last_response.body)
      expect(result[:error][:code]).to eq('invalid_messages')
    end

    it 'passes tools through to the pipeline' do
      body_with_tools = {
        messages: [{ role: 'user', content: 'Hello' }],
        tools:    [{ name: 'get_weather', description: 'Get weather', parameters: { type: 'object' } }]
      }
      expect(Legion::LLM::Inference::Executor).to receive(:new).with(
        an_object_satisfying { |req| req.tools.size == 1 }
      ).and_return(mock_executor)
      post '/api/llm/inference',
           Legion::JSON.dump(body_with_tools),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(200)
    end

    it 'includes token counts in response' do
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body),
           'CONTENT_TYPE' => 'application/json'
      result = Legion::JSON.load(last_response.body)
      expect(result[:data][:input_tokens]).to eq(15)
      expect(result[:data][:output_tokens]).to eq(25)
    end

    it 'includes conversation_id in response' do
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body),
           'CONTENT_TYPE' => 'application/json'
      result = Legion::JSON.load(last_response.body)
      expect(result[:data][:conversation_id]).to eq('conv-abc')
    end

    it 'returns 503 when LLM not started' do
      allow(Legion::LLM).to receive(:started?).and_return(false)
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(503)
    end

    it 'returns 401 on AuthError' do
      allow(mock_executor).to receive(:call).and_raise(Legion::LLM::AuthError, 'invalid credentials')
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(401)
      result = Legion::JSON.load(last_response.body)
      expect(result[:error][:code]).to eq('auth_error')
    end

    it 'returns 429 on RateLimitError' do
      allow(mock_executor).to receive(:call).and_raise(Legion::LLM::RateLimitError, 'rate limited')
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(429)
      result = Legion::JSON.load(last_response.body)
      expect(result[:error][:code]).to eq('rate_limit')
    end

    it 'returns 413 on TokenBudgetExceeded' do
      allow(mock_executor).to receive(:call).and_raise(Legion::LLM::TokenBudgetExceeded, 'budget exceeded')
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(413)
    end

    it 'returns 502 on ProviderDown' do
      allow(mock_executor).to receive(:call).and_raise(Legion::LLM::ProviderDown, 'provider down')
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(502)
    end

    [false, true].each do |include_thinking|
      it "renders canonical text without leaking thinking, include_thinking=#{include_thinking}" do
        canonical = Legion::Extensions::Llm::Canonical
        allow(mock_executor).to receive(:tool_event_handler=)
        allow(mock_executor).to receive(:call_stream) do |&block|
          block.call(canonical::Chunk.thinking_delta(delta: 'Private reasoning.', request_id: 'native-stream'))
          block.call(canonical::Chunk.text_delta(delta: 'Hello, ', request_id: 'native-stream'))
          block.call(canonical::Chunk.text_delta(delta: 'world!', request_id: 'native-stream'))
          block.call(canonical::Chunk.done(request_id: 'native-stream', stop_reason: :end_turn))
          mock_pipeline_response
        end

        post '/api/llm/inference',
             Legion::JSON.dump(valid_body.merge(stream: true, include_thinking: include_thinking)),
             'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'text/event-stream'

        expect(last_response.status).to eq(200)
        events = last_response.body.split("\n\n").filter_map do |frame|
          data = frame.lines.find { |line| line.start_with?('data: ') }
          next unless data

          [frame.lines.first.delete_prefix('event: ').strip, Legion::JSON.load(data.delete_prefix('data: '))]
        end
        text = events.filter_map { |name, payload| payload[:delta] if name == 'text-delta' }.join
        thoughts = events.filter_map { |name, payload| payload[:delta] if name == 'thinking-delta' }.join
        expect(text).to eq('Hello, world!')
        expect(thoughts).to eq(include_thinking ? 'Private reasoning.' : '')
        expect(events.find { |name, _payload| name == 'done' }.last[:content]).to eq(text)
        expect(events.map(&:first)).not_to include('error')
        expect(last_response.body).not_to include('Canonical::Chunk')
        expect(last_response.body).not_to include('Private reasoning.') unless include_thinking
      end
    end
  end
end
