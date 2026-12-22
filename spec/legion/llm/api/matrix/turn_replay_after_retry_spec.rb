# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/namespaces/native/inference'

RSpec.describe 'New human turns after a repeated answer', type: :request do
  include Rack::Test::Methods

  let(:app) do
    Class.new(MatrixHelper.app_class) do
      namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
    end
  end
  let(:observed) { [] }
  let(:first) { { role: 'user', content: 'Check this' } }
  let(:second) { { role: 'user', content: 'What next?' } }
  let(:answer) { { role: 'assistant', content: 'Hello there.' } }
  let(:thread_id) { SecureRandom.uuid }

  before do
    MatrixHelper.configure_for_fake!
    stub_const('Legion::Identity::Request', Class.new)
    caller_data = { requested_by: { type: :human, identity: 'reader', principal_id: 'reader-id' } }
    allow(Legion::Identity::Request).to receive(:from_env).and_return(double(to_caller_hash: caller_data))
    stub_const('Legion::Gaia', Module.new)
    allow(Legion::Gaia).to receive(:started?).and_return(true)
    allow(Legion::Gaia).to receive(:excluded_turn?).and_return(false)
    allow(Legion::Gaia).to receive(:observe_turn) do |**turn|
      observed << turn
      { observed: true, context_key: 'global' }
    end
  end

  after { MatrixHelper.restore_started_state! }

  def submit(messages:, regenerated: false, **)
    payload = { model: MatrixHelper::FAKE_MODEL, max_tokens: 256, stream: stream, conversation_id: thread_id }
    payload[path == '/v1/responses' ? :input : :messages] = messages
    payload[:metadata] = { regenerated: true } if regenerated
    post path, Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json', 'HTTP_X_LEGION_CONVERSATION_ID' => thread_id,
                                           'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
    expect(last_response.status).to eq(200), last_response.body
  end

  %w[/v1/chat/completions /v1/responses /v1/messages /api/llm/inference].product([false, true]).each do |route, streaming|
    context "#{route}, stream=#{streaming}" do
      let(:path) { route }
      let(:stream) { streaming }

      it 'admits the new final question exactly once after a singleton retry' do
        2.times { submit(messages: [first]) }
        2.times { submit(messages: [first, answer, second]) }
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?'])
      end

      it 'keeps a genuine repeat of earlier text after regeneration and withholds its replay' do
        submit(messages: [first])
        submit(messages: [first, answer, second])
        submit(messages: [first, answer, second], regenerated: true)
        2.times { submit(messages: [first, answer, second, answer, first]) }
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?', 'Check this'])
        expect(observed.map { |turn| turn[:event_key] }.uniq.size).to eq(3)
      end

      it 'allows the system prefix to change without losing the verified exchange' do
        submit(messages: [{ role: 'system', content: 'First instruction' }, first])
        submit(messages: [{ role: 'system', content: 'Updated instruction' }, first, answer, second])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?'])
      end

      it 'does not treat an unrelated exchange with the same assistant text as a retry' do
        submit(messages: [first])
        submit(messages: [second])
        submit(messages: [first, answer, { role: 'user', content: 'Reordered' }])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?'])
      end

      it 'requires the preceding question, even if the assistant text matches' do
        2.times { submit(messages: [first]) }
        submit(messages: [answer, second])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this'])
      end

      it 'does not treat two earlier assistant replies as proof of the preceding user message' do
        submit(messages: [first])
        submit(messages: [first, answer, second])
        submit(messages: [first, answer, second], regenerated: true)
        submit(messages: [answer, answer, { role: 'user', content: 'Truncated' }])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?'])
      end

      it 'withholds a fabricated question paired with a matching answer' do
        2.times { submit(messages: [first]) }
        submit(messages: [{ role: 'user', content: 'Unrelated' }, answer, second])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this'])
      end
    end
  end
end
