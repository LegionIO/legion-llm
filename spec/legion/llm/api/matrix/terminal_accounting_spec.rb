# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Accounting at the inference boundary', type: :request do
  include Rack::Test::Methods

  let(:app) { MatrixHelper.app_class }
  let(:audits) { [] }
  let(:meters) { [] }
  let(:id) { SecureRandom.uuid }
  let(:messages) { [{ role: 'user', content: 'Review this work.' }] }

  before do
    MatrixHelper.configure_for_fake!
    allow(Legion::LLM::Audit).to receive(:emit_prompt) { |event| audits << event }
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
  end

  after { MatrixHelper.restore_started_state! }

  def submit(stream: false)
    body = { request_id: id, messages: messages, model: MatrixHelper::FAKE_MODEL, stream: stream }
    post '/v1/chat/completions', Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json',
                                                          'HTTP_ACCEPT'  => stream ? 'text/event-stream' : 'application/json'
  end

  def expect_failure(submitted:)
    expect(audits.size).to eq(1)
    expect(meters.size).to eq(1)
    expect(audits.first).to include(finish_reason: 'error', message_context: include(request_id: id))
    (audits + meters).each do |event|
      expect(event).to include(request_id: id, status: submitted ? 'failed' : 'rejected', provider_submitted: submitted)
      expect(event[:error]).to include(provider_submitted: submitted, category: submitted ? 'execution' : 'preflight')
      expect(event.keys).not_to include(:response_content, :response_thinking, :tokens, :input_tokens, :output_tokens, :total_tokens, :cost_usd)
      expect(event.inspect).not_to include('sensitive error payload')
    end
  end

  it 'keeps the normal 503 and one truthful pair when an invoked provider fails' do
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_raise(IOError, 'sensitive error payload')
    submit
    expect(last_response.status).to eq(503)
    expect(FakeProvider.calls.size).to eq(1)
    expect_failure(submitted: true)
    expect(audits.first[:route_attempt_details]).to contain_exactly(include(status: :failure))
    expect(audits.first[:messages].last[:content]).to eq('Review this work.')
  end

  it 'records a failed stream without inventing a reply or treating a partial delta as usage' do
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      emit.call(Legion::Extensions::Llm::Canonical::Chunk.text_delta(delta: 'Partial answer', request_id: id))
      raise IOError, 'sensitive error payload'
    end
    submit(stream: true)
    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('Partial answer', 'error')
    expect_failure(submitted: true)
    expect(meters.first[:route_attempts]).to eq(1)
  end

  it 'preserves measured counters without counting a repeated stream update twice' do
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      canonical = Legion::Extensions::Llm::Canonical
      usage = canonical::Usage.build(input_tokens: 12, output_tokens: 3)
      2.times { emit.call(canonical::Chunk.usage_chunk(request_id: id, usage: usage)) }
      raise IOError, 'provider exited'
    end
    submit(stream: true)
    expected = { input_tokens: 12, output_tokens: 3, total_tokens: 15 }
    expect(meters).to contain_exactly(include(expected.merge(status: 'failed')))
    expect(audits).to contain_exactly(include(tokens: expected, finish_reason: 'error'))
  end

  it 'publishes only the final success when the router recovers on a second lane' do
    factory = SsotV3SnapshotFactory
    draft = factory.offering_draft(model: MatrixHelper::FAKE_MODEL, tier: :local, supported: %i[chat stream_chat],
                                   capabilities: { streaming: :supported, tools: :supported }, context: 200_000, max_output: 16_384)
    factory.activate(provider_family: 'fake', instance_id: 'another', callable: FakeProvider.adapter, drafts: [draft])
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_wrap_original do |original, *args, **options|
      raise Legion::Extensions::Llm::OverloadedError, 'busy' if FakeProvider.calls.size == 1

      original.call(*args, **options)
    end
    submit
    expect(last_response.status).to eq(200), last_response.body
    expect(FakeProvider.calls.size).to eq(2)
    expect(audits.size).to eq(1)
    expect(audits.first[:route_attempt_details].map { |row| row[:status] }).to eq(%i[failure success])
    expect(meters).to contain_exactly(include(request_id: id, total_tokens: 7))
  end

  it 'distinguishes rejection before a lane is available without exposing the rejected input' do
    Legion::Extensions::Llm::Inventory::Registry.reset!
    submit(stream: true)
    expect(last_response.status).to be >= 400
    expect(FakeProvider.calls).to be_empty
    expect_failure(submitted: false)
    (audits + meters).each do |event|
      expect(event.keys).not_to include(:provider, :model_id, :messages, :route_attempt_details)
      expect(event.inspect).not_to include('Review this work.')
    end
  end

  it 'finishes a writable Anthropic stream with one typed error and no delivery credit' do
    expect(Legion::LLM::API::ResponseDelivery).not_to receive(:rendered!)
    FakeProvider.with_scenario(:error) do
      post '/v1/messages', Legion::JSON.dump({ messages: messages, model: MatrixHelper::FAKE_MODEL, max_tokens: 64, stream: true }),
           'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'text/event-stream', 'HTTP_X_CLIENT_REQUEST_ID' => id
    end
    expect(last_response.status).to eq(200)
    frames = MatrixHelper.parse_sse(last_response.body)
    expect(frames.map(&:first).count('error')).to eq(1)
    expect(frames.last).to eq(['error', { type: 'error', error: { type: 'overloaded_error', message: 'The request could not be completed.' } }])
    expect(last_response.body).not_to include('message_stop', 'fake provider error')
    expect_failure(submitted: true)
  end

  it 'does not attempt another write when the stream closes during the error response' do
    emitter = double
    allow(emitter).to receive(:on_start).and_raise(Errno::EPIPE)
    expect(emitter).not_to receive(:on_error)
    assembler = Legion::LLM::API::StreamAssembler.new(emitter: emitter, request_id: id, model: 'fixture', initial_lane: { id: 'fixture' })
    2.times { Legion::LLM::API::Anthropic::Reply.stream_error!(assembler: assembler, error: Legion::LLM::ProviderDown.new) }
    expect(assembler).to be_closed
    expect(assembler.reply_rendered?).to be(false)
    expect(emitter).to have_received(:on_start).once
  end

  it 'preserves the original exception when the failure publisher is unavailable' do
    request = Legion::LLM::Inference::Request.build(id: id, messages: messages)
    executor = Legion::LLM::Inference::Executor.new(request)
    rejection = Legion::LLM::PipelineError.new('access denied', step: :rbac)
    allow(executor).to receive(:step_rbac).and_raise(rejection)
    allow(Legion::LLM::Audit).to receive(:emit_prompt).and_raise(IOError, 'offline')
    expect { executor.call_stream }.to(raise_error { |error| expect(error).to equal(rejection) })
    expect(Legion::LLM::Audit).to have_received(:emit_prompt).once
    expect(meters).to contain_exactly(include(provider_submitted: false))
  end

  it 'does not retry a publication failure on a successful provider response' do
    allow(Legion::LLM::Audit).to receive(:emit_prompt).and_raise(IOError, 'offline')
    submit
    expect(last_response.status).to eq(200)
    expect(Legion::LLM::Audit).to have_received(:emit_prompt).once
    expect(meters.size).to eq(1)
    expect(meters.first[:total_tokens]).to be_positive
  end
end
