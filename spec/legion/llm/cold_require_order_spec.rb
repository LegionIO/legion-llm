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
end
