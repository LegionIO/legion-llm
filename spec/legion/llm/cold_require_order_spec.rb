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
      require 'legion/logging/helper'
      reports = []
      operations = %w[llm.api.shared_helpers.optional_identity_require llm.api.native.helpers.optional_identity_require]
      observer = Module.new do
        define_method(:handle_exception) do |error, **options|
          if operations.include?(options[:operation])
            raise 'wrong severity' unless options[:level] == :warn
            raise 'wrong error type' unless error.instance_of?(LoadError)
            raise 'unsafe diagnostic' unless error.message == 'Optional identity integration is unavailable'
            raise 'unsafe cause' unless error.cause.nil?
            raise 'unsafe backtrace' unless error.backtrace.nil?
            raise 'missing error class' unless options[:error_class] == 'LoadError'
            reports << options
          end
          super(error, **options)
        end
      end
      Legion::Logging::Helper.prepend(observer)
      require 'legion/llm'
      raise 'missing identity diagnostic' unless reports.map { |row| row[:operation] }.sort == operations.sort
      raise 'identity unexpectedly loaded' if defined?(Legion::Identity::Request)
      puts 'SANITIZED_COLD_OK'
    RUBY

    output, status = Open3.capture2e(Gem.ruby, '-Ilib', '-e', code, chdir: File.expand_path('../../..', __dir__))

    expect(status).to be_success, output
    expect(output).to include('SANITIZED_COLD_OK')
    expect(output).not_to include('legion/identity/request')
  end
end
