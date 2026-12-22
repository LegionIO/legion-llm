# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Ledger execution references', type: :request do
  include Rack::Test::Methods

  let(:app) { MatrixHelper.app_class }
  let(:thread_id) { SecureRandom.uuid }
  let(:audits) { [] }
  let(:meters) { [] }
  let(:tools) { Queue.new }
  let(:executors) { [] }

  before do
    MatrixHelper.configure_for_fake!
    allow(Legion::LLM::Audit).to receive(:emit_prompt) { |event| audits << event }
    allow(Legion::LLM::Audit).to receive(:emit_tools) { |event| tools << event }
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
    allow(Legion::LLM::Inference::Executor).to receive(:new).and_wrap_original do |original, request|
      original.call(request).tap { |executor| executors << executor }
    end
  end

  after { MatrixHelper.restore_started_state! }

  def submit(text:, stream: false, request_id: thread_id)
    payload = { model: MatrixHelper::FAKE_MODEL, input: text, stream: stream }
    post '/v1/responses', Legion::JSON.dump(payload),
         'CONTENT_TYPE' => 'application/json', 'HTTP_X_CLIENT_REQUEST_ID' => request_id, 'HTTP_THREAD_ID' => thread_id
    expect(last_response.status).to eq(200), last_response.body
    expect(executors.last.request.id).to eq(request_id)
    expect(executors.last.request.conversation_id).to eq(thread_id)
  end

  it 'keeps separate sync and streaming executions in one client thread' do
    submit(text: 'First question')
    submit(text: 'Next question', stream: true)
    expect(last_response.body).to include('response.completed')
    expect(audits.size).to eq(2)
    ids = audits.map { |audit| audit.fetch(:request_id) }
    expect(ids.uniq.size).to eq(2)
    expect(ids).not_to include(thread_id)
    expect(audits.map { |audit| audit.dig(:message_context, :request_id) }).to eq(ids)
    expect(meters.map { |meter| meter.fetch(:request_id) }).to eq(ids)
    expect(executors.map { |executor| executor.send(:fleet_message_context).fetch(:request_id) }).to eq(ids)
    expect((audits + meters).map { |event| event[:conversation_id] }.uniq).to eq([thread_id])
  end

  it 'keeps a distinct client request reference intact' do
    submit(text: 'Only once', request_id: 'separate-request')
    expect(audits.first[:request_id]).to eq('separate-request')
    expect(meters.first[:request_id]).to eq('separate-request')
    expect(executors.first.send(:fleet_message_context)).to eq(request_id: 'separate-request', conversation_id: thread_id)
  end

  it 'joins the server tool with its prompt and meter across provider rounds' do
    MatrixHelper.register_legion_tool!
    FakeProvider.with_scenario(:server_tool_legion) { submit(text: 'list legionio tools') }
    expect(FakeProvider.calls.size).to eq(2)
    expect(audits.size).to eq(1)
    expect(meters.size).to eq(1)
    execution = audits.first.fetch(:request_id)
    expect(execution).not_to eq(thread_id)
    expect(meters.first[:request_id]).to eq(execution)
    event = tools.pop(timeout: 5)
    expect(event).to include(request_id: execution, exchange_id: execution, conversation_id: thread_id)
  ensure
    MatrixHelper.unregister_legion_tool!
  end

  it 'has an execution reference before authorization and preserves it if normalization runs again' do
    request = Legion::LLM::Inference::Request.build(
      id: thread_id, conversation_id: thread_id, messages: ['Question'], caller: { source: 'api', path: '/api/llm/inference' }
    )
    executor = Legion::LLM::Inference::Executor.new(request)
    original = executor.send(:fleet_message_context)
    expect(original[:request_id]).not_to eq(thread_id)
    failure = Legion::LLM::PipelineError.new('unauthorized', step: :rbac)
    allow(executor).to receive(:step_rbac).and_raise(failure)
    expect { executor.stream_preflight! }.to raise_error(failure)
    expect(executor.send(:fleet_message_context)).to eq(original)
    expect(FakeProvider.calls).to be_empty
    2.times { executor.send(:step_request_normalization) }
    expect(executor.send(:fleet_message_context)).to eq(original)
    expect(executor.request.id).to eq(thread_id)
  end
end
