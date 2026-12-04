# frozen_string_literal: true

require_relative 'matrix_helper'

RSpec.describe '[matrix] settled unpinned dependency rejection during initialization', type: :request do
  include Rack::Test::Methods

  let(:app) { MatrixHelper.app_class }

  before do
    MatrixHelper.configure_for_fake!
    Legion::Extensions::Llm::Inventory::Registry.reset!
    SsotV3SnapshotFactory.activate(
      provider_family: 'fake', instance_id: 'ready', callable: FakeProvider.adapter,
      drafts: [SsotV3SnapshotFactory.offering_draft(
        model: MatrixHelper::FAKE_MODEL, supported: %i[chat stream_chat], context: 200_000, max_output: 16_384,
        capabilities: { streaming: :supported, tools: :supported, thinking: :unsupported }
      )]
    )
    allow(FakeProvider.adapter).to receive(:chat).and_call_original
    allow(FakeProvider.adapter).to receive(:stream_chat).and_call_original
  end

  after { MatrixHelper.restore_started_state! }

  def request_body(path:, stream:)
    body = { model: 'legionio', stream: stream }
    if path == '/v1/responses'
      body.merge(max_output_tokens: 4096, input: [{ role: 'user', content: 'Hello.' }], reasoning: { effort: 'medium' })
    else
      body.merge!(max_tokens: 4096, messages: [{ role: 'user', content: 'Hello.' }])
      if path == '/v1/messages'
        body.merge(thinking: { type: 'enabled', budget_tokens: 2048 })
      else
        body.merge(reasoning_effort: 'medium')
      end
    end
  end

  %w[/v1/messages /v1/chat/completions /v1/responses].each do |path|
    [false, true].each do |stream|
      it "keeps unsupported thinking terminal at #{path}, stream=#{stream}, while another provider initializes" do
        body = request_body(path: path, stream: stream)
        post path, Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(424)
        baseline = Legion::JSON.load(last_response.body)
        SsotV3SnapshotFactory.claim_only(provider_family: 'starting', instance_id: 'pending')

        post path, Legion::JSON.dump(body), 'CONTENT_TYPE' => 'application/json'

        expect(last_response.status).to eq(424)
        expect(Legion::JSON.load(last_response.body)).to eq(baseline)
        expect(last_response.content_type).to start_with('application/json')
        expect(last_response.headers['retry-after']).to be_nil
        expect(last_response.body).not_to include('data:')
        expect(FakeProvider.adapter).not_to have_received(:chat)
        expect(FakeProvider.adapter).not_to have_received(:stream_chat)
      end
    end
  end
end
