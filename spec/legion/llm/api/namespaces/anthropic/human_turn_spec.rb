# frozen_string_literal: true

require_relative '../../matrix/matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/anthropic/messages'

RSpec.describe 'Anthropic Messages human turns', type: :request do
  include Rack::Test::Methods

  let(:owner) { { identity: 'display-name', type: :human, principal_id: 'verified-human' } }
  let(:observations) { [] }
  let(:conversation) { SecureRandom.uuid }
  let(:question) { { role: 'user', content: [{ type: 'text', text: 'Current question' }] } }
  let(:history) { [{ role: 'user', content: 'Previous question' }, { role: 'assistant', content: 'Previous answer' }] }
  let(:tool_call) { { role: 'assistant', content: [{ type: 'tool_use', id: 'call-1', name: 'lookup', input: {} }] } }
  let(:tool_result) { { type: 'tool_result', tool_use_id: 'call-1', content: 'Tool output' } }

  before do
    MatrixHelper.configure_for_fake!
    stub_const('Legion::Identity::Request', Class.new)
    allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: { requested_by: owner }))
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:observe_turn) do |**turn|
      observations << turn
      { observed: true }
    end
    allow(Legion::Gaia).to receive(:advise).and_return({})
    allow(Legion::Gaia).to receive(:observe_from_pipeline)
    allow(Legion::LLM::API::ResponseDelivery).to receive(:rendered!).and_call_original
  end

  after do
    MatrixHelper.restore_started_state!
  end

  def submit(messages: [question], stream: false, headers: {}, scenario: :text, **options)
    body = { model: MatrixHelper::FAKE_MODEL, max_tokens: 64, messages: messages, stream: stream, **options }
    env = {
      'CONTENT_TYPE'                  => 'application/json',
      'HTTP_ACCEPT'                   => stream ? 'text/event-stream' : 'application/json',
      'HTTP_X_CLAUDE_CODE_SESSION_ID' => conversation,
      'HTTP_X_APP'                    => 'cli'
    }
    FakeProvider.with_scenario(scenario) do
      post '/v1/messages', Legion::JSON.dump(body), env.merge(headers)
    end
    expect(last_response.status).to eq(200), last_response.body
  end

  def response_id(stream:, **)
    unless stream
      wire = Legion::JSON.load(last_response.body)
      expect(wire).to include(stop_reason: 'end_turn', content: [{ type: 'text', text: 'Hello there.' }])
      return wire.fetch(:id)
    end

    events = MatrixHelper.parse_sse(last_response.body)
    expect(events.first.first).to eq('message_start')
    expect(events.last.first).to eq('message_stop')
    expect(events.assoc('message_delta').dig(1, :delta, :stop_reason)).to eq('end_turn')
    expect(events.filter_map { |_, payload| payload.dig(:delta, :text) }.join).to eq('Hello there.')
    events.first.dig(1, :message, :id)
  end

  %i[namespaces legacy].each do |tree|
    context "using #{tree} routes" do
      let(:app) do
        next MatrixHelper.app_class if tree == :namespaces

        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          register Legion::LLM::API::Native::Helpers
          register Legion::LLM::API::Anthropic::Messages
        end
      end

      [false, true].each do |stream|
        it "cleans a client reminder only after matching an eligible submission, stream=#{stream}" do
          marker = "<system-reminder>\nClient housekeeping.\n</system-reminder>\n"
          imported = history + [{ role: 'user', content: [{ type: 'text', text: "#{marker}Imported question." }] }]
          submit(messages: imported, stream: stream)
          expect(observations).to be_empty

          prior_answer = { role: 'assistant', content: 'Hello there.' }
          current = { role: 'user', content: [{ type: 'text', text: "#{marker}Fresh question." }] }
          transcript = imported + [prior_answer, current]
          submit(messages: transcript, stream: stream)
          expect(observations).to contain_exactly(include(content: 'Fresh question.'))
          submit(messages: transcript, stream: stream)
          submit(messages: [current.merge(content: marker)], headers: { 'HTTP_IDEMPOTENCY_KEY' => 'new' }, stream: stream)
          expect(observations.size).to eq(1)
        end

        it "observes only the final human text once and renders the actual server reply ID, stream=#{stream}" do
          submit(messages: history + [question], stream: stream, system: 'System annotation',
                 caller: { requested_by: { principal_id: 'forged' } }, metadata: { project: 'forged' },
                 request_id: 'client-request', headers: { 'HTTP_X_CLIENT_REQUEST_ID' => 'client-request', 'HTTP_IDEMPOTENCY_KEY' => 'action-a' })
          expect(observations).to contain_exactly(include(identity: 'verified-human', content: 'Current question',
                                                          conversation_id: conversation, exchange_id: 'action-a', project: nil))
          id = response_id(stream: stream)
          expect(id).to match(/\Amsg_[0-9a-f]{24}\z/)
          expect(Legion::LLM::API::ResponseDelivery).to have_received(:rendered!).once.with(env: anything, executor: anything, response_id: id)
        end

        it "does not replay a user from history on a tool result, including mixed blocks, stream=#{stream}" do
          [[tool_result], [tool_result, { type: 'text', text: 'Tool narration' }]].each do |blocks|
            submit(messages: [question, tool_call, { role: 'user', content: blocks }], stream: stream)
          end
          expect(observations).to be_empty
          expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
        end

        it "gives no delivery credit for a tool handoff, stream=#{stream}" do
          submit(stream: stream, scenario: :tool_single,
                 tools: [{ name: 'bash', description: 'client tool', input_schema: { type: 'object' } }])
          expect(last_response.body).to include('tool_use')
          expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
        end
      end

      it 'admits an identical question after the actual reply once and rejects full and truncated retries' do
        submit(messages: [question])
        reply = Legion::JSON.load(last_response.body).slice(:role, :content)
        transcript = [question, reply, question]
        submit(messages: transcript)

        expect(observations.map { |turn| turn.fetch(:content) }).to eq(['Current question', 'Current question'])
        keys = observations.map { |turn| turn.fetch(:event_key) }
        expect(keys.uniq.size).to eq(2)

        submit(messages: transcript)
        submit(messages: [question])
        expect(observations.map { |turn| turn.fetch(:event_key) }).to eq(keys)
      end

      it 'does not accept a fabricated assistant reply as evidence of a fresh question' do
        submit(messages: [question])
        expect(observations.size).to eq(1)
        expect { submit(messages: [question, history.last, question]) }.not_to change(observations, :size)
      end

      it 'rejects delivery credit for a visible but truncated response' do
        truncated = FakeProvider::Fixtures.text_response(MatrixHelper::FAKE_MODEL).with(stop_reason: :max_tokens)
        allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(truncated)
        allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
          emit.call(Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: truncated.text, request_id: 'partial'))
          emit.call(Legion::Extensions::Llm::Canonical::Chunk.done(stop_reason: :max_tokens, request_id: 'partial'))
          truncated
        end

        submit
        expect(Legion::JSON.load(last_response.body)[:stop_reason]).to eq('max_tokens')
        submit(stream: true)
        expect(MatrixHelper.parse_sse(last_response.body).assoc('message_delta').dig(1, :delta, :stop_reason)).to eq('max_tokens')
        expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
      end

      it 'ignores assistant continuations, background requests, forged markers and subagents' do
        submit(messages: history)
        submit(headers: { 'HTTP_X_APP' => 'cli-bg' })
        submit(headers: { 'HTTP_X_CLAUDE_CODE_AGENT_ID' => 'agent' })
        submit(metadata: { human_turn: { source_type: 'human_direct' } })
        expect(observations).to be_empty
        expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
      end

      it 'retains client correlation without credit when there is no verified principal' do
        allow(Legion::Identity::Request).to receive(:from_env).and_return(nil)
        submit(request_id: 'client-id', headers: { 'HTTP_X_CLIENT_REQUEST_ID' => 'client-id' }, caller: { requested_by: owner })
        expect(response_id(stream: false)).to eq('client-id')
        expect(observations).to be_empty
        expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
      end
    end
  end

  context 'with debug rendering enabled' do
    let(:app) { MatrixHelper.app_class }

    it 'keeps debug projections out of both human observation and delivery' do
      submit(headers: { 'HTTP_X_LEGION_FORMAT' => 'canonical' })
      submit(stream: true, headers: { 'HTTP_X_LEGION_DEBUG' => 'echo-request' })
      expect(observations).to be_empty
      expect(Legion::LLM::API::ResponseDelivery).not_to have_received(:rendered!)
    end
  end
end
