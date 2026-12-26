# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp/client/pool'
require 'legion/llm/inference/executor'
require 'legion/llm/tools/mcp_execution'

RSpec.describe Legion::LLM::Inference::Executor, 'registry-owned tool names' do
  let(:registry) { Legion::Settings::Extensions }
  let(:prefix) { "sample_#{'x' * 57}" }
  let(:long) { %w[alpha beta gamma].map { |suffix| "#{prefix}_#{suffix}" } }
  let(:literal) { Legion::MCP::ToolNames.sanitize(name: long.first) }
  let(:raw) { [*long, prefix, literal, 'sample.read', 'sample_read', 'other_report'] }
  let(:rows) do
    raw.map.with_index do |name, index|
      field = "field#{index}"
      schema = { type: 'object', properties: { field.to_sym => { type: 'string' } }, required: [field] }
      { name: name, description: field, input_schema: schema, tool_class: Class.new, extension: 'lex-sample',
        runner: 'reports', deferred: false, dispatch_type: :class_call }
    end
  end
  let(:names) { Legion::MCP::ToolNames.assign(entries: rows) }

  before do
    allow(registry).to receive(:tools) { rows }
    allow(registry).to receive(:find_tool) { |query| rows.find { |row| row[:name] == query } }
  end

  def executor(requested: [], **)
    request = Legion::LLM::Inference::Request.build(messages: ['Inspect reports'], metadata: { requested_tools: requested })
    described_class.new(request)
  end

  it 'preserves eight distinct names, input schemas and targets across registration order' do
    expect(names.values.uniq.size).to eq(8)
    2.times do
      run = executor
      offered = run.send(:native_dispatch_tools)
      rows.each do |row|
        name = names.fetch(row.fetch(:name))
        definition = offered.fetch(name.to_sym)
        expect(definition).to be_a(Legion::Extensions::Llm::Canonical::ToolDefinition)
        expect(definition.parameters[:required]).to eq([row.fetch(:description)])
        expect(run.send(:find_tool_source, name)[:tool_class]).to equal(row[:tool_class])
        expect(run.send(:normalize_native_tool_choice, row[:name])).to eq(name)
      end
      rows.reverse!
    end
  end

  it 'resolves one deferred tool by its original or advertised name without selecting the other spelling' do
    rows.each { |row| row[:deferred] = true }
    names.each do |original, name|
      [original, name].each do |request|
        tools = executor(requested: [request]).send(:native_dispatch_tools)
        expect(tools.keys.map(&:to_s) & names.values).to eq([name])
      end
    end
  end

  it 'preserves remote provenance and stops if the selected registration changes' do
    entry = rows.first
    entry.merge!(tool_class: nil, dispatch_type: :mcp_remote, source: :mcp_remote, extension: 'mcp:fixture')
    remote = double('local stand-in')
    allow(Legion::MCP::Client::Pool).to receive(:all_tools).and_return([entry])
    expect(Legion::MCP::Client::Pool).to receive(:connection_for).with('fixture').once.and_return(remote)
    expect(remote).to receive(:call_tool).with(name: long.first, arguments: { field0: 'sample' }).once
                                         .and_return(content: [{ text: 'expected' }])
    run = executor
    run.send(:step_tool_discovery)
    name = names.fetch(long.first)
    definition = run.send(:native_dispatch_tools).fetch(name.to_sym)
    source = run.send(:find_tool_source, name)
    expect(source).to include(type: :mcp, server: 'fixture', registry_name: long.first)
    call = { id: 'one', name: name, arguments: { field0: 'sample' } }
    dispatch = -> { Legion::LLM::Tools::MCPExecution.dispatch(tool_call: call, source: source, definition: definition) }
    expect(dispatch.call).to include(status: :success, result: 'expected')
    entry[:extension] = 'mcp:replacement'
    expect(dispatch.call).to include(status: :error)
    rows.shift
    expect(dispatch.call).to include(status: :error)
  end
end
