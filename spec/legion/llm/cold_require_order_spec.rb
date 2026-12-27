# frozen_string_literal: true

require 'open3'
require 'spec_helper'

RSpec.describe 'legion-llm cold require order' do
  it 'loads legion/llm in a fresh child when legion/identity is absent from the bundle' do
    code = <<~RUBY
      require 'legion/llm'
      raise 'identity unexpectedly loaded' if defined?(Legion::Identity::Request)
      puts 'COLD_OK'
    RUBY

    output, status = Open3.capture2e(Gem.ruby, '-Ilib', '-e', code, chdir: File.expand_path('../../..', __dir__))

    expect(status).to be_success, output
    expect(output).to include('COLD_OK')
    expect(output).not_to match(/NoMethodError|NameError/)
  end

  it 'reports unavailable optional identity through a sanitized warning handler' do
    code = <<~RUBY
      require 'legion/logging'
      Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false, async: false, color: false)
      reports = []
      operations = %w[llm.api.shared_helpers.optional_identity_require llm.api.native.helpers.optional_identity_require]
      Legion::Logging.exception_writer = ->(event, **) { reports << event }
      require 'legion/llm'
      reports.each { |row| row[:payload_summary] = Legion::JSON.load(row[:payload_summary]) if row[:payload_summary].is_a?(String) }
      reports.select! { |row| operations.include?(row.dig(:payload_summary, :operation)) }
      raise 'missing identity diagnostic' unless reports.map { |row| row.dig(:payload_summary, :operation) }.sort == operations.sort
      reports.each do |row|
        raise 'wrong severity' unless row[:level] == :warn
        raise 'wrong error type' unless row[:exception_class] == 'LoadError'
        raise 'unsafe diagnostic' unless row[:message] == 'Optional identity integration is unavailable'
        raise 'unsafe backtrace' unless row[:backtrace].empty?
        raise 'missing error class' unless row.dig(:payload_summary, :error_class) == 'LoadError'
      end
      raise 'unsafe payload' if Legion::JSON.dump(reports).include?('legion/identity/request')
      raise 'identity unexpectedly loaded' if defined?(Legion::Identity::Request)
      puts 'SANITIZED_COLD_OK'
    RUBY

    output, status = Open3.capture2e(Gem.ruby, '-Ilib', '-e', code, chdir: File.expand_path('../../..', __dir__))

    expect(status).to be_success, output
    expect(output).to include('SANITIZED_COLD_OK')
    expect(output).not_to include('legion/identity/request')
  end
end
