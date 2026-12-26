# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/namespaces/openai/conversations/items'

RSpec.describe 'New human turns after a repeated answer', type: :request do
  include Rack::Test::Methods

  let(:app) do
    Class.new(MatrixHelper.app_class) do
      register Legion::LLM::API::Namespaces::OpenAI::Conversations::Items
      namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
    end
  end
  let(:observed) { [] }
  let(:first) { { role: 'user', content: 'Check this' } }
  let(:second) { { role: 'user', content: 'What next?' } }
  let(:answer) { { role: 'assistant', content: 'Hello there.' } }
  let(:revised) { { role: 'assistant', content: 'Revised Hello there.' } }
  let(:third) { { role: 'user', content: 'New question' } }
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

  def delete_history_item(position:, **)
    key = Legion::LLM::Inference::Conversation.history_key(conversation_id: thread_id, requested_by: { type: :human, principal_id: 'reader-id' })
    replay = Legion::LLM::Inference::Conversation.replay_state(conversation_id: key)
    item_id = replay.entries.fetch(position).fetch(:message_id)
    delete "/v1/conversations/#{thread_id}/items/#{item_id}"
    expect(last_response.status).to eq(200), last_response.body
  end

  def regenerate_second(extra_turn: false, **)
    submit(messages: [first])
    submit(messages: [first, answer, second])
    submit(messages: [first, answer, second, answer, second]) if extra_turn
    allow(FakeProvider::Fixtures).to receive(:text_response).and_wrap_original do |original, model|
      original.call(model).with(text: revised[:content])
    end
    allow(FakeProvider::Fixtures).to receive(:stream_text).and_wrap_original do |original, model, **options, &block|
      original.call(model, **options.merge(prefix: 'Revised '), &block)
    end
    submit(messages: [first, answer, second], regenerated: true)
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

      it 'uses the actual regenerated answer ID and admits a follow-up exactly once' do
        regenerate_second
        key = Legion::LLM::Inference::Conversation.history_key(conversation_id: thread_id, requested_by: { type: :human, principal_id: 'reader-id' })
        state = Legion::LLM::Inference::Conversation.replay_state(conversation_id: key)
        # Replaying a fully matched prefix inserts the replacement before the old output.
        current = state.entries.fetch(-2).fetch(:message_id)
        expect(state.latest_pair).to be_frozen
        expect(state.latest_pair.last).to equal(state.entries.fetch(-2))
        expect(current).not_to eq(state.entries.last.fetch(:message_id))

        2.times { submit(messages: [first, answer, second, revised, third]) }

        occurrence = [:after, current, Digest::SHA256.hexdigest(third[:content])]
        expected = Digest::SHA256.hexdigest(Legion::JSON.dump(['human-turn', 'reader-id', nil, thread_id, occurrence]))
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?', 'New question'])
        expect(observed.last[:event_key]).to eq(expected)
      end

      it 'does not bind a new question to an earlier, superseded answer' do
        regenerate_second
        submit(messages: [first, answer, second, answer, third])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?'])
      end

      it 'withholds an unrecognized answer after regeneration' do
        regenerate_second
        submit(messages: [first, answer, second, revised.merge(content: 'Unrelated answer'), third])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?'])
      end

      it 'requires the verified prompt even when another question is in the same journal' do
        regenerate_second
        submit(messages: [first, revised, third])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?'])
      end

      it 'withholds a branch that omits a later question even if the two questions use identical text' do
        regenerate_second(extra_turn: true)
        submit(messages: [first, answer, second, revised, third])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?', 'What next?'])
      end

      [0, 1].each do |position|
        it "withholds an ID-less replay anchored to deleted item #{position}" do
          submit(messages: [first])
          delete_history_item(position: position)
          submit(messages: [first, answer, second])
          expect(observed.map { |turn| turn[:content] }).to eq(['Check this'])
        end
      end

      it 'withholds the latest regenerated anchor if it was deleted' do
        regenerate_second
        delete_history_item(position: -2)
        submit(messages: [first, answer, second, revised, third])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?'])
      end

      it 'keeps a different verified pair usable when the superseded answer was deleted' do
        regenerate_second
        delete_history_item(position: -1)
        submit(messages: [first, answer, second, revised, third])
        expect(observed.map { |turn| turn[:content] }).to eq(['Check this', 'What next?', 'New question'])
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
