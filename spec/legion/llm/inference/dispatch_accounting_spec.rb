# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/inference/audit_publisher'
require 'legion/llm/inference/steps/metering'

RSpec.describe Legion::LLM::Inference::Executor, 'dispatch accounting' do
  let(:request) { Legion::LLM::Inference::Request.build(messages: [{ role: :user, content: 'Check the reading.' }]) }
  let(:attempts) do
    [{ status: :failure, tier: :fleet, dispatch_path: :fleet, provider_instance: 'worker' },
     { status: :success, tier: :cloud, dispatch_path: :direct, provider_instance: 'secondary' }]
  end

  it 'isolates default metering across resets, including background publishers' do
    test_home = Dir.home
    expect(File.basename(test_home)).to start_with('legion-llm-spec-')
    original = Legion::LLM::Metering.spool_file_path
    expect(original).to start_with("#{test_home}/")
    Legion::Settings.reset!
    Legion::LLM::Settings.register_defaults!
    expect(Thread.new { Legion::LLM::Metering.spool_file_path }.value).to eq(original)
  end

  it 'reports the actual final path on both event streams and keeps tier independent' do
    executor = described_class.new(request)
    executor.instance_variable_set(:@resolved_provider, :example)
    executor.instance_variable_set(:@resolved_instance, :secondary)
    executor.instance_variable_set(:@resolved_model, 'reader')
    executor.instance_variable_set(:@resolved_tier, :cloud)
    executor.audit[:'routing:provider_selection'] = { data: { tier: :fleet } }
    attempts.first.merge!(failure_reason: 'provider error body', selected_lane: { private: 'local only' })
    executor.instance_variable_set(:@route_attempts, attempts)
    executor.send(:publish_tool_audit, 'call-a', 'compare', 'short', false, 1, Time.now, Time.now)
    allow(executor).to receive(:flush_deferred_tool_audits)
    usage = Legion::Extensions::Llm::Canonical::Usage.build(input_tokens: 110, output_tokens: 17, thinking_tokens: 11, cache_read_tokens: 80, cache_write_tokens: 7)
    executor.instance_variable_set(:@extracted_tokens, usage)
    response = Legion::LLM::Inference::Response.build(
      request_id: request.id, conversation_id: 'conversation', message: { role: :assistant, content: 'ok' },
      routing: executor.send(:build_response_routing), tokens: executor.send(:build_response_tokens)
    )
    prompt = Legion::LLM::Inference::AuditPublisher.build_event(request: request, response: response)
    metering = nil
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| metering = event }
    executor.send(:step_metering)

    expect(metering).to include(tier: :cloud, provider_instance: :secondary, route_attempts: 2, dispatch_path: :direct,
                                cache_read_tokens: 80, cache_write_tokens: 7, total_tokens: 127, tool_call_ids: ['call-a'])
    expect(prompt).to include(tier: :cloud, provider_instance: :secondary, route_attempts: 2, dispatch_path: :direct, route_attempt_details: attempts)
    expect(metering[:route_attempt_details]).to eq([attempts.first.except(:failure_reason, :selected_lane), attempts.last])
    expect(Legion::JSON.dump(metering[:route_attempt_details])).not_to include('provider error body', 'local only')
    expect(prompt[:tokens]).to include(cache_read_tokens: 80, cache_write_tokens: 7, total: 127)
  end

  it 'does not manufacture a dispatch path from a cloud tier without an attempt' do
    response = Legion::LLM::Inference::Response.build(request_id: request.id, conversation_id: 'conv', message: { role: :assistant, content: 'ok' }, routing: { tier: :cloud })
    audit = Legion::LLM::Inference::AuditPublisher.build_event(request: request, response: response)
    expect(audit[:dispatch_path]).to be_nil
    expect(audit[:route_attempts]).to eq(0)
  end

  it 'preserves the Fleet dispatch path for string-keyed attempt metadata' do
    routing = { 'tier' => 'fleet', 'route_attempts' => [{ 'dispatch_path' => 'fleet' }] }
    response = Legion::LLM::Inference::Response.build(request_id: request.id, conversation_id: 'conv', message: { role: :assistant, content: 'ok' }, routing: routing)
    audit = Legion::LLM::Inference::AuditPublisher.build_event(request: request, response: response)
    expect(audit).to include(dispatch_path: 'fleet', route_attempts: 1)
  end

  it 'keeps the actual tier for each attempt when a retry changes routes' do
    executor = described_class.new(request)
    %i[local cloud].each do |tier|
      executor.instance_variable_set(:@resolved_tier, tier)
      executor.send(:record_route_attempt, dispatch_path: :direct, operation: :chat, status: :failure, idempotency_key: tier.to_s, selected_lane: nil)
    end
    expect(executor.send(:build_response_routing)[:route_attempts].map { |row| row[:tier] }).to eq(%i[local cloud])
  end

  it 'preserves totals and route metadata in string-keyed completion hooks' do
    hook = Legion::LLM::Metering
    reply = { 'routing' => { 'tier' => 'cloud', 'instance' => 'two', 'route_attempts' => [{ 'dispatch_path' => 'direct' }] },
              'usage'   => { 'input_tokens' => 9, 'output_tokens' => 5, 'thinking_tokens' => 2, 'cache_read_tokens' => 7, 'cache_write_tokens' => 1 } }
    expect(hook.extract_usage(reply)).to include(input_tokens: 9, output_tokens: 5, thinking_tokens: 2, cache_read_tokens: 7, cache_write_tokens: 1)
    expect(hook.extract_route_attempts(reply)).to eq(1)
    expect(hook.extract_dispatch_path(reply)).to eq('direct')
    expect(hook.extract_provider_instance(reply)).to eq('two')
    expect(hook.extract_tier(reply)).to eq('cloud')
    expect(hook.extract_route_attempts(route_attempts: 3)).to eq(3)
  end
end
