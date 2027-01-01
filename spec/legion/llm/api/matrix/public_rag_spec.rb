# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'

RSpec.describe 'General knowledge on client requests' do
  let(:lookups) { [] }
  let(:legacy) do
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      helpers Legion::Logging::Helper
      register Legion::LLM::API::Native::Helpers
      register Legion::LLM::API::Native::Inference
      register Legion::LLM::API::OpenAI::ChatCompletions
      register Legion::LLM::API::OpenAI::Responses
      register Legion::LLM::API::Anthropic::Messages
    end
  end
  let(:current) do
    Class.new(MatrixHelper.app_class) do
      namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
    end
  end

  before do
    MatrixHelper.configure_for_fake!
    Legion::Settings[:llm][:rag].merge!(enabled: true, conversation_history_enabled: true, exclude_source_agents: [])
    stub_const('Legion::Identity::Request', Class.new)
    allow(Legion::Identity::Request).to receive(:from_env) { |env| env['legion.principal'] }
  end

  after { MatrixHelper.restore_started_state! }

  def retrieve(**options)
    lookups << options
    entries = [
      { content: 'approved shared fact', content_type: 'fact', access_scope: 'global' },
      { content: 'ordinary projected fact', content_type: 'fact' },
      { content: 'private fact', content_type: 'fact', access_scope: 'private' },
      { content: 'team fact', content_type: 'fact', access_scope: 'team' },
      { content: 'earlier exchange', content_type: 'conversation_turn', access_scope: 'global' }
    ]
    { success: true, entries: entries, count: entries.size }
  end

  def request(app:, path:, stream:, actor:, **)
    query = 'Explain the approved deployment policy for the service.'
    content = path == '/v1/responses' ? { input: query, conversation: 'same-id' } : { messages: [{ role: 'user', content: query }], conversation_id: 'same-id' }
    caller = { requested_by: { db_principal_id: 83 }, context: { requesting_principal_id: 83 } }
    data = content.merge(model: MatrixHelper::FAKE_MODEL, caller: caller, stream: stream, max_tokens: 2048)
    identity = double(to_caller_hash: { requested_by: actor })
    response = Rack::MockRequest.new(app).post(path, input: Legion::JSON.dump(data), 'legion.principal' => identity,
                                                  'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json')
    expect(response.status).to eq(200)
    prompt = FakeProvider.calls.last.fetch(:messages).map(&:text).join("\n")
    expect(prompt).to include('approved shared fact', 'ordinary projected fact')
    ['private fact', 'team fact', 'earlier exchange'].each { |marker| expect(prompt).not_to include(marker) }
  end

  %i[runner client].product(%i[legacy current]).each do |backend, tree|
    context "with #{backend} retrieval on #{tree} routes" do
      before do
        if backend == :runner
          runner = double('Knowledge')
          stub_const('Legion::Extensions::Apollo::Runners::Knowledge', runner)
          allow(runner).to receive(:retrieve_relevant) { |**options| retrieve(**options) }
        else
          hide_const('Legion::Extensions::Apollo') if defined?(Legion::Extensions::Apollo)
          stub_const('Legion::Apollo', Module.new)
          allow(Legion::Apollo).to receive(:started?).and_return(true)
          allow(Legion::Apollo).to receive(:retrieve) { |**options| retrieve(**options) }
        end
      end

      %w[/v1/chat/completions /v1/responses /v1/messages /api/llm/inference].product([false, true]).each do |path, stream|
        it "keeps process facts and archives out of #{path}, stream=#{stream}" do
          [{ type: :human, principal_id: '83', identity: 'same-name' }, { type: :external, identity: 'unbound-client' }].each do |actor|
            request(app: tree == :legacy ? legacy : current, path: path, stream: stream, actor: actor)
          end
          expect(lookups.size).to eq(2)
          expect(lookups).to all(include(requesting_principal_id: 0))
          expect(lookups).to all(include(scope: :global)) if backend == :client
          expect(FakeProvider.calls.size).to eq(2)
        end
      end
    end
  end
end
