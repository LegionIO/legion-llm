# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/tools/mcp_execution'

RSpec.describe Legion::LLM::Tools::Special, '.legion_list_llm_offerings' do
  let(:name) { 'legion_list_llm_offerings' }
  let(:definition) { described_class.pinned_definitions.find { |tool| tool.name == name } }
  let(:factory) { SsotV3SnapshotFactory }
  let(:callable) { SsotV3SnapshotFactory::FactoryCallable.new }

  def publish(provider: :local, instance: 'primary', model: 'alpha:1', **)
    draft = factory.offering_draft(model: model, context: 300_000, capabilities: { tools: :supported }, **)
    factory.activate(provider_family: provider, instance_id: instance, drafts: [draft], callable: callable)
  end

  def invoke(**filters)
    Legion::LLM::Tools::MCPExecution.dispatch(
      tool_call: { id: 'list', name: name, arguments: filters },
      source: definition.source, definition: definition
    )
  end

  def inventory(**filters)
    reply = invoke(**filters)
    expect(reply[:status]).to eq(:success)
    Legion::JSON.load(reply.fetch(:result))
  end

  it 'is pinned and returns an empty object on an empty registry' do
    expect(definition.source).to include(type: :special, pinned: true)
    expect(inventory).to include(providers: {}, counts: { providers: 0, instances: 0, models: 0, lanes: 0 })
  end

  it 'preserves same-name offerings across instances, providers and operations without exposing runtime internals' do
    publish(supported: %i[chat embed], metadata: { description: 'do-not-publish' })
    publish(instance: 'secondary')
    publish(provider: :other, tier: :cloud)
    result = inventory
    expect(result[:counts]).to eq(providers: 2, instances: 3, models: 1, lanes: 4)
    lanes = result.dig(:providers, :local, :instances, :primary, :models, :'alpha:1', :local)
    expect(lanes[:inference]).to include(lane_id: 'local:local:primary:inference:alpha:1', chat_eligible: true, context_window: 300_000)
    expect(lanes[:embedding]).to include(lane_id: 'local:local:primary:embedding:alpha:1', chat_eligible: false)
    expect(lanes[:inference][:capabilities]).to include(tools: true)
    expect(result.dig(:providers, :other, :instances, :primary, :models, :'alpha:1', :cloud, :inference, :lane_id)).to eq('cloud:other:primary:inference:alpha:1')
    expect(Legion::JSON.dump(result)).not_to match(/do-not-publish|publisher|callable|ptok:|\[/)
    expect(callable.inference_calls).to eq(0)
  end

  it 'reports live readiness separately from published availability and re-reads on every call' do
    publish(context: nil)
    first = inventory
    instance = first.dig(:providers, :local, :instances, :primary)
    expect(instance[:availability]).to eq('available')
    expect(instance.dig(:models, :'alpha:1', :local, :inference)).to include(chat_eligible: false, chat_blocker: 'context_unknown')
    token = publish(instance: 'second')
    expect(inventory(chat_eligible: true)[:counts][:lanes]).to eq(1)
    factory.mark_unavailable(provider_family: :local, instance_id: 'second', publisher_token_id: token.publisher_token_id)
    expect(inventory(chat_eligible: true)[:providers]).to be_empty
    expect(inventory(chat_eligible: false)[:counts][:lanes]).to eq(2)
  end

  it 'filters by the exact route and capability and rejects misspelled filters' do
    publish
    publish(instance: 'other', capabilities: { tools: :unsupported })
    expect(inventory(provider: 'local', instance: 'primary', model: 'alpha:1', tier: 'local',
                     type: 'inference', capability: 'tools')[:counts][:lanes]).to eq(1)
    expect(inventory(capability: 'tools')[:counts][:lanes]).to eq(1)
    expect(inventory(tier: 'fleet')[:providers]).to be_empty
    expect(inventory(model: 'alpha')[:providers]).to be_empty
    expect(invoke(typo: 'name')[:status]).to eq(:error)
    expect(invoke(chat_eligible: 'true')[:status]).to eq(:error)
  end

  it 'omits policy-denied offerings and external tiers barred by privacy mode' do
    publish
    publish(provider: :remote, tier: :cloud, model: 'hidden')
    Legion::Settings.with_overlay(extensions: { llm: { local: { model_blacklist: ['alpha'] } } }) do
      allow(Legion::LLM::Router).to receive(:privacy_mode?).and_return(true)
      expect(inventory[:providers]).to be_empty
    end
  end
end
