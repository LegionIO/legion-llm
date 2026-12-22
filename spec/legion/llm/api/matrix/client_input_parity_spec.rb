# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'

RSpec.describe 'Client tool replay and mixed content', type: :request do
  include Rack::Test::Methods

  let(:thread_id) { SecureRandom.uuid }
  let(:png) { 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOo9lUGAAIyAOxksYL3AAAAAElFTkSuQmCC' }
  let(:image) { { type: 'image', source: { type: 'base64', media_type: 'image/png', data: png } } }
  let(:url) { { type: 'image_url', image_url: { url: "data:image/png;base64,#{png}" } } }
  let(:initial) { { role: 'user', type: 'message', content: [{ type: 'input_text', text: 'Run the sample.' }] } }
  let(:legacy) do
    Class.new(Sinatra::Base) do
      set :host_authorization, permitted: :any
      helpers Legion::Logging::Helper
      register Legion::LLM::API::Native::Helpers
      register Legion::LLM::API::OpenAI::ChatCompletions
      register Legion::LLM::API::OpenAI::Responses
      register Legion::LLM::API::Anthropic::Messages
    end
  end

  before do
    MatrixHelper.configure_for_fake!
    Legion::Settings[:llm][:system_baseline] = nil
    owner = { requested_by: { type: :human, principal_id: 'owner', identity: 'display' } }
    stub_const('Legion::Identity::Request', Class.new)
    allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: owner))
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: false)
  end

  after { MatrixHelper.restore_started_state! }

  def submit(path:, stream:, scenario: :text, **fields)
    body = { model: MatrixHelper::FAKE_MODEL, request_id: SecureRandom.uuid, stream: stream, max_tokens: 128 }.merge(fields)
    FakeProvider.with_scenario(scenario) do
      post path, Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json', 'HTTP_X_LEGION_CONVERSATION_ID' => thread_id,
                                           'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
    end
  end

  def dialogue
    expect(last_response.status).to eq(200)
    FakeProvider.calls.last.fetch(:messages).reject { |message| message.role == :system }
  end

  it 'retains cache annotations for direct compatibility translator callers' do
    cache = { type: 'ephemeral' }
    blocks = [{ type: 'text', text: 'First.', cache_control: cache }, { type: 'text', text: 'Second.' }]
    result = Legion::LLM::API::Translators::AnthropicRequest.normalize(messages: [], system: blocks)
    expect(result[:system]).to eq([{ text: 'First.', cache_control: cache }, { text: 'Second.' }])
  end

  it 'preserves the positional Responses API and emits canonical replay arguments' do
    caller = Legion::LLM::API::OpenAI::Responses
    function = { id: 'first', name: 'lookup', arguments: '{"ready":false}' }
    history = caller.normalize_input_array([initial, function.merge(type: 'function_call')])
    pending = [function]
    output = []
    caller.flush_pending_tool_calls(output, pending)
    expect(pending).to be_empty
    expect(output).to eq([history.last])
    expect(output.first[:tool_calls]).to eq([{ id: 'first', name: 'lookup', arguments: { ready: false } }])
  end

  %i[current legacy].product([false, true]).each do |registration, stream|
    context "with #{registration} routes and stream=#{stream}" do
      let(:app) { registration == :current ? MatrixHelper.app_class : legacy }

      it 'replays the exact emitted function call and client result without observing another human turn' do
        tools = [{ type: 'function', name: 'bash', parameters: { type: 'object' } }]
        submit(path: '/v1/responses', stream: stream, input: [initial], tools: tools, scenario: :tool_single)
        expect(last_response.status).to eq(200)
        response = stream ? MatrixHelper.parse_sse(last_response.body).last.last.fetch(:response) : Legion::JSON.load(last_response.body)
        function = response.fetch(:output).find { |item| item[:type] == 'function_call' }
        result = { type: 'function_call_output', call_id: function.fetch(:call_id), output: 'sample result' }
        submit(path: '/v1/responses', stream: stream, input: [initial, function, result], tools: tools)
        sent = dialogue
        expect(sent.map(&:role)).to eq(%i[user assistant tool])
        expect(sent[1].tool_calls).to contain_exactly(have_attributes(id: result[:call_id], name: 'bash', arguments: { command: 'ls -la' }))
        expect(sent.last).to have_attributes(tool_call_id: result[:call_id], text: 'sample result')
        expect(FakeProvider.calls.size).to eq(2)
        expect(Legion::Gaia).to have_received(:observe_turn).once.with(hash_including(content: 'Run the sample.'))
      end

      it 'keeps parallel calls, assistant text and reversed result order in one turn' do
        calls = [
          { type: 'function_call', call_id: 'first', name: 'lookup', arguments: '{"city":"München"}' },
          { type: 'function_call', call_id: 'second', name: 'lookup', arguments: { city: '東京' } }
        ]
        replies = calls.reverse.map { |item| { type: 'function_call_output', call_id: item[:call_id], output: 'done' } }
        input = [initial, *calls, { role: 'assistant', content: 'Checking.' }, *replies]
        submit(path: '/v1/responses', stream: stream, input: input)
        sent = dialogue
        expect(sent.map(&:role)).to eq(%i[user assistant tool tool])
        expect(sent[1].text).to eq('Checking.')
        expect(sent[1].tool_calls.map { |call| [call.id, call.arguments] }).to eq([['first', { city: 'München' }], ['second', { city: '東京' }]])
        expect(sent.last(2).map(&:tool_call_id)).to eq(%w[second first])
        expect(Legion::Gaia).not_to have_received(:observe_turn)
      end

      it 'keeps completed server receipts as history without rerunning a tool' do
        item = { type: 'mcp_call', id: 'done', name: 'lookup', server_label: 'sample', arguments: '{}', status: 'completed', output: 'returned' }
        submit(path: '/v1/responses', stream: stream, input: [initial, item])
        sent = dialogue
        expect(sent.map(&:role)).to eq(%i[user assistant tool])
        expect(sent[1].tool_calls).to contain_exactly(have_attributes(id: 'done', name: 'lookup', source: :mcp, status: :success))
        expect(sent.last).to have_attributes(tool_call_id: 'done', text: 'returned')
        expect(FakeProvider.calls.size).to eq(1)
        expect(Legion::Gaia).not_to have_received(:observe_turn)
      end

      %w[/v1/chat/completions /v1/messages].each do |path|
        it "retains text and image order and screens only a later plain question at #{path}" do
          media = (path == '/v1/messages' ? image : url).merge(cache_control: { type: 'ephemeral' })
          mixed = { role: 'user', content: [{ type: 'text', text: 'First' }, media, { type: 'text', text: 'Last' }] }
          submit(path: path, stream: stream, messages: [mixed])
          parts = dialogue.last.content
          expect(parts.map(&:type)).to eq(%i[text image text])
          expect(parts[1]).to have_attributes(data: png, media_type: 'image/png', source_type: :base64, cache_control: { type: 'ephemeral' })
          expect([parts.first.text, parts.last.text]).to eq(%w[First Last])
          expect(Legion::Gaia).not_to have_received(:observe_turn)
          history = [mixed, { role: 'assistant', content: 'Hello there.' }, { role: 'user', content: 'Next question.' }]
          submit(path: path, stream: stream, messages: history)
          expect(dialogue.last.text).to eq('Next question.')
          expect(Legion::Gaia).to have_received(:observe_turn).once.with(hash_including(content: 'Next question.'))
        end

        it "rejects malformed image sources at #{path} before provider dispatch" do
          bad = path == '/v1/messages' ? image.merge(source: { type: 'file', file_id: 'unavailable' }) : url.merge(image_url: { file_id: 'unavailable' })
          submit(path: path, stream: stream, messages: [{ role: 'user', content: [bad] }])
          expect(last_response.status).to eq(400)
          expect(FakeProvider.calls).to be_empty
          expect(Legion::Gaia).not_to have_received(:observe_turn)
        end
      end

      it 'keeps media inside the Messages tool result and projects cached instructions as text' do
        system = [{ type: 'text', text: 'Rule one', cache_control: { type: 'ephemeral' } }, { type: 'text', text: 'Rule two' }]
        assistant = { role: 'assistant', content: [{ type: 'tool_use', id: 'lookup-one', name: 'lookup', input: {} }] }
        result = { type: 'tool_result', tool_use_id: 'lookup-one', content: [image] }
        submit(path: '/v1/messages', stream: stream, system: system, messages: [assistant, { role: 'user', content: [result] }])
        sent = dialogue
        expect(sent.map(&:role)).to eq(%i[assistant tool])
        expect(sent.last.tool_call_id).to eq('lookup-one')
        expect(sent.last.content.first).to have_attributes(type: :image, data: png)
        expect(FakeProvider.calls.last[:messages].first.text).to eq("Rule one\n\nRule two")
        expect(Legion::Gaia).not_to have_received(:observe_turn)
      end
    end
  end
end
