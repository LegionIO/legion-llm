# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../support/tool_registry'

RSpec.describe Legion::LLM::Inference::Executor, tool_registry: true do
  let(:tool_definition) do
    Legion::LLM::Types::ToolDefinition.build(name: 'my_tool', description: 'My tool')
  end

  let(:request_with_tools) do
    Legion::LLM::Inference::Request.build(
      messages: [{ role: :user, content: 'use a tool' }],
      tools:    [tool_definition],
      routing:  { provider: :anthropic, model: 'claude-opus-4-6' }
    )
  end

  let(:request_empty_tools) do
    Legion::LLM::Inference::Request.build(
      messages: [{ role: :user, content: 'no tools please' }],
      tools:    [],
      routing:  { provider: :anthropic, model: 'claude-opus-4-6' }
    )
  end

  context 'when a retry selects a provider without tools', :ssot_v3 do
    [false, true].each do |stream|
      it "reconciles only the final catalogue and keeps the earlier injection event, stream=#{stream}" do
        sent = []
        { 'first' => :supported, 'second' => :unsupported }.each do |name, support|
          responder = lambda do |_operation, arguments, options, emit|
            sent << [arguments.first, options.fetch(:tools, {}).size]
            raise Legion::Extensions::Llm::OverloadedError.new(nil, 'busy') if name == 'first'

            reply = native_dispatch_result(content: 'Ready.')
            if emit
              chunk = Legion::Extensions::Llm::Canonical::Chunk
              emit.call(chunk.text_delta(request_id: 'retry', delta: reply.text))
              emit.call(chunk.done(request_id: 'retry', stop_reason: reply.stop_reason, usage: reply.usage))
            end
            reply
          end
          activate(provider_family: 'vllm', instance_id: name, callable: SsotV3SnapshotFactory::FactoryCallable.new(responder: responder),
                   drafts: [offering_draft(model: 'fixture-model', tier: :local, supported: %i[chat stream_chat count_tokens],
                                           capabilities: { tools: support, streaming: :supported, thinking: :supported }, context: 200_000, max_output: 16_384)])
        end
        request = Legion::LLM::Inference::Request.build_for_test(
          routing_seed: '00000000000000000000000000000003', routing: { maximum_attempts: 3 }, stream: stream,
          messages: [{ role: :user, content: 'Check the schedule.' }], tools: [], tool_choice: { mode: :auto },
          caller: { requested_by: { type: :service, identity: 'fixture' } }
        )
        run = described_class.new(request)
        result = stream ? run.call_stream { |_| nil } : run.call
        expect(sent.map(&:last)).to match([be_positive, 0])
        accounting = result.audit.fetch(:context_accounting)
        expect(accounting[:events].count { |event| event[:event_type] == :tools_injected }).to eq(1)
        expect(accounting[:counts][:tool_definition_count]).to eq(0)
        expect(accounting[:tokens][:tool_definition_estimated_tokens]).to eq(0)
        expect(accounting[:tokens][:final_context_estimated_tokens]).to eq(Legion::LLM::Inference::ContextAccounting.estimate_message_tokens(sent.last.first))
      end
    end
  end

  context 'when a continuation retries after a batch of local tools', :ssot_v3 do
    [false, true].each do |stream|
      it "projects a bounded result per call, preserving receipts and original history, stream=#{stream}" do
        Legion::Settings[:llm][:tools][:result_max_dispatch_chars] = 64
        Legion::Settings[:llm][:context_curation][:enabled] = false
        executions = []
        outputs = %w[one two].map { |id| "#{id}:#{'界🌎' * 18_000}:end" }
        tools = outputs.each_with_index.map do |output, index|
          tool = Class.new do
            define_singleton_method(:call) do |**|
              executions << index
              output
            end
          end
          { name: "read_#{index}", deferred: false, extension: 'lex-sample', runner: 'checks', tool_class: tool }
        end
        register_tool_entries(tools)
        calls = tools.map.with_index { |entry, index| { id: "call_#{index}", name: entry[:name], arguments: {} } }
        dispatched = []
        responder = lambda do |_op, args, _options, emit|
          dispatched << args.first.dup
          raise Legion::Extensions::Llm::OverloadedError.new(nil, 'fixture') if dispatched.size == 2

          reply = dispatched.one? ? native_dispatch_result(content: '', tool_calls: calls) : native_dispatch_result(content: 'Finished.')
          if emit
            emitter = Legion::Extensions::Llm::Canonical::Chunk
            reply.tool_calls.each_with_index do |call, index|
              emit.call(emitter.tool_call_delta(request_id: 'test', tool_call: { name: call.name, id: call.id, index: index, arguments: '{}' }))
            end
            emit.call(emitter.text_delta(request_id: 'test', delta: reply.text)) unless reply.text.empty?
            emit.call(emitter.done(request_id: 'test', stop_reason: reply.stop_reason, usage: reply.usage))
          end
          reply
        end
        %w[first second].each do |name|
          activate(provider_family: 'vllm', instance_id: name, callable: SsotV3SnapshotFactory::FactoryCallable.new(responder: responder),
                   drafts: [offering_draft(model: SSOT_TEST_MODEL, tier: :direct, supported: %i[chat stream_chat count_tokens],
                                           capabilities: { tools: :supported, streaming: :supported }, context: 200_000, max_output: 16_384)])
        end
        id = SecureRandom.uuid
        input = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'Check both records.' }], conversation_id: id,
          tools: [], tool_choice: { mode: :auto }, tokens: { max: 512 }, stream: stream
        )
        run = described_class.new(input)
        run.stream_preflight! if stream
        result = stream ? run.call_stream { |_| nil } : run.call
        expect(result.message[:content]).to eq('Finished.')
        expect(executions).to eq([0, 1])
        expect(dispatched.size).to eq(3)
        dispatched.drop(1).each do |rows|
          first, second = rows.last(2)
          expect([first, second].map(&:tool_call_id)).to eq(%w[call_0 call_1])
          [first, second].each_with_index do |row, index|
            expect(row.text).to start_with("#{outputs[index][0, 64]}\n\n[TRUNCATED:")
            expect(row.text).to be_valid_encoding
          end
        end
        expect(result.tools.map(&:result)).to eq(outputs)
        rows = Legion::LLM::Inference::Conversation.messages(id)
        expect(rows.filter_map { |row| row[:content] if row[:role] == :tool }).to eq(outputs)
      end
    end
  end

  describe '#native_tool_definitions' do
    before do
      allow(Legion::LLM::Tools::Special).to receive(:python_available?).and_return(false)
      allow(Legion::LLM::Tools::Special).to receive(:ruby_path).and_return('/usr/bin/ruby')
    end

    it 'pins the Legion special tool inventory before all other tools' do
      register_tool_entries([{ name: 'registry_tool', description: 'Registry tool', input_schema: {}, deferred: false }])

      executor = described_class.new(request_with_tools)
      names = executor.send(:native_tool_definitions).map(&:name)

      expect(names.first).to eq(Legion::LLM::Tools::Special::LIST_SPECIAL_TOOLS_NAME)
      expect(names.index('ruby')).to be < names.index('my_tool')
      expect(names.index('my_tool')).to be < names.index('registry_tool')
    end

    it 'routes each long registry name to its own MCP handler, including a valid name equal to their former prefix' do
      prefix = 'x' * Legion::LLM::Types::TOOL_NAME_MAX_LENGTH
      calls = []
      names = ["#{prefix}_read", "#{prefix}_describe", prefix]
      entries = names.map do |name|
        handler = Class.new do
          define_singleton_method(:call) do |**|
            calls << name
            "Completed #{name}."
          end
        end
        { name: name, extension: 'lex-probe', runner: 'checks', tool_class: handler, deferred: false }
      end
      register_tool_entries(entries)
      executor = described_class.new(request_empty_tools)
      tools = executor.send(:native_dispatch_tools)
      aliases = names.map { |name| Legion::LLM::Types::ToolDefinition.sanitize_tool_name(name) }
      expect(aliases.uniq.size).to eq(3)
      expect(aliases.last).to eq(prefix)
      aliases.each_with_index do |name, index|
        definition = tools.fetch(name.to_sym)
        source = executor.send(:find_tool_source, name)
        expect(source[:tool_class]).to equal(entries[index][:tool_class])
        result = Legion::LLM::Tools::MCPExecution.dispatch(
          tool_call: { id: "call-#{index}", name: name, arguments: {} }, source: source, definition: definition
        )
        expect(result).to include(status: :success, result: "Completed #{names[index]}.")
      end
      expect(calls).to eq(names)
    end

    it 'uses one stable provider name for a requested deferred entry and a forced choice' do
      name = "legion.#{'deferred_' * 9}read"
      short = Legion::LLM::Types::ToolDefinition.sanitize_tool_name(name)
      register_tool_entries([{ name: name, extension: 'lex-probe', runner: 'reports', function: 'read', deferred: true }])
      [name, short].each do |requested|
        request = request_empty_tools.with(metadata: { requested_tools: [requested] }, tool_choice: { type: :tool, name: name })
        executor = described_class.new(request)
        expect(executor.send(:native_dispatch_tools).fetch(short.to_sym).source).to include(function: 'read')
        expect(executor.send(:native_tool_prefs)).to include(choice: short)
        expect(request.tool_choice[:name]).to eq(name)
      end
    end

    it 'injects python and pip defaults when Legion Python is available' do
      allow(Legion::LLM::Tools::Special).to receive(:python_available?).and_return(true)
      allow(Legion::LLM::Tools::Special).to receive(:python_path).and_return('/legion/python/bin/python3')
      allow(Legion::LLM::Tools::Special).to receive(:pip_path).and_return('/legion/python/bin/pip')

      executor = described_class.new(request_empty_tools)
      names = executor.send(:native_tool_definitions).map(&:name)

      expect(names).to include('python', 'pip')
    end

    context 'when @request.tools is a non-empty array' do
      it 'includes request tools as native definitions' do
        executor = described_class.new(request_with_tools)
        expect(executor.send(:native_tool_definitions).map(&:name)).to include('my_tool')
      end

      it 'skips non-executable client tools when passthrough is explicitly disabled' do
        client_tool = Legion::LLM::Types::ToolDefinition.build(
          name:        'client_shell',
          description: 'Client shell',
          source:      { type: :client, executable: false }
        )
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use client shell' }],
          tools:    [client_tool],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { client_tool_passthrough: false }
        )

        executor = described_class.new(request)

        expect(executor.send(:native_tool_definitions).map(&:name)).not_to include('client_shell')
      end

      it 'passes through non-executable client tools by default' do
        client_tool = Legion::LLM::Types::ToolDefinition.build(
          name:        'client_shell',
          description: 'Client shell',
          source:      { type: :client, executable: false }
        )
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use client shell' }],
          tools:    [client_tool],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' }
        )

        executor = described_class.new(request)

        expect(executor.send(:native_tool_definitions).map(&:name)).to include('client_shell')
      end

      it 'includes non-executable client tools when passthrough is explicitly enabled' do
        client_tool = Legion::LLM::Types::ToolDefinition.build(
          name:        'client_shell',
          description: 'Client shell',
          source:      { type: :client, executable: false }
        )
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use client shell' }],
          tools:    [client_tool],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { client_tool_passthrough: true }
        )

        executor = described_class.new(request)

        expect(executor.send(:native_tool_definitions).map(&:name)).to include('client_shell')
      end

      it 'includes non-executable client tools when the setting is enabled' do
        Legion::Settings[:llm][:tools][:trigger][:client_tool_passthrough] = true
        client_tool = Legion::LLM::Types::ToolDefinition.build(
          name:        'client_shell',
          description: 'Client shell',
          source:      { type: :client, executable: false }
        )
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use client shell' }],
          tools:    [client_tool],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' }
        )

        executor = described_class.new(request)

        expect(executor.send(:native_tool_definitions).map(&:name)).to include('client_shell')
      end

      it 'still injects registry tools when client and server tools are mixed' do
        register_tool_entries([{ name: 'registry_tool', description: 'Registry tool', input_schema: {}, deferred: false }])

        client_tool = Legion::LLM::Types::ToolDefinition.build(
          name:        'client_shell',
          description: 'Client shell',
          source:      { type: :client, executable: false }
        )
        server_tool = Legion::LLM::Types::ToolDefinition.build(
          name:        'registry_style_tool',
          description: 'Server style tool',
          source:      { type: :extension, extension: 'sample_extension', runner: 'tools' }
        )
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'mixed tools' }],
          tools:    [client_tool, server_tool],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' }
        )

        executor = described_class.new(request)

        names = executor.send(:native_tool_definitions).map(&:name)
        expect(names).to include('client_shell', 'registry_style_tool', 'registry_tool')
      end

      it 'resolves registry-backed tool definitions even when source says non-executable client' do
        resolved_tool_class = Class.new do
          def self.call(*); end
        end

        register_tool_entries([{ name: 'registry_lookup', description: 'Registry lookup',
                                 input_schema: {}, tool_class: resolved_tool_class, deferred: true }])

        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'lookup from registry' }],
          tools:    [{ name: 'registry_lookup', description: 'Registry lookup', parameters: {}, source: { type: :client, executable: false } }],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' }
        )

        executor = described_class.new(request)
        definitions = executor.send(:native_tool_definitions)
        lookup = definitions.find { |definition| definition.name == 'registry_lookup' }

        expect(lookup.source[:type]).to eq(:registry)
        expect(lookup.source[:tool_class]).to eq(resolved_tool_class)
      end

      it 'resolves sanitized LegionIO client-shaped tools back to dotted registry tools' do
        register_tool_entries([{ name: 'legion.microsoft_teams_create_chain', description: 'Create a Teams chain',
                                 input_schema: {}, extension: 'lex-microsoft_teams', runner: 'chains',
                                 function: 'create_chain', deferred: true }])

        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'create a chain' }],
          tools:    [{
            name:        'legion_microsoft_teams_create_chain',
            description: 'Create a Teams chain',
            parameters:  {},
            source:      { type: :client, executable: false, raw_name: 'legion.microsoft_teams_create_chain' }
          }],
          routing:  { provider: :vllm, model: 'qwen3.6-27b' },
          metadata: { client_tool_passthrough: true }
        )

        executor = described_class.new(request)
        definitions = executor.send(:native_tool_definitions)
        tool = definitions.find { |definition| definition.name == 'legion_microsoft_teams_create_chain' }

        expect(tool.source).to include(type: :extension, lex: 'lex-microsoft_teams', runner: 'chains', function: 'create_chain')
      end

      it 'treats all-client tool requests as client passthrough but still injects pinned special tools' do
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'no registry tool' }],
          tools:    [{ name: 'local_client_only', description: 'Client tool', parameters: {}, source: { type: :client, executable: false } }],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { client_tool_passthrough: true }
        )

        executor = described_class.new(request)
        definitions = executor.send(:native_tool_definitions)
        names = definitions.map(&:name)

        # Client tool is present
        expect(names).to include('local_client_only')
        # Pinned special tools are always injected alongside
        expect(names).to include('legion_list_special_tools')
      end

      it 'injects registry tools alongside client tools regardless of passthrough mode' do
        register_tool_entries([{ name: 'registry_tool', description: 'Registry tool', input_schema: {}, deferred: false }])

        client_tool = Legion::LLM::Types::ToolDefinition.build(
          name:        'client_shell',
          description: 'Client shell',
          source:      { type: :client, executable: false }
        )
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'client-only tools' }],
          tools:    [client_tool],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { client_tool_passthrough: true }
        )

        executor = described_class.new(request)
        names = executor.send(:native_tool_definitions).map(&:name)

        # Both client tools and pinned special tools are present
        expect(names).to include('client_shell')
        expect(names).to include('legion_list_special_tools')
      end

      it 'filters explicitly enabled passthrough client tools with the default blacklist' do
        tools = ['sudo', 'git', 'ls', 'grep', 'legion', 'legionio', 'legionio do', 'legionio/legion',
                 'legionio_do', 'computer_use_session', 'plugin__aithena__recall',
                 'plugin__cron__run_now'].map do |name|
          Legion::LLM::Types::ToolDefinition.build(
            name:        name,
            description: "#{name} client tool",
            source:      { type: :client, executable: false }
          )
        end
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use client tools' }],
          tools:    tools,
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { client_tool_passthrough: true }
        )

        executor = described_class.new(request)
        names = executor.send(:native_tool_definitions).map(&:name)

        expect(names).to include('git', 'ls', 'grep')
        expect(names).not_to include(
          'sudo', 'legion', 'legionio', 'legioniodo', 'legioniolegion', 'legionio_do',
          'computer_use_session', 'plugin__aithena__recall', 'plugin__cron__run_now'
        )
      end

      it 'filters passthrough client tools with an explicit whitelist' do
        Legion::Settings[:llm][:tools][:trigger][:client_tool_passthrough_whitelist] = %w[git grep]
        Legion::Settings[:llm][:tools][:trigger][:client_tool_passthrough_blacklist] = []
        tools = %w[git ls grep].map do |name|
          Legion::LLM::Types::ToolDefinition.build(
            name:        name,
            description: "#{name} client tool",
            source:      { type: :client, executable: false }
          )
        end
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use client tools' }],
          tools:    tools,
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { client_tool_passthrough: true }
        )

        executor = described_class.new(request)
        names = executor.send(:native_tool_definitions).map(&:name)

        expect(names).to include('git', 'grep')
        expect(names).not_to include('ls')
      end

      it 'lets the blacklist win over the whitelist for passthrough client tools' do
        Legion::Settings[:llm][:tools][:trigger][:client_tool_passthrough_whitelist] = %w[git sudo]
        Legion::Settings[:llm][:tools][:trigger][:client_tool_passthrough_blacklist] = %w[sudo]
        tools = %w[git sudo].map do |name|
          Legion::LLM::Types::ToolDefinition.build(
            name:        name,
            description: "#{name} client tool",
            source:      { type: :client, executable: false }
          )
        end
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use client tools' }],
          tools:    tools,
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { client_tool_passthrough: true }
        )

        executor = described_class.new(request)
        names = executor.send(:native_tool_definitions).map(&:name)

        expect(names).to include('git')
        expect(names).not_to include('sudo')
      end

      it 'deduplicates client Python binary aliases against native special Python tools' do
        allow(Legion::LLM::Tools::Special).to receive(:python_available?).and_return(true)
        allow(Legion::LLM::Tools::Special).to receive(:python_path).and_return('/legion/python/bin/python3')
        allow(Legion::LLM::Tools::Special).to receive(:pip_path).and_return('/legion/python/bin/pip3')
        tools = %w[python3 pip3].map do |name|
          Legion::LLM::Types::ToolDefinition.build(
            name:        name,
            description: "#{name} client tool",
            source:      { type: :client, executable: false }
          )
        end
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use python tools' }],
          tools:    tools,
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { client_tool_passthrough: true }
        )

        executor = described_class.new(request)
        names = executor.send(:native_tool_definitions).map(&:name)

        expect(names).to include('python', 'pip')
        expect(names).not_to include('python3', 'pip3')
      end
    end

    context 'when @request.tools is an empty array []' do
      it 'adds registry tools in addition to the empty client list' do
        register_tool_entries([{ name: 'registry_tool', description: 'Registry tool', input_schema: {}, deferred: false }])

        executor = described_class.new(request_empty_tools)
        expect(executor.send(:native_tool_definitions).map(&:name)).to include('registry_tool')
      end

      it 'injects requested deferred registry tools from metadata' do
        register_tool_entries([{ name: 'registry_tool', description: 'Registry tool', input_schema: {}, deferred: true }])
        request = Legion::LLM::Inference::Request.build(
          messages: [{ role: :user, content: 'use registry tool' }],
          tools:    [],
          routing:  { provider: :anthropic, model: 'claude-opus-4-6' },
          metadata: { requested_tools: ['registry_tool'] }
        )

        executor = described_class.new(request)

        expect(executor.send(:native_tool_definitions).map(&:name)).to include('registry_tool')
      end
    end

    context 'when @request.tools is a non-Array (nil via direct construction)' do
      it 'adds Settings::Extensions tools' do
        register_tool_entries([{ name: 'registry_tool', description: 'Registry tool', input_schema: {}, deferred: false }])

        executor = described_class.new(request_with_tools)
        stub_req = double('request',
                          tools:  nil,
                          caller: nil,
                          id:     'req_test')
        executor.instance_variable_set(:@request, stub_req)
        expect(executor.send(:native_tool_definitions).map(&:name)).to include('registry_tool')
      end
    end
  end
end
