# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/inference/audit_publisher'

RSpec.describe Legion::LLM::Inference::Executor, 'server tool receipts' do
  let(:request) do
    Legion::LLM::Inference::Request.build(
      conversation_id: 'one', messages: [{ role: :user, content: 'Check the schedule.' }],
      caller: { requested_by: { type: :human, id: 'human-one' } }
    )
  end
  let(:executor) { described_class.new(request) }
  let(:events) { [] }
  let(:args) { { max_turns: 6, participants: [{ model: 'north' }, { lane_id: 'route' }], nested: [{ password: 'hide-me' }] } }

  before do
    allow(Concurrent::Promises).to receive(:future) { |&job| job.call }
    allow(Legion::LLM::Audit).to receive(:emit_tools) { |event| events << event }
  end

  def execute_tool
    tool = Legion::Extensions::Llm::Canonical::ToolCall.build(id: 'a', name: 'compare', arguments: args)
    executor.send(:emit_tool_call_event, tool, 1, source: { type: :registry }, metadata: { mcp_server_label: 'legion' })
    executor.send(:emit_tool_result_event, 'long reply')
    executor.send(:flush_deferred_tool_audits)
    events.last
  ensure
    %i[legion_current_tool_call_id legion_current_tool_history_index legion_current_tool_name legion_current_tool_started_at].each do |key|
      Thread.current[key] = nil
    end
  end

  it 'publishes sanitized arguments, execution order and provenance without changing canonical history' do
    Legion::Settings.with_overlay(llm: { compliance: { tool_audit_result_max_chars: 4 } }) do
      event = execute_tool
      expect(event).to include(request_id: request.id, result: 'long')
      expect(event[:tool_call]).to include(id: 'a', index: 1, source: { type: :registry, server: 'legion' }, status: :success,
                                           arguments: args.merge(nested: [{ password: '[REDACTED]' }]),
                                           result_chars: 10, result_truncated: true, result_sha256: Digest::SHA256.hexdigest('long reply'))
      expect(executor.send(:response_tool_calls).first.result).to eq('long reply')
      expect(executor.send(:response_tool_calls).first.arguments.dig(:nested, 0, :password)).to eq('hide-me')
      expect(Legion::JSON.dump(event)).not_to include('hide-me')
    end
  end

  it 'masks both prompt audit copies of tool arguments and preserves the execution data' do
    execute_tool
    timeline = [{ key: 'tool:execute:compare', data: { arguments: args } }]
    response = Legion::LLM::Inference::Response.build(
      request_id: request.id, conversation_id: 'one', message: { role: :assistant, content: 'accepted' },
      tools: executor.send(:response_tool_calls), timeline: timeline
    )
    prompt = Legion::LLM::Inference::AuditPublisher.build_event(request: request, response: response)
    expect(prompt.dig(:tools_used, 0, :arguments, :nested, 0, :password)).to eq('[REDACTED]')
    expect(prompt.dig(:timeline, 0, :data, :arguments, :nested, 0, :password)).to eq('[REDACTED]')
    expect(timeline.first.dig(:data, :arguments, :nested, 0, :password)).to eq('hide-me')
  end

  it 'preserves separate results for repeated calls of the same tool in a mixed response' do
    calls = %w[first second].map do |id|
      Legion::Extensions::Llm::Canonical::ToolCall.build(id: id, name: 'history', arguments: { page: id }, source: :registry)
    end
    entries = calls.map { |call| { tool_call_id: call.id, tool_name: call.name, result: "page #{call.id}", typed_call: call } }
    executor.instance_variable_set(:@pending_tool_history, entries)
    allow(executor).to receive(:client_passthrough_tool_call?).and_return(false)
    result = Legion::Extensions::Llm::Canonical::Response.build(tool_calls: calls)
    projected = executor.send(:client_passthrough_tool_loop_result, result, [], 1)
    expect(projected.tool_calls.map(&:result)).to eq(['page first', 'page second'])
    expect(executor.send(:pending_tool_call_data, 'second', 'history')[:result]).to eq('page second')
    expect(executor.send(:pending_tool_call_data, 'missing', 'history')).to eq({})
  end

  it 'audits client handoff without publishing a fabricated success, result or history entry' do
    call = Legion::Extensions::Llm::Canonical::ToolCall.build(id: 'job', name: 'report', arguments: { page: 2 })
    result = Legion::Extensions::Llm::Canonical::Response.build(tool_calls: [call])
    allow(executor).to receive(:client_passthrough_tool_call?).and_return(true)
    replies = []
    executor.tool_event_handler = ->(event) { replies << event }
    executor.send(:client_passthrough_tool_loop_result, result, [call], 1)
    executor.send(:flush_deferred_tool_audits)
    expect(events.size).to eq(1)
    expect(events.first[:tool_call]).to include(id: 'job', source: { type: :client }, status: :pending, arguments: { page: 2 })
    expect(events.first[:tool_call]).not_to have_key(:finished_at)
    expect(events.first).not_to have_key(:result)
    expect(replies.map { |event| event[:type] }).to eq([:tool_call])
    expect(executor.instance_variable_get(:@pending_tool_history)).to be_empty
  end

  it 'does not turn a false tool result into an empty object' do
    expect(executor.send(:native_tool_result_content, { status: :success, result: false })).to eq('false')
  end

  it 'keeps argument and result content out of restricted tool events' do
    request_with_privacy = request.with(classification: { level: :restricted })
    executor.instance_variable_set(:@request, request_with_privacy)
    event = execute_tool
    expect(event[:tool_call]).to include(id: 'a', status: :success)
    expect(event[:tool_call]).not_to have_key(:arguments)
    expect(event).not_to have_key(:result)
    expect(executor.send(:tool_conversation_scope)).to be_nil
  end

  it 'keeps separate native callers, tenants and conversations isolated and restores nested execution state on error' do
    original = executor.send(:tool_conversation_scope)
    expect(original).to match(/\A[a-f0-9]{64}\z/)
    overlapping = [request.with(conversation_id: 'two'), request.with(caller: request.caller.merge(tenant_id: 'foreign')),
                   request.with(caller: { requested_by: { id: 'human-two' } })]
    expect(overlapping.map { |input| described_class.new(input).send(:tool_conversation_scope) }).not_to include(original)
    expect(described_class.new(request.with(caller: nil)).send(:tool_conversation_scope)).to be_nil
    previous = Thread.current[:legion_current_tool_scope]
    Thread.current[:legion_current_tool_scope] = 'outer'
    tool = Legion::Extensions::Llm::Canonical::ToolCall.build(id: 'outer', name: 'compare')
    allow(executor).to receive(:find_tool_source) do
      expect(Thread.current[:legion_current_tool_scope]).to eq(original)
      raise ArgumentError, 'invalid call'
    end
    expect { executor.send(:dispatch_native_tool_call, tool, 1) }.to raise_error(ArgumentError, 'invalid call')
    expect { executor.send(:dispatch_native_tool_call, {}, 1) }.to raise_error(ArgumentError, /Canonical::ToolCall/)
    expect(Thread.current[:legion_current_tool_scope]).to eq('outer')
  ensure
    Thread.current[:legion_current_tool_scope] = previous
  end
end
