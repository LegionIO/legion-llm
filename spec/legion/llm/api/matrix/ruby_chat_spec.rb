# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/helper'

RSpec.describe 'Ruby chat through the canonical router' do
  let(:helper) { Object.new.extend(Legion::LLM::Helper) }
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:calls) { [] }
  let(:owner) { { source: 'service', requested_by: { type: :service, identity: 'fixture' } } }

  before do
    MatrixHelper.configure_for_fake!
    Legion::Settings[:llm][:system_baseline] = nil
    SsotV3SnapshotFactory.reset!
    publish(provider: 'local', instance: 'fast', tier: :direct, weight: 160)
    publish(provider: 'other', instance: 'spare', tier: :cloud, weight: 80)
  end

  after { MatrixHelper.restore_started_state! }

  def publish(provider:, instance:, tier:, weight:, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: "#{instance}-model", tier: tier, supported: %i[chat stream_chat],
      capabilities: { tools: :supported, streaming: :supported, structured_output: :supported },
      context: 200_000, max_output: 1024,
      weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }, base_weight: weight
    )
    adapter = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |operation, args, options, emit|
      calls << { operation: operation, messages: args.first, params: options.fetch(:params), instance: instance }
      FakeProvider.adapter.public_send(operation, *args, **options, &emit)
    end)
    SsotV3SnapshotFactory.activate(provider_family: provider, instance_id: instance, drafts: [draft], callable: adapter)
  end

  it 'forwards the exact provider chunks once and returns the terminal response for block-only chat' do
    chunks = []
    response = helper.llm_chat('Choose.', caller: owner, instructions: 'Answer once.') { |chunk| chunks << chunk }
    expect(calls).to contain_exactly(include(operation: :stream_chat, instance: 'fast'))
    expect(calls.first[:messages].map(&:text)).to eq(['Answer once.', 'Choose.'])
    expect(chunks).to all(be_a(canonical::Chunk))
    expect(chunks.map(&:type)).to eq(%i[text_delta text_delta done])
    expect(chunks.select(&:text_delta?).map(&:delta).join).to eq('Hello there.')
    expect(response.message.fetch(:content)).to eq('Hello there.')
    expect(response.caller).to eq(owner)
  end

  it 'uses one streaming operation without a consumer and retains the terminal response' do
    result = helper.llm_chat(message: 'Choose.', stream: true)
    expect(result.message.fetch(:content)).to eq('Hello there.')
    expect(calls).to contain_exactly(include(operation: :stream_chat))
  end

  [{ tier: :cloud }, { instance: 'spare' }, { instance_id: 'spare' }, { provider_instance: 'spare' },
   { provider: 'other', model: 'auto' }, { provider: 'other', model: 'legionio' }].each do |constraints|
    [false, true].each do |stream|
      it "preserves #{constraints.inspect} and generation options with stream=#{stream}" do
        message = { role: 'user', content: 'Choose.' }
        options = {
          message: message, max_tokens: 137, temperature: 0, top_p: 0.8, seed: 0, schema: { type: 'object' },
          system: 'Choose one.', tools: [], tool_choice: { mode: :none }, caller: owner, **constraints
        }
        chunks = []
        consumer = ->(chunk) { chunks << chunk } if stream
        result = helper.llm_chat(**options, &consumer)
        expect(calls).to contain_exactly(include(instance: 'spare', operation: stream ? :stream_chat : :chat))
        expect(calls.first[:messages].map(&:text)).to eq(['Choose one.', 'Choose.'])
        params = calls.first.fetch(:params)
        expect(params.to_h).to include(max_tokens: 137, temperature: 0, top_p: 0.8, seed: 0)
        expect(params.response_format).to eq(type: :json_schema, schema: { type: 'object' })
        expect(result.routing).to include(provider: :other, instance: :spare)
        expect(chunks.size).to eq(stream ? 3 : 0)
      end
    end
  end
end
