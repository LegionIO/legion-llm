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

  it 'accounts for each accepted HTTP retry while preserving the client request ID' do
    2.times do
      submit(text: 'The same submission', request_id: 'separate-request')
      expect(Legion::JSON.load(last_response.body)).to include(id: 'separate-request')
    end

    expect(FakeProvider.calls.size).to eq(2)
    contexts = executors.map { |executor| executor.send(:fleet_message_context) }
    expect(contexts).to all(include(request_id: 'separate-request', conversation_id: thread_id))
    ids = contexts.map { |context| context.fetch(:exchange_id) }
    expect(ids).to all(match(/\Aexch_[0-9a-f]{24}\z/))
    expect(ids.uniq.size).to eq(2)
    expect(ids).not_to include('separate-request')
    [audits, meters].each do |events|
      expect(events.map { |event| event.fetch(:request_id) }).to eq(%w[separate-request separate-request])
      expect(events.map { |event| event.fetch(:exchange_id) }).to eq(ids)
      expect(events.map { |event| event.fetch(:message_context) }).to eq(contexts)
    end
  end

  it 'preserves the request reference for a direct Ruby service call' do
    request = Legion::LLM::Inference::Request.build(
      id: 'service-request', conversation_id: thread_id, messages: ['Question'], caller: { source: 'service', requested_by: { type: :service } }
    )
    executor = Legion::LLM::Inference::Executor.new(request)
    expect(executor.send(:fleet_message_context)).to eq(request_id: 'service-request', conversation_id: thread_id)
  end

  it 'separates direct turns with a shared thread ID and keeps their caller reference' do
    caller = { source: 'service', requested_by: { type: :service, identity: 'fixture' } }
    options = { caller: caller, request_id: thread_id, conversation_id: thread_id }
    replies = [Legion::LLM.chat(message: 'First', **options), Legion::LLM.chat(message: 'Next', **options) { |_chunk| nil }]
    expect(replies.map(&:request_id)).to eq([thread_id, thread_id])
    expect(audits.size).to eq(2)
    expect(meters.size).to eq(2)
    references = audits.map { |event| event.fetch(:exchange_id) }
    expect(references.uniq.size).to eq(2)
    expect(references).to all(match(/\Aexch_[0-9a-f]{24}\z/))
    expect(meters.map { |event| event.fetch(:exchange_id) }).to eq(references)
    [audits, meters].each do |events|
      events.each_with_index do |event, index|
        expect(event).to include(request_id: thread_id, conversation_id: thread_id)
        expect(event[:message_context]).to include(request_id: thread_id, exchange_id: references[index], conversation_id: thread_id)
      end
    end
  end

  it 'reuses the same direct execution through tool rounds and repeated normalization' do
    MatrixHelper.register_legion_tool!
    caller = { source: 'service', requested_by: { type: :service, identity: 'fixture' } }
    response = FakeProvider.with_scenario(:server_tool_legion) do
      Legion::LLM.chat(message: 'list legionio tools', request_id: thread_id, conversation_id: thread_id, caller: caller)
    end
    expect(response.request_id).to eq(thread_id)
    expect(FakeProvider.calls.size).to eq(2)
    executor = executors.first
    context = executor.send(:fleet_message_context)
    expect(context).to include(request_id: thread_id, conversation_id: thread_id, exchange_id: match(/\Aexch_[0-9a-f]{24}\z/))
    LLM_SPEC_AUDIT_FUTURES.drain
    expect(tools.size).to eq(1)
    [audits.fetch(0), meters.fetch(0), tools.pop(timeout: 5)].each do |event|
      expect(event).to include(request_id: thread_id, exchange_id: context[:exchange_id])
      expect(event[:message_context]).to include(context)
    end
    2.times { executor.send(:step_request_normalization) }
    expect(executor.send(:fleet_message_context)).to eq(context)
  ensure
    MatrixHelper.unregister_legion_tool!
  end

  it 'joins the server tool with its prompt and meter across provider rounds' do
    MatrixHelper.register_legion_tool!
    FakeProvider.with_scenario(:server_tool_legion) { submit(text: 'list legionio tools', request_id: 'tool-request') }
    expect(FakeProvider.calls.size).to eq(2)
    expect(audits.size).to eq(1)
    expect(meters.size).to eq(1)
    execution = audits.first.fetch(:exchange_id)
    expect(execution).not_to eq(thread_id)
    event = tools.pop(timeout: 5)
    [audits.first, meters.first, event].each do |record|
      expect(record).to include(request_id: 'tool-request', exchange_id: execution, conversation_id: thread_id)
      expect(record[:message_context]).to include(request_id: 'tool-request', exchange_id: execution, conversation_id: thread_id)
    end
  ensure
    MatrixHelper.unregister_legion_tool!
  end

  it 'has an execution reference before authorization and preserves it if normalization runs again' do
    request = Legion::LLM::Inference::Request.build(
      id: 'preflight', conversation_id: thread_id, messages: ['Question'], caller: { source: 'api', path: '/api/llm/inference' }
    )
    executor = Legion::LLM::Inference::Executor.new(request)
    original = executor.send(:fleet_message_context)
    expect(original[:request_id]).to eq('preflight')
    expect(original[:exchange_id]).to match(/\Aexch_[0-9a-f]{24}\z/)
    failure = Legion::LLM::PipelineError.new('unauthorized', step: :rbac)
    allow(executor).to receive(:step_rbac).and_raise(failure)
    expect { executor.stream_preflight! }.to raise_error(failure)
    expect(executor.send(:fleet_message_context)).to eq(original)
    expect(FakeProvider.calls).to be_empty
    2.times { executor.send(:step_request_normalization) }
    expect(executor.send(:fleet_message_context)).to eq(original)
    expect(executor.request.id).to eq('preflight')
    [audits.first, meters.first].each do |event|
      expect(event).to include(request_id: 'preflight', exchange_id: original[:exchange_id], status: 'rejected')
      expect(event[:message_context]).to eq(original)
    end
  end
end
