# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe 'Accounting for a canonical error reply', type: :request do
  include Rack::Test::Methods

  let(:app) { MatrixHelper.app_class }
  let(:audits) { [] }
  let(:meters) { [] }
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:id) { SecureRandom.uuid }
  let(:reported) { canonical::Usage.build(input_tokens: 7, output_tokens: 3) }
  let(:stop) { :error }
  let(:reply) { canonical::Response.build(text: 'Partial answer', model: MatrixHelper::FAKE_MODEL, stop_reason: stop, usage: reported) }

  before do
    MatrixHelper.configure_for_fake!
    allow(Legion::LLM::Audit).to receive(:emit_prompt) { |event| audits << event }
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
    allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(reply)
    allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
      emit.call(canonical::Chunk.text_delta(request_id: id, delta: 'Partial answer'))
      emit.call(canonical::Chunk.done(request_id: id, stop_reason: stop, usage: reported))
      reply
    end
  end

  after { MatrixHelper.restore_started_state! }

  def submit(path: '/v1/responses', stream: false, **)
    input = path == '/v1/responses' ? { input: 'Review.' } : { messages: [{ role: 'user', content: 'Review.' }], max_tokens: 64 }
    post path, Legion::JSON.dump(input.merge(model: MatrixHelper::FAKE_MODEL, stream: stream)),
         'CONTENT_TYPE' => 'application/json', 'HTTP_X_CLIENT_REQUEST_ID' => id,
         'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
    expect(last_response.status).to eq(200)
    expect(audits.size).to eq(1)
    expect(meters.size).to eq(1)
    expect(audits.first[:request_id]).to eq(meters.first[:request_id])
  end

  %w[/v1/responses /v1/chat/completions /v1/messages].each do |path|
    [false, true].each do |stream|
      it "records one failed reply with measured usage and the successful dispatch on #{path}, stream=#{stream}" do
        submit(path: path, stream: stream)
        (audits + meters).each do |event|
          expect(event).to include(status: 'failed', finish_reason: 'error', provider_submitted: true)
          expect(event[:error]).to eq(category: 'execution', code: 'error', provider_submitted: true)
          expect(event[:route_attempt_details]).to contain_exactly(include(status: :success))
        end
        usage = { input_tokens: 7, output_tokens: 3, total_tokens: 10 }
        expect(audits.first[:tokens]).to include(usage)
        expect(meters.first).to include(usage)
      end
    end
  end

  context 'without a provider report' do
    let(:reported) { canonical::Usage.build }

    it 'preserves the failure without fabricating measured usage' do
      submit
      expect(meters.first).to include(status: 'failed')
      expect(meters.first.keys).not_to include(:input_tokens, :output_tokens, :total_tokens, :cost_usd)
      expect(audits.first.dig(:context_accounting, :reported_usage)).to eq({})
    end
  end

  %i[max_tokens content_filter end_turn].each do |reason|
    context "with #{reason}" do
      let(:stop) { reason }

      it 'does not treat a non-error stop as a provider failure' do
        submit(stream: true)
        expect(audits.first).not_to have_key(:error)
        expect(meters.first).not_to have_key(:error)
        expect(meters.first[:total_tokens]).to eq(10)
      end
    end
  end
end
