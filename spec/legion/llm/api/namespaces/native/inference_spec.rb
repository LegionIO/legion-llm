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
      id:              'resp_native',
      message:         { role: :assistant, content: 'Hello, world!' },
      routing:         { model: 'llama3.2', provider: 'ollama', instance: 'local', tier: 'local' },
      tokens:          { input: 15, output: 25 },
      tools:           [],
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
           Legion::JSON.dump(valid_body.merge(request_id: 'turn-1')),
           'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(200)
      result = Legion::JSON.load(last_response.body)
      expect(result[:data]).to include(request_id: 'turn-1', response_id: 'resp_native')
      expect(result[:data][:content]).to eq('Hello, world!')
      expect(result[:data][:model]).to eq('llama3.2')
    end

    context 'when the host has GAIA enabled' do
      let(:captured) { [] }
      let(:owner) { { identity: 'reader', type: :human, principal_id: 'verified' } }

      before do
        stub_const('Legion::Gaia', Module.new)
        allow(Legion::Gaia).to receive(:started?).and_return(true)
        expect(Legion::Gaia).not_to receive(:ingest)
        stub_const('Legion::Identity::Request', Class.new)
        allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: { requested_by: owner }))
        allow(Legion::LLM::Inference::Executor).to receive(:new) do |request|
          captured << request
          mock_executor
        end
      end

      it 'passes only the server identity and current human turn to the executor' do
        body = valid_body.merge(request_id: 'turn', conversation_id: 'thread', in_reply_to: 'response',
                                caller: { requested_by: { principal_id: 'forged' } })
        post '/api/llm/inference', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(200)
        expect(captured.length).to eq(1)
        expect(captured.first.caller[:requested_by]).to eq(owner)
        expect(captured.first.id).to eq('turn')
        expect(captured.first.conversation_id).to eq('thread')
        expect(captured.first.metadata).to have_key(:human_turn)
        expect(captured.first.extra).not_to have_key(:human_turn)
      end

      it 'does not accept a human principal supplied only in the JSON body' do
        allow(Legion::Identity::Request).to receive(:from_env).and_return(nil)
        body = valid_body.merge(caller: { requested_by: { type: 'human', principal_id: 'forged' } })
        post '/api/llm/inference', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(200)
        expect(captured.first.caller.dig(:requested_by, :principal_id)).not_to eq('forged')
      end

      it 'does not let generated CLI work forge a human turn through caller or body metadata' do
        body = valid_body.merge(caller:   { source: 'internal', client: 'legion-chat' },
                                metadata: { human_turn: { source_type: 'human_direct' } })
        post '/api/llm/inference', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(200)
        expect(captured.first.metadata).not_to have_key(:human_turn)
      end

      it 'does not replay the last user message when the CLI returns tool results' do
        messages = [
          { role: 'user', content: 'Check the status' },
          { role: 'assistant', content: '', tool_calls: [{ id: 'tool-1', name: 'status', arguments: {} }] },
          { role: 'tool', tool_call_id: 'tool-1', content: 'ready' }
        ]
        post '/api/llm/inference', Legion::JSON.dump({ messages: messages }), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(200)
        expect(captured.first.metadata).not_to have_key(:human_turn)
      end
    end

    it 'offers the serialized response ID to the delivery observer exactly once' do
      expect(Legion::LLM::API::ResponseDelivery).to receive(:rendered!).once.with(
        env: kind_of(Hash), executor: mock_executor, response_id: 'resp_native'
      )
      post '/api/llm/inference', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
      expect(Legion::JSON.load(last_response.body).dig(:data, :response_id)).to eq('resp_native')
    end

    it 'does not claim delivery for incomplete, empty or tool-only replies' do
      expect(Legion::LLM::API::ResponseDelivery).not_to receive(:rendered!)
      [nil, :error, :content_filter, :max_tokens, :tool_use].each do |reason|
        allow(mock_pipeline_response).to receive(:stop).and_return({ reason: reason })
        post '/api/llm/inference', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
        expect(last_response.status).to eq(200)
      end
      allow(mock_pipeline_response).to receive(:stop).and_return({ reason: :end_turn })
      allow(mock_pipeline_response).to receive(:message).and_return({ content: '    ' })
      post '/api/llm/inference', Legion::JSON.dump(valid_body), 'CONTENT_TYPE' => 'application/json'
      expect(last_response.status).to eq(200)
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

    it 'withholds delivery for a stream ending without a canonical terminal chunk' do
      expect(mock_executor).to receive(:stream_preflight!).once
      allow(mock_executor).to receive(:tool_event_handler=)
      allow(mock_executor).to receive(:call_stream) do |&block|
        block.call(Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: 'partial', request_id: 'incomplete'))
        mock_pipeline_response
      end
      expect(Legion::LLM::API::ResponseDelivery).not_to receive(:rendered!)
      post '/api/llm/inference',
           Legion::JSON.dump(valid_body.merge(stream: true)),
           'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'text/event-stream'
      expect(last_response.status).to eq(200)
      expect(last_response.body).to include('partial')
    end

    [false, true].each do |include_thinking|
      it "renders canonical text without leaking thinking, include_thinking=#{include_thinking}" do
        expect(mock_executor).to receive(:stream_preflight!).once
        expect(Legion::LLM::API::ResponseDelivery).to receive(:rendered!).once.with(
          env: kind_of(Hash), executor: mock_executor, response_id: 'resp_native'
        )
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
        expect(events.find { |name, _payload| name == 'done' }.last).to include(content: text, response_id: 'resp_native')
        expect(events.map(&:first)).not_to include('error')
        expect(last_response.body).not_to include('Canonical::Chunk')
        expect(last_response.body).not_to include('Private reasoning.') unless include_thinking
      end
    end
  end
end
