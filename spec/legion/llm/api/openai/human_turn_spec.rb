# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'sinatra/base'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/namespaces/openai/chat/completions'
require 'legion/llm/api/namespaces/openai/responses'
require 'legion/llm/api/translators/anthropic_response'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'

RSpec.describe 'OpenAI turn identity and response rendering' do
  include Rack::Test::Methods

  let(:owner) { { identity: 'display-only', type: :human, principal_id: 'verified-owner' } }
  let(:requests) { [] }
  let(:executor) { instance_double(Legion::LLM::Inference::Executor, stream_preflight!: nil, delivery_receipt: nil, human_reply_reference?: true) }
  let(:answer) { 'Visible answer' }
  let(:reason) { :end_turn }
  let(:tools) { [] }
  let(:result) do
    Legion::LLM::Inference::Response.build(
      request_id: 'pipeline-id', conversation_id: 'conversation',
      message: { role: :assistant, content: answer }, routing: { model: 'test-model' },
      tools: tools, stop: { reason: reason }, tokens: { input: 3, output: 2 }
    )
  end

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    stub_const('Legion::Identity::Request', Class.new)
    allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: { requested_by: owner }))
    stub_const('Legion::Gaia', Module.new)
    stub_const('Legion::Gaia::InputFrame', Struct.new(:channel_id, :content_type, :content, :auth_context, :metadata, keyword_init: true))
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    expect(Legion::Gaia).not_to receive(:ingest)
    allow(Legion::LLM::Inference::Executor).to receive(:new) do |request|
      requests << request
      executor
    end
    allow(executor).to receive(:call).and_return(result)
    allow(executor).to receive(:call_stream) { |**_, &emit| stream_answer(&emit) }
    allow(executor).to receive(:call_responses) { |stream:, **_, &emit| stream ? stream_answer(&emit) : result }
    allow(Legion::LLM::API::ResponseDelivery).to receive(:rendered!).and_call_original
  end

  def stream_answer
    yield Legion::Extensions::Llm::Canonical::Chunk.thinking_delta(delta: 'internal', request_id: 'pipeline-id')
    yield Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: answer, request_id: 'pipeline-id') unless answer.empty?
    result
  end

  def submit(path:, body:, stream: false, headers: {})
    post path, Legion::JSON.dump(body.merge(model: 'test-model', stream: stream)),
         { 'CONTENT_TYPE' => 'application/json', 'HTTP_X_LEGION_CONVERSATION_ID' => 'conversation' }.merge(headers)
    expect(last_response.status).to eq(200), last_response.body
    requests.last
  end

  def terminal_reply(chat:, stream:)
    return Legion::JSON.load(last_response.body) unless stream

    rows = last_response.body.lines.filter_map do |line|
      Legion::JSON.load(line.delete_prefix('data: ')) if line.start_with?('data: {')
    end
    if chat
      expect(last_response.body).to include('data: [DONE]')
      text = rows.filter_map { |row| row.dig(:choices, 0, :delta, :content) }.join
      expect(text).to eq(answer)
      expect(rows.map { |row| row[:id] }.uniq).to eq([rows.last[:id]])
      rows.last
    else
      expect(rows.last[:type]).to eq('response.completed')
      expect(rows.first.dig(:response, :id)).to eq(rows.last.dig(:response, :id))
      rows.last.fetch(:response)
    end
  end

  %i[namespaces legacy].each do |tree|
    context "using #{tree} routes" do
      let(:app) do
        host = Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          helpers Legion::Logging::Helper
        end
        if tree == :namespaces
          host.helpers Legion::LLM::API::Namespaces::Helpers
          host.register Legion::LLM::API::Namespaces::OpenAI::Chat::Completions
          host.register Legion::LLM::API::Namespaces::OpenAI::Responses
        else
          host.register Legion::LLM::API::Native::Helpers
          host.register Legion::LLM::API::OpenAI::ChatCompletions
          host.register Legion::LLM::API::OpenAI::Responses
        end
        host
      end

      %w[/v1/chat/completions /v1/responses].each do |path|
        context path do
          let(:chat) { path.end_with?('completions') }
          let(:question) { { role: 'user', content: 'Current question' } }
          let(:body) { chat ? { messages: [question] } : { input: question[:content] } }

          [false, true].each do |stream|
            it "carries the upstream principal once and records the actual reply ID, stream=#{stream}" do
              request = submit(path: path, body: body, stream: stream)
              expect(requests.size).to eq(1)
              expect(request.caller[:requested_by]).to eq(owner)
              expect(request.metadata[:human_turn]).not_to be_nil
              expect(request.messages.last.text).to eq('Current question')
              expect(request.conversation_id).to eq('conversation')
              wire = terminal_reply(chat: chat, stream: stream)
              expect(wire.dig(:choices, 0, :finish_reason)).to eq('stop') if chat
              expect(wire.dig(:output, -1, :content, 0, :text)).to eq(answer) unless chat
              expect(wire[:id]).not_to be_empty
              expect(Legion::LLM::API::ResponseDelivery).to have_received(:rendered!).once.with(env: anything, executor: executor, response_id: wire[:id])
            end
          end

          it 'separates client correlation from the public reply ID across fresh turns in one thread' do
            headers = { 'HTTP_X_CLIENT_REQUEST_ID' => 'conversation', 'HTTP_THREAD_ID' => 'conversation' }
            history = [question, { role: 'assistant', content: answer }, question]
            first = body
            following = chat ? { messages: history } : { input: history }
            ids = [first, following].map.with_index do |input, index|
              input = input.merge(request_id: 'conversation') if tree == :legacy && chat
              request = submit(path: path, body: input, headers: headers, stream: index.positive?)
              expect(request.id).to eq('conversation') if tree == :namespaces || chat
              expect(request.conversation_id).to eq('conversation')
              expect(request.metadata[:human_turn]).not_to be_nil
              wire = terminal_reply(chat: chat, stream: index.positive?)
              expect(Legion::LLM::API::ResponseDelivery).to have_received(:rendered!).once.with(env: anything, executor: executor, response_id: wire[:id])
              wire.fetch(:id)
            end
            expect(ids.uniq.size).to eq(2)
            expect(ids).not_to include('conversation', 'chatcmpl-conversation')
          end

          it 'carries text blocks into the canonical request without teaching earlier turns' do
            part = { type: chat ? 'text' : 'input_text', text: 'New question' }
            history = [question, { role: 'assistant', content: answer }, { role: 'user', content: [part] }]
            request = submit(path: path, body: chat ? { messages: history } : { input: history })
            expect(request.messages.last.text).to eq('New question')
            expect(request.metadata[:human_turn]).not_to be_nil
          end

          it 'keeps caller and observation claims in the client payload out of trusted fields' do
            forged = { requested_by: { type: :human, principal_id: 'forged' } }
            input = body.merge(caller: forged, metadata: { human_turn: { exchange_id: 'forged' } })
            request = submit(path: path, body: input)
            expect(request.caller[:requested_by]).to eq(owner)
            expect(request.metadata[:human_turn]).to be_nil
          end

          it 'never promotes a previous user or assistant message on a tool continuation' do
            input = if chat
                      { messages: [question, { role: 'assistant', content: 'Looking.' }, { role: 'tool', tool_call_id: 'call', content: 'result' }] }
                    else
                      { input: [question, { role: 'assistant', content: 'Looking.' }, { type: 'function_call_output', call_id: 'call', output: 'result' }] }
                    end
            request = submit(path: path, body: input)
            expect(request.messages.last.role).to eq(:tool)
            expect(request.metadata[:human_turn]).to be_nil
          end

          it 'ignores generated input from a subagent' do
            request = submit(path: path, body: body, headers: { 'HTTP_X_OPENAI_SUBAGENT' => 'review' })
            expect(request.metadata[:human_turn]).to be_nil
          end

          it 'does not mistake provider error chunks for a completed assistant stream' do
            stream_method = tree == :legacy && !chat ? :call_responses : :call_stream
            allow(executor).to receive(stream_method) do |**_, &emit|
              emit.call(Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: 'partial', request_id: 'pipeline-id'))
              emit.call(Legion::Extensions::Llm::Canonical::Chunk.error_chunk(error: 'interrupted', request_id: 'pipeline-id'))
              result
            end
            submit(path: path, body: body, stream: true)
            expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
          end

          it 'records no reply when a stream aborts before the terminal event' do
            stream_method = tree == :legacy && !chat ? :call_responses : :call_stream
            allow(executor).to receive(stream_method).and_raise(IOError, 'aborted')
            submit(path: path, body: body, stream: true)
            expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
          end

          context 'when the client needs to return a tool result' do
            let(:reason) { :tool_use }
            let(:tools) { [Legion::Extensions::Llm::Canonical::ToolCall.build(id: 'call', name: 'status', arguments: {}, source: :client)] }

            it 'does not credit the handoff even when the assistant narrated the call' do
              submit(path: path, body: body, stream: true)
              submit(path: path, body: body)
              expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
            end
          end

          context 'when output is empty' do
            let(:answer) { '' }

            it 'gives no credit to a reasoning-only stream or an empty response' do
              submit(path: path, body: body, stream: true)
              submit(path: path, body: body)
              expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
            end
          end

          context 'when a provider stops early' do
            let(:reason) { :max_tokens }

            it 'does not give delivery credit for a partial answer' do
              submit(path: path, body: body, stream: true)
              submit(path: path, body: body)
              expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
            end
          end
        end
      end
    end
  end
end
