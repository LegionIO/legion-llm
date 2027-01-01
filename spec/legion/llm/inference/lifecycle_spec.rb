# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::Executor, 'native inference lifecycle', :ssot_v3 do
  let(:request) do
    Legion::LLM::Inference::Request.build(
      messages: [{ role: :user, content: 'Read the instrument.' }],
      tools: [], tool_choice: { mode: :none }, stream: RSpec.current_example.metadata[:streaming] == true,
      caller: { source: 'helios', requested_by: { type: :system, identity: 'service:reader' } }
    )
  end
  let(:executor) { described_class.new(request) }
  let(:logs) { [] }

  before do
    Legion::Settings[:llm][:router][:max_attempts] = 1 if RSpec.current_example.metadata[:single_attempt]
    stub_native_provider(content: 'Reading complete.')
    allow(executor.log).to receive(:unknown) { |message = nil, &block| logs << (message || block.call) }
  end

  def lifecycle(action)
    logs.grep(/\[llm\]\[inference\] action=#{action} /)
  end

  it 'logs one service start and completed outcome with current usage and route' do
    executor.call
    expect(lifecycle('start').size).to eq(1)
    expect(lifecycle('complete').size).to eq(1)
    expect(lifecycle('complete').first).to include('helios', 'end_turn', 'usage_by_submission', 'physical_submissions', 'elapsed_ms')
  end

  it 'leaves successful preflight open and completes its stream once', :streaming do
    executor.stream_preflight!
    expect(lifecycle('start').size).to eq(1)
    expect(lifecycle('complete')).to be_empty
    response = executor.call_stream { |_chunk| nil }
    expect(lifecycle('start').size).to eq(1)
    expect(lifecycle('complete').size).to eq(1)
    expect(response.audit[:effective_input].size).to eq(1)
    expect(response.audit[:effective_input].last[:outcome]).to eq(:callable_completed)
  end

  it 'retains the captured settings limit when the raw routing field is absent', :single_attempt do
    expect(request.routing).not_to have_key(:maximum_attempts)
    Legion::Settings[:llm][:router][:max_attempts] = 3
    response = executor.call_responses
    expect(response.audit[:execution_policy]).to include(maximum_router_attempts: 1, physical_submissions: nil)
    expect(lifecycle('complete').size).to eq(1)
  end

  it 'uses the trusted limit when raw routing disagrees' do
    bound = Legion::LLM::Routing::HeaderConstraints.from_internal(maximum_attempts: 1, settings_snapshot: request.routing_settings_snapshot)
    conflicting = request.with(trusted_constraints: bound, routing: request.routing.merge(maximum_attempts: 2))
    policy = described_class.new(conflicting).call.audit.fetch(:execution_policy)
    expect(policy).to include(maximum_router_attempts: 1, callable_invocations: 1, physical_submissions: nil)
    expect(policy[:trusted_constraints][:maximum_attempts]).to eq(1)
  end

  it 'logs no-block delegation once' do
    executor.call_stream
    expect(lifecycle('start').size).to eq(1)
    expect(lifecycle('complete').size).to eq(1)
  end

  it 'reports unsubmitted denial and preserves the native exception' do
    Legion::Extensions::Llm::Inventory::Registry.reset!
    expect { executor.call }.to raise_error(Legion::LLM::Errors::RoutingRejected)
    expect(lifecycle('complete').size).to eq(1)
    expect(lifecycle('complete').first).to include('unsubmitted_error', 'RoutingRejected')
  end

  it 'keeps consumer disconnect uncertain rather than counting delivery', :streaming do
    executor.stream_preflight!
    expect { executor.call_stream { |_chunk| raise IOError, 'client disconnected' } }.to raise_error(IOError, 'client disconnected')
    expect(lifecycle('complete').size).to eq(1)
    expect(lifecycle('complete').first).to include('uncertain', 'IOError')
  end
end
