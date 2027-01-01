# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/chat'
require 'legion/llm/api/namespaces/native/chat'

RSpec.describe '[matrix] synchronous native chat request IDs', type: :request do
  include Rack::Test::Methods

  before do
    MatrixHelper.configure_for_fake!
    allow(Legion::LLM::Audit).to receive(:emit_prompt).and_return(:published)
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool).and_return(:published)
  end

  after { MatrixHelper.restore_started_state! }

  %i[namespaced flat].each do |route|
    context "with the #{route} route" do
      let(:app) do
        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          if route == :namespaced
            register Sinatra::Namespace
            helpers Legion::LLM::API::Namespaces::Helpers
            namespace('/api/llm/chat') { register Legion::LLM::API::Namespaces::Native::Chat }
          else
            register Legion::LLM::API::Native::Helpers
            register Legion::LLM::API::Native::Chat
          end
        end
      end

      it 'preserves the caller ID in the prompt audit, message context and metering event' do
        request_id = 'req_sync_chat_123'
        post_chat(request_id: request_id)
        expect_ledger_id(request_id)
      end

      it 'uses the same route-generated ID throughout when the caller omits it' do
        allow(Legion::LLM).to receive(:chat).and_call_original
        post_chat
        expect(Legion::LLM).to have_received(:chat).once do |**options|
          expect(options[:request_id]).to match(/\A\S+\z/)
          expect_ledger_id(options.fetch(:request_id))
        end
      end
    end
  end

  def post_chat(**options)
    payload = { message: 'Check the timer.', provider: 'fake', model: MatrixHelper::FAKE_MODEL }.merge(options)
    FakeProvider.with_scenario(:text) do
      post '/api/llm/chat', Legion::JSON.dump(payload), 'CONTENT_TYPE' => 'application/json', 'HTTP_X_LEGION_SYNC' => 'true'
    end
    expect(last_response.status).to eq(201)
  end

  def expect_ledger_id(request_id)
    expect(Legion::LLM::Audit).to have_received(:emit_prompt).with(
      hash_including(request_id: request_id, message_context: hash_including(request_id: request_id))
    ).once
    expect(Legion::LLM::Inference::Steps::Metering).to have_received(:publish_or_spool).with(hash_including(request_id: request_id)).once
  end
end
