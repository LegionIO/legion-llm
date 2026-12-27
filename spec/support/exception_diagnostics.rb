# frozen_string_literal: true

RSpec.shared_context 'captured exception diagnostics' do
  let(:diagnostics) { [] }

  around do |example|
    original = Legion::Logging.current_settings
    writer = Legion::Logging.exception_writer
    Legion::Logging.setup(**original, async: false)
    Legion::Logging.exception_writer = ->(event, **) { diagnostics << event }
    example.run
  ensure
    Legion::Logging.exception_writer = writer
    Legion::Logging.setup(**original)
  end
end
