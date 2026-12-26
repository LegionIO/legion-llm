# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Reported provider usage across submissions', type: :request do
  include Rack::Test::Methods

  let(:app) { MatrixHelper.app_class }
  let(:audits) { [] }
  let(:meters) { [] }
  let(:tools) { Queue.new }
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:id) { SecureRandom.uuid }

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    @pricing = Legion::Settings[:llm][:pricing]
    Legion::Settings[:llm][:pricing] = { MatrixHelper::FAKE_MODEL => { input: 2.0, output: 4.0 } }
    allow(Legion::LLM::Audit).to receive(:emit_prompt) { |event| audits << event }
    allow(Legion::LLM::Audit).to receive(:emit_tools) { |event| tools << event }
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
  end

  after do
    Legion::Settings[:llm][:pricing] = @pricing
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def submit(stream: false, scenario: :text, path: '/v1/responses', **)
    question = 'list legionio tools'
    body = { model: MatrixHelper::FAKE_MODEL, stream: stream }
    if path == '/v1/responses'
      body[:input] = question
    else
      body[:messages] = [{ role: 'user', content: question }]
      body[:max_tokens] = 128
      body[:stream_options] = { include_usage: true } if stream && path == '/v1/chat/completions'
    end
    FakeProvider.with_scenario(scenario) do
      post path, Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json', 'HTTP_X_CLIENT_REQUEST_ID' => id,
                                         'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
    end
    expect(audits.size).to eq(1)
    expect(meters.size).to eq(1)
    expect(meters.first[:request_id]).to eq(audits.first[:request_id])
  end

  def accounting
    context = meters.first.fetch(:context_accounting)
    fields = %i[usage_by_submission reported_usage usage_complete estimated_cost_usd]
    expect(audits.first.fetch(:context_accounting).slice(*fields)).to eq(context.slice(*fields))
    context
  end

  [false, true].each do |stream|
    it "retains fleet identity, attempt count and path, stream=#{stream}" do
      Legion::Settings[:llm][:fleet][:dispatch][:enabled] = true
      SsotV3SnapshotFactory.reset!
      draft = SsotV3SnapshotFactory.offering_draft(
        model: MatrixHelper::FAKE_MODEL, tier: :fleet, supported: %i[chat stream_chat],
        capabilities: { streaming: :supported, tools: :supported }, context: 200_000, max_output: 16_384,
        metadata: { fleet_execution_contract: 'exact_offering_v1' }
      )
      SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: 'worker', callable: FakeProvider.adapter, drafts: [draft])
      reply = FakeProvider::Fixtures.text_response(MatrixHelper::FAKE_MODEL)
      expect(Legion::LLM::Fleet::Dispatcher).to receive(:dispatch).once.and_return(success: true, response: reply.to_h)
      submit(stream: stream)
      expect(last_response.status).to eq(200)
      [audits.first, meters.first].each do |event|
        expect(event).to include(tier: :fleet, provider_instance: :worker, dispatch_path: :fleet, route_attempts: 1)
        expect(event[:route_attempt_details]).to contain_exactly(include(dispatch_path: :fleet, status: :success))
      end
      expect(accounting[:usage_by_submission]).to contain_exactly(include(provider_instance: :worker, tier: :fleet, dispatch_path: :fleet))
    end
  end

  %w[/v1/responses /v1/chat/completions /v1/messages].each do |path|
    [false, true].each do |stream|
      it "accounts for both server tool rounds on #{path}, stream=#{stream}" do
        submit(path: path, stream: stream, scenario: :server_tool_legion)
        expect(last_response.status).to eq(200)
        expect(FakeProvider.calls.size).to eq(2)
        expect(tools.pop(timeout: 5)).to include(request_id: meters.first[:request_id])
        expected = { input_tokens: 13, output_tokens: 8, total_tokens: 21 }
        expect(meters.first).to include(expected.merge(cost_usd: 0.000058))
        expect(audits.first[:tokens]).to include(expected)
        expect(audits.first[:cost]).to include(estimated_usd: 0.000058)
        expect(accounting).to include(usage_complete: true, estimated_cost_usd: 0.000058, reported_usage: include(expected))
        expect(accounting[:usage_by_submission].map { |row| row[:tokens].values_at(:input_tokens, :output_tokens) }).to eq([[5, 3], [8, 5]])
        next unless path == '/v1/responses'

        wire = if stream
                 MatrixHelper.parse_sse(last_response.body).map(&:last).compact.find { |data| data[:type] == 'response.completed' }.fetch(:response)
               else
                 Legion::JSON.load(last_response.body)
               end
        expect(wire[:usage]).to include(input_tokens: 8, output_tokens: 5, total_tokens: 13)
      end
    end
  end

  it 'reconciles repeated and sparse cumulative stream updates without counting the returned response twice' do
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      initial = canonical::Usage.build(input_tokens: 12, cache_read_tokens: 1, cache_write_tokens: 2)
      output = canonical::Usage.build(output_tokens: 3, thinking_tokens: 2)
      emit.call(canonical::Chunk.usage_chunk(request_id: id, usage: initial))
      2.times { emit.call(canonical::Chunk.usage_chunk(request_id: id, usage: output)) }
      emit.call(canonical::Chunk.text_delta(request_id: id, delta: 'done'))
      emit.call(canonical::Chunk.done(request_id: id, usage: output, stop_reason: :end_turn))
      canonical::Response.build(text: 'done', model: MatrixHelper::FAKE_MODEL, usage: output, stop_reason: :end_turn)
    end
    submit(stream: true)
    expected = { input_tokens: 12, output_tokens: 3, total_tokens: 15, thinking_tokens: 2, cache_read_tokens: 1, cache_write_tokens: 2 }
    expect(meters.first).to include(expected)
    expect(audits.first[:tokens]).to include(expected)
    expect(accounting[:usage_by_submission].size).to eq(1)
  end

  it 'retains an earlier usage report when a successful terminal stream object reports nothing' do
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      usage = canonical::Usage.build(input_tokens: 12, output_tokens: 3)
      emit.call(canonical::Chunk.usage_chunk(request_id: id, usage: usage))
      emit.call(canonical::Chunk.text_delta(request_id: id, delta: 'done'))
      emit.call(canonical::Chunk.done(request_id: id, usage: canonical::Usage.build, stop_reason: :end_turn))
      canonical::Response.build(text: 'done', model: MatrixHelper::FAKE_MODEL, usage: canonical::Usage.build, stop_reason: :end_turn)
    end
    submit(stream: true)
    expect(meters.first).to include(input_tokens: 12, output_tokens: 3, total_tokens: 15)
    expect(accounting[:reported_usage]).to eq(input_tokens: 12, output_tokens: 3, total_tokens: 15)
  end

  it 'preserves measured zeros and does not fabricate missing counters or a cost' do
    allow(FakeProvider::Fixtures).to receive(:usage).and_return(canonical::Usage.build(input_tokens: 0))
    submit
    expect(meters.first).to include(input_tokens: 0)
    expect(meters.first.keys).not_to include(:output_tokens, :total_tokens, :cost_usd)
    expect(accounting).to include(usage_complete: false, reported_usage: { input_tokens: 0 })
    expect(accounting[:usage_by_submission].first[:tokens]).to eq(input_tokens: 0)
  end

  it 'retains the actual submitted lane when the provider returns no usage' do
    allow(FakeProvider::Fixtures).to receive(:usage).and_return(canonical::Usage.build)
    submit
    expect(meters.first.keys).not_to include(:input_tokens, :output_tokens, :total_tokens, :cost_usd)
    expect(accounting).to include(usage_complete: false, reported_usage: {})
    expect(accounting[:usage_by_submission].first).not_to have_key(:tokens)
  end

  it 'reports explicit all-zero usage as measured' do
    allow(FakeProvider::Fixtures).to receive(:usage).and_return(canonical::Usage.build(input_tokens: 0, output_tokens: 0))
    submit
    expect(meters.first).to include(input_tokens: 0, output_tokens: 0, total_tokens: 0)
    expect(accounting).to include(usage_complete: true, reported_usage: { input_tokens: 0, output_tokens: 0, total_tokens: 0 })
  end

  it 'does not estimate an execution price from the generic unknown-model fallback' do
    Legion::Settings[:llm][:pricing] = {}
    submit(scenario: :server_tool_legion)
    expect(meters.first).to include(total_tokens: 21)
    expect(meters.first).not_to have_key(:cost_usd)
    expect(accounting).not_to have_key(:estimated_cost_usd)
  end

  it 'keeps a measured first round when a later provider call fails without usage' do
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_wrap_original do |original, *args, **options|
      raise IOError, 'synthetic failure' if FakeProvider.calls.size == 2

      original.call(*args, **options)
    end
    submit(scenario: :server_tool_legion)
    expect(meters.first).to include(status: 'failed', input_tokens: 5, output_tokens: 3, total_tokens: 8)
    expect(meters.first).not_to have_key(:cost_usd)
    expect(accounting[:usage_complete]).to be(false)
    expect(accounting[:usage_by_submission].last).not_to have_key(:tokens)
  end

  it 'preserves each actual provider across escalation and leaves a missing submission unpriced' do
    factory = SsotV3SnapshotFactory
    draft = factory.offering_draft(model: MatrixHelper::FAKE_MODEL, tier: :local, supported: %i[chat stream_chat],
                                   capabilities: { streaming: :supported, tools: :supported }, context: 200_000, max_output: 16_384)
    factory.activate(provider_family: 'other', instance_id: 'another', callable: FakeProvider.adapter, drafts: [draft])
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_wrap_original do |original, *args, **options|
      raise Legion::Extensions::Llm::OverloadedError, 'synthetic overload' if FakeProvider.calls.size == 2

      original.call(*args, **options)
    end
    submit(scenario: :server_tool_legion)
    expect(last_response.status).to eq(200)
    expect(FakeProvider.calls.size).to eq(3)
    # The two eligible lanes have equal weights. The request seed can
    # legitimately choose either one first.
    rows = accounting.fetch(:usage_by_submission)
    lanes = rows.map { |row| row.values_at(:provider, :provider_instance) }
    expect(lanes.first).to eq(lanes[1])
    expect([lanes.first, lanes.last]).to contain_exactly(%i[fake test], %i[other another])
    expect(meters.first.values_at(:provider, :provider_instance)).to eq(lanes.last)
    [audits.first, meters.first].each do |event|
      expect(event).to include(tier: :local, provider_instance: lanes.last.last, dispatch_path: :direct, route_attempts: 3)
      expect(event[:route_attempt_details].map { |row| row.values_at(:provider, :provider_instance) }).to eq(lanes)
      expect(event[:route_attempt_details].map { |row| row[:status] }).to eq(%i[success failure success])
    end
    expect(meters.first).to include(input_tokens: 8, output_tokens: 5, total_tokens: 13)
    expect(meters.first).not_to have_key(:cost_usd)
    expect(audits.first[:tokens]).to include(total_tokens: 13)
    expect(accounting).to include(usage_complete: false, reported_usage: include(total_tokens: 21))
    expect(accounting).not_to have_key(:estimated_cost_usd)
    expect(rows.map { |row| row[:attempt_no] }).to eq([1, 2, 3])
    expect(rows.map { |row| row[:model] }.uniq).to eq([MatrixHelper::FAKE_MODEL])
    expect(rows[0]).to include(tokens: include(input_tokens: 5, output_tokens: 3), estimated_cost_usd: 0.000022)
    expect(rows[1].keys).not_to include(:tokens, :estimated_cost_usd)
    expect(rows[2]).to include(tokens: include(input_tokens: 8, output_tokens: 5), estimated_cost_usd: 0.000036)
    expect(tools.pop(timeout: 5)).to include(request_id: meters.first[:request_id])
  end

  it 'keeps the last submitted instance when a replacement cannot fit the tool result' do
    SsotV3SnapshotFactory.reset!
    Legion::Settings[:llm][:system_baseline] = nil
    # Keep the full fixture larger than the available dispatch budget.
    Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 12_000
    [['primary', 8192, 200], ['spare', 16_000, 100]].each do |instance, limit, weight|
      draft = SsotV3SnapshotFactory.offering_draft(
        model: MatrixHelper::FAKE_MODEL, tier: :direct, supported: %i[chat],
        capabilities: { tools: :supported }, context: limit, max_output: 256,
        weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }, base_weight: weight
      )
      SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: instance, callable: FakeProvider.adapter, drafts: [draft])
    end
    expect(MatrixHelper::FakeLegionEcho).to receive(:call).once.and_return('x' * 12_000)
    submit(path: '/v1/chat/completions', scenario: :server_tool_legion)
    expect(last_response.status).to eq(400)
    expect(FakeProvider.calls.size).to eq(1)
    [audits.first, meters.first].each do |event|
      expect(event).to include(status: 'failed', provider_instance: :primary, route_attempts: 1)
    end
    expect(accounting[:usage_by_submission]).to contain_exactly(include(provider_instance: :primary))
  end
end
