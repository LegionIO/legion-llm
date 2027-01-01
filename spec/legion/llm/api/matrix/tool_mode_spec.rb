# frozen_string_literal: true

require_relative 'matrix_helper'
require_relative '../../../../support/tool_registry'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'
require 'legion/llm/helper'

RSpec.describe 'Tool choices before routing and at provider dispatch', type: :request do
  before { MatrixHelper.configure_for_fake! }
  after { MatrixHelper.restore_started_state! }

  before(:each, tool_registry: true) do
    register_tool_entries([{ name: 'probe_catalog', extension: 'probe', runner: 'catalog', trigger_words: %w[review], deferred: true }])
  end

  def examples_for(path:, **)
    function = { name: 'lookup', parameters: { type: 'object', properties: {} } }
    case path
    when '/v1/chat/completions'
      [{ type: 'function', function: function }, 'required', { type: 'function', function: { name: 'lookup' } }]
    when '/v1/responses'
      [function.merge(type: 'function'), 'required', { type: 'function', name: 'lookup' }]
    when '/v1/messages'
      [{ name: 'lookup', input_schema: function[:parameters] }, { type: 'any' }, { type: 'tool', name: 'lookup' }]
    when '/api/llm/inference'
      [function, { mode: 'required' }, { mode: 'tool', name: 'lookup' }]
    end
  end

  def submit(path:, stream:, tool:, choice:, **)
    FakeProvider.reset!
    body = if path == '/v1/responses'
             { input: 'Review this.', max_output_tokens: 128 }
           else
             { messages: [{ role: 'user', content: 'Review this.' }], max_tokens: 128 }
           end
    body.merge!(model: MatrixHelper::FAKE_MODEL, stream: stream, tools: [tool], tool_choice: choice)
    Rack::MockRequest.new(app).post(path, input: Legion::JSON.dump(body.compact), 'CONTENT_TYPE' => 'application/json',
                                        'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json')
  end

  %i[namespaces legacy].each do |tree|
    context "with #{tree} routes" do
      let(:app) do
        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          helpers Legion::Logging::Helper
          if tree == :namespaces
            register Sinatra::Namespace
            helpers Legion::LLM::API::Namespaces::Helpers
            namespace('/v1/messages') { register Legion::LLM::API::Namespaces::Anthropic::Messages }
            namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
            register Legion::LLM::API::Namespaces::OpenAI::Responses
            register Legion::LLM::API::Namespaces::OpenAI::Chat::Completions
          else
            register Legion::LLM::API::Native::Helpers
            register Legion::LLM::API::Native::Inference
            register Legion::LLM::API::Anthropic::Messages
            register Legion::LLM::API::OpenAI::Responses
            register Legion::LLM::API::OpenAI::ChatCompletions
          end
        end
      end

      %w[/v1/chat/completions /v1/responses /v1/messages /api/llm/inference].product([false, true]).each do |path, stream|
        it "preserves the choice at #{path}, stream=#{stream}", tool_registry: true do
          tool, required, named = examples_for(path: path)
          [[required, 'required'], [named, 'lookup'], ['none', nil], %w[auto auto], [nil, nil]].each do |choice, expected|
            response = submit(path: path, stream: stream, tool: tool, choice: choice)
            expect(response.status).to eq(200)
            expect(FakeProvider.calls.length).to eq(1)
            call = FakeProvider.calls.first
            preference = call.dig(:tool_prefs, :choice)
            names = call.fetch(:tools, {}).to_h.values.map(&:name)
            if choice == 'none'
              expect(names).to be_empty
              expect(preference).to be_nil
              expect(response.body).not_to match(/probe_catalog|tool:trigger_match|tool:sticky_runners/)
            else
              expect(names).to include('lookup', 'probe_catalog')
              expect(preference&.to_s).to eq(expected) if choice
              expect([nil, 'auto']).to include(preference&.to_s) unless choice
            end
          end
        end

        it "rejects a missing function name at #{path} before dispatch, stream=#{stream}" do
          response = submit(path: path, stream: stream, tool: examples_for(path: path).first, choice: { type: 'function', function: {} })
          expect(response.status).to eq(400)
          expect(FakeProvider.calls).to be_empty
        end
      end
    end
  end

  context 'with sticky runners', tool_registry: true do
    let(:conversation_id) { SecureRandom.uuid }

    before { Legion::Settings[:llm][:tools][:sticky].merge!(enabled: true, trigger_turns: 3) }

    def turn(text, choice: :auto)
      FakeProvider.reset!
      request = Legion::LLM::Inference::Request.build(
        messages: [text], client_model: MatrixHelper::FAKE_MODEL, conversation_id: conversation_id, tool_choice: choice,
        caller: { path: '/api/llm/inference', requested_by: { type: :human, principal_id: 'fixture' } }
      )
      response = FakeProvider.with_scenario(:text) { Legion::LLM::Inference::Executor.new(request).call }
      expect(FakeProvider.calls.length).to eq(1)
      if request.tools_disabled?
        expect(response.enrichments.keys).not_to include('tool:trigger_match')
        expect(response.enrichments.keys).not_to include('tool:sticky_runners')
      end
      FakeProvider.calls.first[:tools].to_h.values.map(&:name)
    end

    it 'keeps a disabled match out of the next enabled turn' do
      expect(turn('Begin.')).not_to include('probe_catalog')
      expect(turn('Review this.', choice: :none)).to be_empty
      expect(turn('Continue.')).not_to include('probe_catalog')
    end

    it 'keeps a previous eligible selection private until tools are enabled again' do
      turn('Begin.')
      expect(turn('Review this.')).to include('probe_catalog')
      expect(turn('Continue.', choice: { mode: :none })).to be_empty
      expect(turn('Continue again.')).to include('probe_catalog')
    end
  end

  it 'requires a tool-capable lane for explicit choices without client definitions' do
    [:required, { 'mode' => 'required' }, { type: :tool, name: 'lookup' }].each do |choice|
      request = Legion::LLM::Inference::Request.from_chat_args(message: 'Review this.', tool_choice: choice)
      router = Legion::LLM::Router.new(request: request, operation: :chat, body_model: nil)
      expect(router.required_capabilities).to include(:tools)
    end
  end

  it 'disables tool injection from the Ruby helper with a string-keyed choice' do
    helper = Object.new.extend(Legion::LLM::Helper)
    helper.llm_chat('Review this.', tool_choice: { 'mode' => 'none' }.freeze, tools: [{ name: 'lookup', parameters: {} }])
    expect(FakeProvider.calls.length).to eq(1)
    expect(FakeProvider.calls.first[:tools].to_h).to be_empty
    expect(FakeProvider.calls.first[:tool_prefs]).to be_nil
  end

  it 'distinguishes a required choice from a function named any in Ruby calls' do
    helper = Object.new.extend(Legion::LLM::Helper)
    [:any, { 'type' => 'any' }, { type: :function, name: 'any' }].each do |choice|
      helper.llm_chat('Review this.', tool_choice: choice, tools: [{ name: 'any', parameters: {} }])
    end
    expect(FakeProvider.calls.map { |call| call.dig(:tool_prefs, :choice).to_s }).to eq(%w[required required any])
  end
end
