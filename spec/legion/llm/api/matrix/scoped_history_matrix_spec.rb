# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/openai/responses'
require 'legion/llm/api/namespaces/openai/conversations'
require 'legion/llm/api/namespaces/openai/conversations/items'

RSpec.describe '[matrix] authenticated Responses conversation ownership', type: :request do
  include Rack::Test::Methods

  let(:surface) { Legion::LLM::API::Namespaces::OpenAI::Responses }

  let(:app) do
    routes = surface
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      register Sinatra::Namespace
      helpers Legion::LLM::API::Namespaces::Helpers
      register Legion::LLM::API::Namespaces::OpenAI::Conversations
      register Legion::LLM::API::Namespaces::OpenAI::Conversations::Items
      register routes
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

  def authenticated_env(principal:, **scope)
    caller = { requested_by: { type: :human, identity: 'shared-name', principal_id: principal, **scope } }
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

  def open_conversation
    post '/v1/conversations', Legion::JSON.dump({ model: MatrixHelper::FAKE_MODEL, metadata: { title: 'review' } }), owner
    expect(last_response.status).to eq(200)
    Legion::JSON.load(last_response.body).fetch(:id)
  end

  def add_item(id:, text:, **)
    post "/v1/conversations/#{id}/items", Legion::JSON.dump({ role: 'user', content: text }), owner
    expect(last_response.status).to eq(200)
    Legion::JSON.load(last_response.body)
  end

  it 'updates the title independently of model selection and deletion' do
    id = open_conversation
    path = "/v1/conversations/#{id}"
    post path, Legion::JSON.dump({ metadata: { title: '__deleted__' } }), owner
    expect(last_response.status).to eq(200)
    get path, {}, owner
    expect(Legion::JSON.load(last_response.body)).to include(title: '__deleted__', model: MatrixHelper::FAKE_MODEL)
    post path, Legion::JSON.dump({ model: 'updated' }), owner
    get path, {}, owner
    expect(Legion::JSON.load(last_response.body)).to include(title: '__deleted__', model: 'updated')
  end

  [false, true].each do |stream|
    it "keeps the replay journal but removes the deleted item from public and provider history (stream=#{stream})" do
      id = open_conversation
      path = "/v1/conversations/#{id}"
      item = add_item(id: id, text: 'removed note')
      kept = add_item(id: id, text: 'kept note')
      item_path = "#{path}/items/#{item.fetch(:id)}"
      2.times do
        delete item_path, {}, owner
        expect(last_response.status).to eq(200)
      end
      get item_path, {}, owner
      expect(last_response.status).to eq(404)
      get path, {}, owner
      expect(Legion::JSON.load(last_response.body).fetch(:message_count)).to eq(1)
      get "#{path}/items", {}, owner
      expect(Legion::JSON.load(last_response.body).fetch(:data).map { |row| row[:id] }).to eq([kept[:id]])

      history = Legion::LLM::Inference::Conversation
      key = history.history_key(conversation_id: id, requested_by: owner['legion.principal'].to_caller_hash.fetch(:requested_by))
      history.append(key, role: Legion::LLM::Inference::Conversation::CURATED_ROLE, content: 'stale projection', source_id: item[:id])
      history.with_history_snapshot(conversation_id: key, visible_only: true) do |snapshot|
        expect(snapshot.raw_messages).not_to include(include(source_id: item[:id]))
      end
      expect(history.read_snapshot(conversation_id: key).messages.first).to include(id: item[:id], __deleted__: true)
      expect(history.read_snapshot(conversation_id: key, visible_only: true).messages.map { |row| row[:id] }).to eq([kept[:id]])

      body = { model: MatrixHelper::FAKE_MODEL, conversation: id, stream: stream }
      expect do
        post '/v1/responses', Legion::JSON.dump(body.merge(input: [{ type: 'item_reference', id: item[:id] }])), owner
      end.not_to(change { FakeProvider.calls.size })
      expect(last_response.status).to eq(404)

      FakeProvider.with_scenario(:text) do
        post '/v1/responses', Legion::JSON.dump(body.merge(input: 'Continue')), owner
      end
      expect(last_response.status).to eq(200)
      text = FakeProvider.calls.last.fetch(:messages).map(&:text).join("\n")
      expect(text).to include('kept note', 'Continue')
      expect(text).not_to include('removed note')
    end

    it "closes the scoped conversation to every entry point without blocking other owners (stream=#{stream})" do
      id = open_conversation
      path = "/v1/conversations/#{id}"
      item = add_item(id: id, text: 'removed conversation')
      item_path = "#{path}/items/#{item[:id]}"
      2.times do
        delete path, {}, owner
        expect(last_response.status).to eq(200)
      end

      [path, "#{path}/items", item_path].each do |endpoint|
        get endpoint, {}, owner
        expect(last_response.status).to eq(404)
      end
      post path, Legion::JSON.dump({ metadata: { title: 'restore' } }), owner
      expect(last_response.status).to eq(404)
      post "#{path}/items", Legion::JSON.dump({ role: 'user', content: 'late append' }), owner
      expect(last_response.status).to eq(404)
      expect do
        post '/v1/responses', Legion::JSON.dump({ input: 'Continue', model: MatrixHelper::FAKE_MODEL, conversation: id, stream: stream }), owner
      end.not_to(change { FakeProvider.calls.size })
      expect(last_response.status).to eq(404)
      expect(infer(conversation_id: id, input: 'Independent turn', credentials: other)).not_to include('removed conversation')
      get path, {}, owner
      expect(last_response.status).to eq(404)
    end
  end

  it 'keeps the same principal independent across authorized tenant and project contexts' do
    id = open_conversation
    add_item(id: id, text: 'owner only')
    path = "/v1/conversations/#{id}"
    [{ tenant_id: 'other-tenant' }, { project: 'other-project' }].each do |scope|
      client = authenticated_env(principal: 'human:first', **scope)
      delete path, {}, client
      expect(last_response.status).to eq(404)
      expect(infer(conversation_id: id, input: 'New turn', credentials: client)).not_to include('owner only')
      delete path, {}, client
      expect(last_response.status).to eq(200)
      get path, {}, owner
      expect(last_response.status).to eq(200)
    end
  end

  context 'with the compatibility Responses surface' do
    let(:surface) { Legion::LLM::API::OpenAI::Responses }

    it 'rejects deleted header-bound conversations before any client output' do
      id = open_conversation
      delete "/v1/conversations/#{id}", {}, owner
      expect(last_response.status).to eq(200)
      client = owner.merge('HTTP_THREAD_ID' => id)
      ['/v1/responses', '/api/llm/inference/v1/responses'].product([false, true]).each do |url, stream|
        expect do
          post url, Legion::JSON.dump({ model: MatrixHelper::FAKE_MODEL, input: 'Continue', stream: stream }), client
        end.not_to(change { FakeProvider.calls.size })
        expect(last_response.status).to eq(404)
      end
    end
  end
end
