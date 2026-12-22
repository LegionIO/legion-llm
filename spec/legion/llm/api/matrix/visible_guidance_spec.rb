# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'

RSpec.describe 'Visible GAIA questions through the client renderers' do
  let(:question) { 'Should I remember this preference for similar tasks?' }
  let(:answer) { "Here is the result.\n#{question}" }
  let(:stream_text) { answer }
  let(:receipts) { [] }
  let(:caller_data) { { requested_by: { type: :human, principal_id: 'reader', identity: 'display' } } }
  let(:advisory) do
    {
      advisory_id:           'private-proposal',
      partner_context_items: [{ id: 'private-choice', kind: 'clarification', text: question }],
      selected:              {
        context_key: 'global', adjustment_ids: ['private-choice'],
        adjustments: [{ adjustment_id: 'private-choice', source: :mind, field: 'context', scope: 'global', kind: 'clarification' }]
      }
    }
  end

  before do
    MatrixHelper.configure_for_fake!
    Legion::Settings[:llm][:gaia][:advisory_enabled] = true
    stub_const('Legion::Identity::Request', Class.new)
    allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: caller_data))
    stub_const('Legion::Gaia', Module.new)
    stub_const('Legion::Gaia::VisibleGrowth::PROMPTS', { 'clarification' => [question] })
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:observe_turn).and_return(observed: true, context_key: 'global')
    allow(Legion::Gaia).to receive(:advise).and_return(advisory)
    allow(Legion::Gaia).to receive(:advisory_current?).and_return(true)
    allow(Legion::Gaia).to receive(:record_response_applied) { |**kwargs| receipts << kwargs }
    result = FakeProvider::Fixtures.text_response(MatrixHelper::FAKE_MODEL).with(text: answer)
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(result)
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      canonical = Legion::Extensions::Llm::Canonical
      [stream_text[0...-7], stream_text[-7..]].each do |part|
        emit.call(canonical::Chunk.text_delta(delta: part, request_id: 'stream'))
      end
      emit.call(canonical::Chunk.done(request_id: 'stream', stop_reason: :end_turn))
      result
    end
  end

  after { MatrixHelper.restore_started_state! }

  def deliver(path:, stream:, error: nil, **)
    message = { role: 'user', content: 'Review the proposed change.' }
    input = path == '/v1/responses' ? { input: [message] } : { messages: [message], max_tokens: 256 }
    request = input.merge(model: MatrixHelper::FAKE_MODEL, stream: stream, request_id: SecureRandom.uuid, **)
    callbacks = []
    env = Rack::MockRequest.env_for(
      path, method: 'POST', input: Legion::JSON.dump(request), 'CONTENT_TYPE' => 'application/json',
      'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json', 'rack.response_finished' => callbacks
    )
    status, headers, body = app.call(env)
    bytes = +''
    body.each { |part| bytes << part }
    body.close if body.respond_to?(:close)
    expect(status).to eq(200), bytes
    expect(receipts).to be_empty
    expect(FakeProvider.calls.size).to eq(1)
    callbacks.reverse_each { |callback| callback.call(env, status, headers, error) }
    expect(bytes).not_to include('private-proposal', 'private-choice', 'visible_adjustment_ids')
    bytes
  end

  def visible_text(path:, stream:, bytes:)
    unless stream
      body = Legion::JSON.load(bytes)
      return body.dig(:choices, 0, :message, :content) if path == '/v1/chat/completions'
      return body.dig(:output, -1, :content, 0, :text) if path == '/v1/responses'
      return body.dig(:content, 0, :text) if path == '/v1/messages'

      return body.dig(:data, :content)
    end

    bytes.lines.filter_map do |line|
      next unless line.start_with?('data: {')

      part = Legion::JSON.load(line.delete_prefix('data: '))
      case path
      when '/v1/chat/completions' then part.dig(:choices, 0, :delta, :content)
      when '/v1/responses' then part[:delta] if part[:type] == 'response.output_text.delta'
      when '/v1/messages' then part.dig(:delta, :text)
      else part[:delta]
      end
    end.join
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

      %w[/v1/chat/completions /v1/responses /v1/messages /api/llm/inference].each do |path|
        [false, true].each do |stream|
          it "credits only the exact question after Rack finishes #{path}, stream=#{stream}" do
            bytes = deliver(path: path, stream: stream)
            expect(visible_text(path: path, stream: stream, bytes: bytes)).to eq(answer)
            expect(FakeProvider.calls.first[:messages].first.text).to include(question)
            expect(receipts.size).to eq(1)
            expect(receipts.first[:applied]).to include(adjustment_ids: ['private-choice'], visible_adjustment_ids: ['private-choice'], delivery_status: :sent)
            expect(receipts.first.inspect).not_to include(question)
          end
        end

        context "when the final provider value differs from emitted deltas for #{path}" do
          let(:stream_text) { 'Here is the result.' }

          it 'leaves the wire untouched and never credits the unrendered question' do
            bytes = deliver(path: path, stream: true)
            expect(visible_text(path: path, stream: true, bytes: bytes)).to eq(stream_text)
            expect(receipts).to be_empty
          end
        end
      end

      it 'withholds a fully rendered question after a failed final write' do
        deliver(path: '/v1/chat/completions', stream: true, error: Errno::EPIPE.new)
        expect(receipts).to be_empty
      end

      it 'matches two user text blocks using the same separator as the Chat translator' do
        blocks = [{ type: 'text', text: 'Review' }, { type: 'text', text: 'this proposal.' }]
        deliver(path: '/v1/chat/completions', stream: false, messages: [{ role: 'user', content: blocks }])
        submitted = FakeProvider.calls.first[:messages].last.text
        expect(submitted).to eq(tree == :legacy ? "Review\n\nthis proposal." : 'Reviewthis proposal.')
        expect(Legion::Gaia).to have_received(:observe_turn).once.with(hash_including(content: submitted))
      end

      it 'admits an initial native CLI request with a system prefix and no per-turn ID' do
        messages = [{ role: 'system', content: 'Review.' }, { role: 'user', content: 'Start here.' }]
        deliver(path: '/api/llm/inference', stream: false, messages: messages, conversation_id: SecureRandom.uuid,
                request_id: nil, caller: { source: 'cli', client: 'legion-chat' })
        expect(Legion::Gaia).to have_received(:observe_turn).once.with(hash_including(content: 'Start here.'))
      end

      it 'keeps regenerated output out of human observations even with a fresh request ID' do
        deliver(path: '/v1/responses', stream: false, metadata: { regenerated: true })
        expect(Legion::Gaia).not_to have_received(:observe_turn)
        expect(receipts).to be_empty
      end
    end
  end
end
