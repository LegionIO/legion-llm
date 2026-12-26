# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/translators/openai_response'
require 'legion/llm/api/openai/chat_completions'

RSpec.describe '[matrix] Chat instruction roles', type: :request do
  include Rack::Test::Methods

  let(:legacy_app) do
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      helpers Legion::Logging::Helper
      register Legion::LLM::API::Native::Helpers
      register Legion::LLM::API::OpenAI::ChatCompletions
    end
  end
  let(:user) { { role: 'user', content: 'Choose.' } }
  let(:developer) { { role: 'developer', content: 'Keep it short.' } }

  before do
    MatrixHelper.configure_for_fake!
    Legion::Settings[:llm][:system_baseline] = nil
    owner = { requested_by: { type: :human, principal_id: 'reader', identity: 'reader' } }
    stub_const('Legion::Identity::Request', Class.new)
    allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: owner))
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: false)
  end

  after { MatrixHelper.restore_started_state! }

  def submit(messages:, stream:, **)
    body = { messages: messages, model: MatrixHelper::FAKE_MODEL, request_id: SecureRandom.uuid, stream: stream }
    post '/v1/chat/completions', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
  end

  %i[namespaces legacy].each do |tree|
    context "with #{tree} routes" do
      let(:app) { tree == :namespaces ? MatrixHelper.app_class : legacy_app }

      [false, true].each do |stream|
        it "preserves all instructions and the dialogue in order with stream=#{stream}" do
          blocks = [{ type: 'text', text: 'Rule B.', cache_control: { type: 'ephemeral' } }, { type: 'text', text: 'Rule C.' }]
          function = { name: 'lookup', arguments: '{"value":"sample"}' }
          messages = [
            { role: 'system', content: 'Rule A.' }, { role: 'developer', content: blocks },
            { role: 'user', content: 'Look it up.' },
            { role: 'assistant', content: 'Looking.', tool_calls: [{ type: 'function', id: 'call-1', function: function }] },
            { role: 'tool', tool_call_id: 'call-1', content: 'Result.' },
            { role: 'system', content: 'Rule D.' }, developer, user
          ]
          submit(messages: messages, stream: stream)
          expect(last_response.status).to eq(200)
          expect(FakeProvider.calls.size).to eq(1)
          sent = FakeProvider.calls.first.fetch(:messages)
          expect(sent.map(&:role)).to eq(%i[system user assistant tool user])
          expect(sent.map(&:text)).to eq(["Rule A.\n\nRule B.\n\nRule C.\n\nRule D.\n\nKeep it short.", 'Look it up.', 'Looking.', 'Result.', 'Choose.'])
          expect(sent[2].tool_calls.first.id).to eq('call-1')
          expect(sent[3].tool_call_id).to eq('call-1')
          expect(Legion::Gaia).to have_received(:observe_turn).once.with(hash_including(content: 'Choose.'))
        end

        it "does not admit a previous user message after a trailing developer instruction with stream=#{stream}" do
          submit(messages: [user, developer], stream: stream)
          expect(last_response.status).to eq(200)
          expect(FakeProvider.calls.first.fetch(:messages).map(&:text)).to eq(['Keep it short.', 'Choose.'])
          expect(Legion::Gaia).not_to have_received(:observe_turn)
        end

        it "rejects an unknown role before observation or dispatch with stream=#{stream}" do
          submit(messages: [{ role: 'editor', content: 'Unknown.' }, user], stream: stream)
          expect(last_response.status).to eq(400)
          expect(Legion::JSON.load(last_response.body).dig(:error, :type)).to eq('invalid_request_error')
          expect(Legion::Gaia).not_to have_received(:observe_turn)
          expect(FakeProvider.calls).to be_empty
        end
      end
    end
  end
end
