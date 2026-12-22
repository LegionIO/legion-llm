# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/anthropic/messages'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'
require 'legion/llm/api/openai/responses'

RSpec.describe 'Model identity on the client stream' do
  let(:calls) { [] }
  let(:canonical) { Legion::Extensions::Llm::Canonical }

  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    Legion::Settings[:llm][:system_baseline] = nil
    SsotV3SnapshotFactory.reset!
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def publish(id:, weight:, fail_at: nil, context: 200_000, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: "#{id}-model", tier: :direct, supported: %i[chat stream_chat], context: context, max_output: 8192,
      capabilities: { streaming: :supported, tools: :supported },
      weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }, base_weight: weight
    )
    callable = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |operation, args, options, emit|
      calls << options[:model]
      emit.call(canonical::Chunk.text_delta(request_id: 'fixture', delta: 'First.')) if fail_at == :after
      if %i[before after].include?(fail_at) || (fail_at == :continuation && args.first.any? { |message| message.role == :tool })
        raise Legion::Extensions::Llm::OverloadedError.new(nil, 'synthetic saturation')
      end

      FakeProvider.adapter.public_send(operation, *args, **options, &emit)
    end)
    SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: id, drafts: [draft], callable: callable)
  end

  def events(path:, pin: nil, **)
    input = path == '/v1/responses' ? { input: 'Review this.', max_output_tokens: 128 } : { messages: [{ role: 'user', content: 'Review this.' }], max_tokens: 128 }
    headers = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'text/event-stream' }
    headers['HTTP_X_LEGION_INSTANCE'] = pin if pin
    response = Rack::MockRequest.new(app).post(path, input: Legion::JSON.dump(input.merge(model: 'auto', stream: true)), **headers)
    expect(response.status).to eq(200), response.body
    MatrixHelper.parse_sse(response.body).map(&:last).compact
  end

  def models(frames:, **)
    frames.filter_map do |item|
      item[:model] || item.dig(:response, :model) || (item[:message][:model] if item[:message].is_a?(Hash))
    end
  end

  %i[namespaces legacy].each do |tree|
    context "with #{tree} routes" do
      let(:app) do
        next MatrixHelper.app_class if tree == :namespaces

        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          helpers Legion::Logging::Helper
          register Legion::LLM::API::Native::Helpers
          register Legion::LLM::API::Anthropic::Messages
          register Legion::LLM::API::OpenAI::Responses
          register Legion::LLM::API::OpenAI::ChatCompletions
        end
      end

      %w[/v1/chat/completions /v1/responses /v1/messages].each do |path|
        it "labels #{path} with the first responding model after failover before any chunk" do
          publish(id: 'primary', weight: 150, fail_at: :before)
          publish(id: 'spare', weight: 100)
          frames = events(path: path)
          expect(calls).to eq(%w[primary-model spare-model])
          expect(models(frames: frames).uniq).to eq(['spare-model'])
        end

        it "preserves the selected instance in #{path} without echoing an alias" do
          publish(id: 'primary', weight: 150)
          publish(id: 'spare', weight: 100)
          frames = events(path: path, pin: 'spare')
          expect(calls).to eq(['spare-model'])
          expect(models(frames: frames).uniq).to eq(['spare-model'])
        end

        it "does not announce an unsubmitted model after final context rejection at #{path}" do
          publish(id: 'tiny', weight: 150, context: 1660)
          frames = events(path: path, pin: 'tiny')
          expect(calls).to be_empty
          expect(models(frames: frames)).to be_empty
          expect(frames.last).to(satisfy { |event| event[:error] || event[:type] == 'server_error' })
        end
      end

      it 'updates the model on Chat deltas after the provider changes mid-stream' do
        publish(id: 'primary', weight: 150, fail_at: :after)
        publish(id: 'spare', weight: 100)
        frames = events(path: '/v1/chat/completions')
        expect(calls).to eq(%w[primary-model spare-model])
        expect(frames.first.dig(:choices, 0, :delta, :content)).to eq('First.')
        expect(frames.first[:model]).to eq('primary-model')
        expect(models(frames: frames.drop(1)).uniq).to eq(['spare-model'])
      end

      it 'keeps a server receipt with its original model after a continuation switches providers' do
        publish(id: 'primary', weight: 150, fail_at: :continuation)
        publish(id: 'spare', weight: 100)
        frames = FakeProvider.with_scenario(:server_tool_legion) { events(path: '/v1/chat/completions') }
        expect(calls).to eq(%w[primary-model primary-model spare-model])
        content = frames.map { |item| [item[:model], item.dig(:choices, 0, :delta, :content).to_s] }
        expect(content.select { |_, text| text.include?('echo:ping') }.map(&:first)).to eq(['primary-model'])
        expect(content.select { |_, text| text.include?('tool result observed') }.map(&:first)).to eq(['spare-model'])
        expect(frames.last[:model]).to eq('spare-model')
      end
    end
  end
end
