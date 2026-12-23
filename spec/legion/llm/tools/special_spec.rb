# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Tools::Special do
  before do
    described_class.reset_runtime_cache!
    allow(described_class).to receive(:ruby_path).and_return('/usr/bin/ruby')
  end

  describe '.pinned_definitions' do
    it 'places the inventory tool first' do
      allow(described_class).to receive(:python_available?).and_return(false)

      definitions = described_class.pinned_definitions

      expect(definitions.first.name).to eq(described_class::LIST_SPECIAL_TOOLS_NAME)
      expect(definitions.map(&:name)).to include('ruby')
    end

    it 'adds python and pip when a Legion Python environment is available' do
      allow(described_class).to receive(:python_available?).and_return(true)
      allow(described_class).to receive(:python_path).and_return('/legion/python/bin/python3')
      allow(described_class).to receive(:pip_path).and_return('/legion/python/bin/pip')

      names = described_class.pinned_definitions.map(&:name)

      expect(names).to include('python', 'pip')
    end
  end

  describe '.ruby_path' do
    before do
      allow(described_class).to receive(:ruby_path).and_call_original
    end

    it 'prefers a LegionIO packaged process ruby over PATH ruby' do
      allow(described_class).to receive(:process_ruby_path)
        .and_return('/opt/homebrew/Cellar/legionio/1.9.29-1/libexec/bin/ruby')
      allow(described_class).to receive(:path_ruby).and_return('/Users/test/.rbenv/shims/ruby')
      allow(described_class).to receive(:executable_file?)
        .with('/opt/homebrew/Cellar/legionio/1.9.29-1/libexec/bin/ruby')
        .and_return(true)

      expect(described_class.ruby_path).to eq('/opt/homebrew/Cellar/legionio/1.9.29-1/libexec/bin/ruby')
    end

    it 'uses PATH ruby for non-packaged runtimes' do
      allow(described_class).to receive(:process_ruby_path).and_return('/Users/test/.rbenv/versions/4.0.2/bin/ruby')
      allow(described_class).to receive(:path_ruby).and_return('/Users/test/.rbenv/shims/ruby')

      expect(described_class.ruby_path).to eq('/Users/test/.rbenv/shims/ruby')
    end
  end

  describe '.inventory' do
    it 'returns special tools, runtime details, and Settings::Extensions tools' do
      extensions_mod = Module.new do
        define_singleton_method(:tools) do
          [
            {
              name:          'legion_read_file',
              description:   'Read a file',
              input_schema:  { type: 'object', properties: { path: { type: 'string' } } },
              extension:     'lex-node',
              runner:        'filesystem',
              function:      'read',
              trigger_words: %w[file read],
              deferred:      true
            }
          ]
        end
      end
      stub_const('Legion::Settings::Extensions', extensions_mod)
      allow(described_class).to receive(:python_available?).and_return(false)

      inventory = described_class.inventory

      expect(inventory[:counts]).to eq(total: 5, special_tools: 4, settings_extensions_tools: 1)
      expect(inventory[:special_tools].map { |tool| tool[:name] }).to include('legion_list_llm_offerings')
      expect(inventory[:special_tools].first[:name]).to eq(described_class::LIST_SPECIAL_TOOLS_NAME)
      expect(inventory[:runtime][:ruby][:path]).to eq('/usr/bin/ruby')
      expect(inventory[:settings_extensions_tools]).to contain_exactly(
        hash_including(name: 'legion_read_file', deferred: true, extension: 'lex-node')
      )
    end

    it 'counts distinct callable names from the same snapshot without changing either inventory' do
      special_tools = [{ name: 'ruby' }, { name: 'legion_list_special_tools' }].freeze
      extension_tools = [{ name: 'ruby' }, { name: 'legion_read_file' }].freeze
      expect(described_class).to receive(:special_tool_summaries).once.and_return(special_tools)
      expect(described_class).to receive(:settings_extensions_tools).once.and_return(extension_tools)
      allow(described_class).to receive(:runtime_inventory).and_return({})

      inventory = described_class.inventory

      expect(inventory[:counts]).to eq(total: 3, special_tools: 2, settings_extensions_tools: 2)
      expect(inventory[:special_tools]).to equal(special_tools)
      expect(inventory[:settings_extensions_tools]).to equal(extension_tools)
    end
  end

  describe '.dispatch' do
    it 'returns inventory JSON for the pinned list tool' do
      allow(described_class).to receive(:inventory).and_return(special_tools: [], settings_extensions_tools: [])

      result = described_class.dispatch(described_class::LIST_SPECIAL_TOOLS_NAME)

      expect(result[:status]).to eq(:success)
      expect(Legion::JSON.load(result[:result])).to include(special_tools: [])
    end

    it 'executes runtime code through the requested executable' do
      status = instance_double(Process::Status, success?: true, exitstatus: 0)
      allow(described_class).to receive(:executable_file?).with('/usr/bin/ruby').and_return(true)
      allow(described_class).to receive(:run_process)
        .with('/usr/bin/ruby', ['-e', 'puts 1'], code: 'puts 1')
        .and_return(["1\n", status])

      result = described_class.dispatch('ruby', code: 'puts 1')

      expect(result[:status]).to eq(:success)
      expect(result[:result]).to include('exit=0', "1\n")
    end

    it 'returns structured runtime failure details without hiding stderr behind command text' do
      status = instance_double(Process::Status, success?: false, exitstatus: 1)
      allow(described_class).to receive(:executable_file?).with('/usr/bin/ruby').and_return(true)
      allow(described_class).to receive(:run_process)
        .with('/usr/bin/ruby', ['-e', 'raise "boom"'], code: 'raise "boom"')
        .and_return(["RuntimeError: boom\n\tfrom -e:1\n", status])

      result = described_class.dispatch('ruby', code: 'raise "boom"')

      expect(result[:status]).to eq(:error)
      expect(result[:exit_status]).to eq(1)
      expect(result[:command_preview]).to include('/usr/bin/ruby -e')
      expect(result[:error]).to eq('RuntimeError: boom')
      expect(result[:output_tail]).to include('from -e:1')
      expect(result[:result]).to include('exit=1', 'RuntimeError: boom')
    end

    it 'terminates a runtime process at the requested deadline' do
      allow(described_class).to receive(:ruby_path).and_return(RbConfig.ruby)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      result = described_class.dispatch('ruby', code: 'sleep 5', timeout: 50)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

      expect(result).to include(status: :error, error: 'ruby tool timed out after 50ms.')
      expect(elapsed).to be < 1.0
    end

    it 'kills a runtime process that ignores TERM after the configured grace period' do
      allow(described_class).to receive(:ruby_path).and_return(RbConfig.ruby)
      Legion::Settings[:llm][:tools][:timeouts][:terminate_grace] = 50
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      result = described_class.dispatch('ruby', code: "trap('TERM') {}; sleep 5", timeout: 50)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

      expect(result).to include(status: :error, error: 'ruby tool timed out after 50ms.')
      expect(elapsed).to be < 1.0
    end
  end

  describe '.timeout_ms' do
    it 'uses the configured default and clamps requests to the configured maximum' do
      expect(described_class.send(:timeout_ms, {})).to eq(1_000)
      expect(described_class.send(:timeout_ms, timeout: 50_000)).to eq(10_000)
    end
  end
end

RSpec.describe Legion::LLM::Tools::Dispatcher do
  describe '.error_log_detail' do
    it 'uses llm.tools.error_log_chars instead of a hardcoded character limit' do
      allow(Legion::Settings).to receive(:[]).with(:llm).and_return(tools: { error_log_chars: 500 })
      result = { status: :error, error: 'x' * 700 }

      detail = described_class.error_log_detail(result)

      expect(detail.length).to eq(500)
    end

    it 'prefers structured runtime error fields over the rendered command prefix' do
      result = {
        status:          :error,
        result:          'command=/usr/bin/ruby -e very long generated code',
        exit_status:     1,
        error:           'RuntimeError: boom',
        command_preview: '/usr/bin/ruby -e ...',
        output_tail:     "RuntimeError: boom\n\tfrom -e:1"
      }

      detail = described_class.error_log_detail(result)

      expect(detail).to include('exit_status=1')
      expect(detail).to include('error=RuntimeError: boom')
      expect(detail).to include('output_tail=RuntimeError: boom')
      expect(detail).not_to start_with('command=')
    end
  end
end
