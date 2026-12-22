# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'

RSpec.describe 'Reply IDs with optional human observation' do
  let(:client_id) { 'client123' }

  before do
    MatrixHelper.configure_for_fake!
    stub_const('Legion::Identity::Request', Class.new)
    caller_data = { requested_by: { type: :human, principal_id: 'owner', identity: 'display' } }
    allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: caller_data))
  end

  after { MatrixHelper.restore_started_state! }

  def observe_as(state:, **)
    Legion::Settings[:llm][:gaia][:advisory_enabled] = state != :disabled
    return hide_const('Legion::Gaia') if state == :absent

    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(state != :inactive)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:observe_turn) do
      raise IOError, 'offline' if state == :unavailable

      { observed: state != :rejected, context_key: 'global' }
    end
  end

  def wire_reference(path:, stream:, **)
    options = path == '/v1/responses' ? { input: 'Choose.' } : { messages: [{ role: 'user', content: 'Choose.' }] }
    body = options.merge(request_id: client_id, conversation_id: SecureRandom.uuid, model: MatrixHelper::FAKE_MODEL, stream: stream, max_tokens: 128)
    response = Rack::MockRequest.new(app).post(
      path, input: Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json', 'HTTP_X_CLIENT_REQUEST_ID' => client_id,
      'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
    )
    expect(response.status).to eq(200)
    events = stream ? MatrixHelper.parse_sse(response.body).filter_map(&:last) : [Legion::JSON.load(response.body)]
    ids = events.filter_map do |record|
      record.dig(:response, :id) || record.dig(:message, :id) || record.dig(:data, :request_id) || record[:id] || record[:request_id]
    end
    expect(ids.uniq.size).to eq(1)
    ids.first
  end

  %i[namespaces legacy].each do |tree|
    context "with #{tree} routes" do
      let(:app) do
        if tree == :namespaces
          Class.new(MatrixHelper.app_class) do
            namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
          end
        else
          Class.new(Sinatra::Base) do
            set :host_authorization, permitted: :any
            helpers Legion::Logging::Helper
            register Legion::LLM::API::Native::Helpers
            register Legion::LLM::API::Native::Inference
            register Legion::LLM::API::Anthropic::Messages
            register Legion::LLM::API::OpenAI::Responses
            register Legion::LLM::API::OpenAI::ChatCompletions
          end
        end
      end

      %i[absent inactive disabled rejected unavailable active].product([false, true]).each do |state, stream|
        it "retains the standard IDs except for admitted human replies, state=#{state}, stream=#{stream}" do
          observe_as(state: state)
          chat = wire_reference(path: '/v1/chat/completions', stream: stream)
          responses = wire_reference(path: '/v1/responses', stream: stream)
          messages = wire_reference(path: '/v1/messages', stream: stream)
          expect(wire_reference(path: '/api/llm/inference', stream: stream)).to eq(client_id)
          if state == :active
            expect(chat).not_to eq("chatcmpl-#{client_id}")
            expect(messages).to start_with('msg_')
          else
            expect(chat).to eq("chatcmpl-#{client_id}")
            expect(messages).to eq(client_id)
          end
          if state == :active || tree == :legacy
            expect(responses).to start_with('resp_')
          else
            expect(responses).to eq(client_id)
          end
          expect(FakeProvider.calls.size).to eq(4)
        end
      end
    end
  end
end
