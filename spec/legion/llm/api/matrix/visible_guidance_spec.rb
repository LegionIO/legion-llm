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
  let(:stream_reason) { :end_turn }
  let(:receipts) { [] }
  let(:artifact_replies) { [] }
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
    allow(Legion::Gaia).to receive(:record_response_applied) do |**kwargs, &reply|
      receipts << kwargs
      artifact_replies << [reply.call, reply] if reply
    end
    result = FakeProvider::Fixtures.text_response(MatrixHelper::FAKE_MODEL).with(text: answer)
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(result)
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      canonical = Legion::Extensions::Llm::Canonical
      [stream_text[0...-7], stream_text[-7..]].each do |part|
        emit.call(canonical::Chunk.text_delta(delta: part, request_id: 'stream'))
      end
      emit.call(canonical::Chunk.done(request_id: 'stream', stop_reason: stream_reason))
      result
    end
  end

  after { MatrixHelper.restore_started_state! }

  def deliver(path:, stream:, error: nil, expected_calls: 1, **)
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
    expect(artifact_replies).to be_empty
    expect(FakeProvider.calls.size).to eq(expected_calls)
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

  def server_exchange(narration: '', emitted: answer, **)
    canonical = Legion::Extensions::Llm::Canonical
    tool = FakeProvider::Fixtures.tool_call(name: MatrixHelper::FakeLegionEcho.tool_name, args: { value: 'ping' }, id: 'call-echo')
    base = FakeProvider::Fixtures.text_response(MatrixHelper::FAKE_MODEL)
    first = base.with(text: narration, tool_calls: [tool], stop_reason: :tool_use)
    last = base.with(text: answer)
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(first, last)
    rounds = [[first, narration], [last, emitted]]
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      current, text = rounds.shift
      emit.call(canonical::Chunk.text_delta(delta: text, request_id: 'stream')) unless text.empty?
      current.tool_calls.each do |call|
        emit.call(canonical::Chunk.tool_call_delta(tool_call: call, request_id: 'stream', block_index: 0))
      end
      emit.call(canonical::Chunk.done(request_id: 'stream', stop_reason: current.stop_reason, usage: current.usage))
      current
    end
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
            expect(artifact_replies).to be_empty
          end

          context "when a requested draft is the only adjustment for #{path}, stream=#{stream}" do
            let(:draft) { "Reader checks\n- Read the previous format.\n- Try the rollback." }
            let(:answer) { "## Reader checks\n\n* Read the previous format.\n* Try the rollback.\n\nThe checklist helped." }
            let(:advisory) do
              {
                advisory_id:           'private-proposal',
                partner_context_items: [{ id: 'private-choice', kind: 'artifact', text: draft }],
                selected:              {
                  context_key: 'global', adjustment_ids: ['private-choice'],
                  adjustments: [{ adjustment_id: 'private-choice', source: :mind, field: 'context', scope: 'global', kind: 'artifact',
                                  lifetime: :turn, replayable: false, requested: true, goal_id: 'goal', fact_id: 'need' }]
                }
              }
            end

            it 'credits the complete draft after a successful write, keeping its text out of the receipt' do
              bytes = deliver(path: path, stream: stream)
              expect(visible_text(path: path, stream: stream, bytes: bytes)).to eq(answer)
              expect(FakeProvider.calls.first[:messages].last.text).to include(draft)
              expect(receipts.size).to eq(1)
              expect(receipts.first[:applied]).to include(adjustment_ids: ['private-choice'], delivery_status: :sent)
              expect(receipts.first.inspect).not_to include('Reader checks', 'visible_adjustment_ids')
              expect(artifact_replies.size).to eq(1)
              text, expired = artifact_replies.first
              expect(text).to eq(answer)
              expect(text).to be_frozen
              expect(expired.call).to be_nil
            end

            it 'withholds the reply after a failed final write' do
              deliver(path: path, stream: stream, error: Errno::EPIPE.new)
              expect(receipts).to be_empty
              expect(artifact_replies).to be_empty
            end

            context 'when the answer omits one check' do
              let(:answer) { "Reader checks\n- Read the previous format." }

              it 'does not turn a partial answer into delivery of a prepared draft' do
                bytes = deliver(path: path, stream: stream)
                expect(visible_text(path: path, stream: stream, bytes: bytes)).to eq(answer)
                expect(FakeProvider.calls.first[:messages].last.text).to include(draft)
                expect(receipts).to be_empty
                expect(artifact_replies).to be_empty
              end
            end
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

        context "when only the approved last line matches at #{path}" do
          let(:stream_text) { "Different result.\n#{question}" }

          it 'withholds all credit for a divergent answer' do
            bytes = deliver(path: path, stream: true)
            expect(visible_text(path: path, stream: true, bytes: bytes)).to eq(stream_text)
            expect(receipts).to be_empty
          end
        end

        context "when the stream and response disagree about the terminal at #{path}" do
          let(:stream_reason) { :stop_sequence }

          it 'withholds all credit even if every byte arrived' do
            deliver(path: path, stream: true)
            expect(receipts).to be_empty
          end
        end
      end

      context 'when a server tool runs before the answer' do
        before do
          MatrixHelper.register_legion_tool!
          allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_call_original
        end

        after { MatrixHelper.unregister_legion_tool! }

        [false, true].each do |stream|
          it "keeps a completed server receipt separate from client actions on Responses, stream=#{stream}" do
            server_exchange
            bytes = deliver(path: '/v1/responses', stream: stream, expected_calls: 2)
            body = stream ? MatrixHelper.parse_sse(bytes).last.last.fetch(:response) : Legion::JSON.load(bytes)
            expect(body[:output].map { |item| item[:type] }).to eq(%w[mcp_call message])
            expect(body[:output].first).to include(status: 'completed', output: 'echo:ping')
            expect(body[:output].last.dig(:content, 0, :text)).to eq(answer)
            expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
            expect(receipts.map { |receipt| receipt.dig(:applied, :visible_adjustment_ids) }).to eq([['private-choice']])
          end
        end

        it 'does not credit earlier native narration when the final submission emits no text' do
          server_exchange(narration: answer, emitted: '')
          deliver(path: '/api/llm/inference', stream: true, expected_calls: 2)
          expect(receipts).to be_empty
        end

        it 'credits the exact final native answer after tool narration' do
          server_exchange(narration: 'Checking. ')
          deliver(path: '/api/llm/inference', stream: true, expected_calls: 2)
          expect(receipts.size).to eq(1)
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
