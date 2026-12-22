# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/namespaces/openai/conversations'
require 'legion/llm/api/namespaces/openai/conversations/items'

RSpec.describe '[matrix] authenticated Responses conversation ownership', type: :request do
  include Rack::Test::Methods

  let(:app) do
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      register Sinatra::Namespace
      helpers Legion::LLM::API::Namespaces::Helpers
      register Legion::LLM::API::Namespaces::OpenAI::Conversations
      register Legion::LLM::API::Namespaces::OpenAI::Conversations::Items
      register Legion::LLM::API::Namespaces::OpenAI::Responses
    end
  end

  let(:owner) { authenticated_env(principal: 'human:first') }
  let(:other) { authenticated_env(principal: 'human:second') }

  before do
    MatrixHelper.configure_for_fake!
    Legion::LLM::Inference::Conversation.reset!
    Legion::Settings[:llm][:context_curation][:enabled] = false
    Legion::Settings[:llm][:rag][:enabled] = false
    stub_const('Legion::Identity::Request', Class.new)
    allow(Legion::Identity::Request).to receive(:from_env) { |env| env['legion.principal'] }
  end

  after do
    Legion::LLM::Inference::Conversation.reset!
    MatrixHelper.restore_started_state!
  end

  def authenticated_env(principal:, **)
    caller = { requested_by: { type: :human, identity: 'shared-name', principal_id: principal } }
    { 'CONTENT_TYPE' => 'application/json', 'legion.principal' => double('authenticated request', to_caller_hash: caller) }
  end

  def infer(conversation_id:, input:, credentials:, **)
    FakeProvider.with_scenario(:text) do
      post '/v1/responses', Legion::JSON.dump({ model: MatrixHelper::FAKE_MODEL, input: input, conversation: conversation_id }), credentials
    end
    expect(last_response.status).to eq(200), last_response.body
    FakeProvider.calls.last.fetch(:messages).map(&:text).join("\n")
  end

  it 'preserves public IDs and keeps attach, infer, list and deletion within the verified caller' do
    post '/v1/conversations', Legion::JSON.dump({ metadata: { title: 'first account' } }), owner
    expect(last_response.status).to eq(200)
    id = Legion::JSON.load(last_response.body).fetch(:id)
    path = "/v1/conversations/#{id}/items"
    post path, Legion::JSON.dump({ role: 'user', content: 'owner-specific evidence' }), owner
    expect(last_response.status).to eq(200)
    item = Legion::JSON.load(last_response.body)
    expect(item[:conv_id]).to eq(id)
    expect(infer(conversation_id: id, input: 'Continue the discussion', credentials: owner)).to include('owner-specific evidence')

    get path, {}, other
    expect(last_response.status).to eq(404)
    expect(infer(conversation_id: id, input: 'Separate request', credentials: other)).not_to include('owner-specific evidence')
    get path, {}, other
    expect(last_response.status).to eq(200)
    expect(last_response.body).not_to include('owner-specific evidence')
    delete "#{path}/#{item[:id]}", {}, other
    expect(last_response.status).to eq(404)

    get path, {}, owner
    expect(last_response.status).to eq(200)
    messages = Legion::JSON.load(last_response.body).fetch(:data)
    expect(messages.map { |message| message[:conv_id] }.uniq).to eq([id])
    expect(messages.map { |message| message[:content] }).to include('owner-specific evidence', 'Continue the discussion')
    expect(last_response.body).not_to include('Separate request')
    expect(Legion::LLM::Inference::Conversation.messages(id)).to be_empty
  end
end
