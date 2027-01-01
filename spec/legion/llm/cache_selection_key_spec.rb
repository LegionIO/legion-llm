# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/cache'

# SSOT v3 §20.1: the response-cache identity models the provider+model function,
# built from the EXACT selected lane. It must never include lane_id, offering_id,
# tier, weight, affinity, or routing seed, and identical model strings across
# provider families must never share.
RSpec.describe Legion::LLM::Cache, '.selection_key (SSOT v3 §20.1)' do
  let(:base) do
    {
      provider_family:   :vllm,
      model:             'gemma4',
      revision:          'rev-2026-01',
      operation:         :chat,
      system:            'be helpful',
      messages:          [{ role: 'user', content: 'hi' }],
      tools:             [],
      tool_choice:       { mode: :auto },
      thinking:          nil,
      response_format:   { type: :text },
      max_output_tokens: 4096,
      generation:        { temperature: 0 }
    }
  end

  it 'is deterministic for identical identities' do
    expect(described_class.selection_key(**base)).to eq(described_class.selection_key(**base))
  end

  it 'never shares across provider families for the same model string' do
    other = described_class.selection_key(**base, provider_family: :ollama)
    expect(other).not_to eq(described_class.selection_key(**base))
  end

  it 'shares across instances only with identical authoritative revision evidence' do
    same_rev = described_class.selection_key(**base)
    diff_rev = described_class.selection_key(**base, revision: 'instance:helios1')
    expect(diff_rev).not_to eq(same_rev)
  end

  it 'changes when any semantic request input changes' do
    key = described_class.selection_key(**base)
    expect(described_class.selection_key(**base, messages: [{ role: 'user', content: 'bye' }])).not_to eq(key)
    expect(described_class.selection_key(**base, system: 'be terse')).not_to eq(key)
    expect(described_class.selection_key(**base, tools: [{ name: 't' }])).not_to eq(key)
    expect(described_class.selection_key(**base, tool_choice: { mode: :required })).not_to eq(key)
    expect(described_class.selection_key(**base, thinking: { enabled: true })).not_to eq(key)
    expect(described_class.selection_key(**base, response_format: { type: :json_object })).not_to eq(key)
    expect(described_class.selection_key(**base, max_output_tokens: 1024)).not_to eq(key)
    expect(described_class.selection_key(**base, generation: { temperature: 0, top_p: 0.5 })).not_to eq(key)
    expect(described_class.selection_key(**base, operation: :stream_chat)).not_to eq(key)
  end
end

# M2: the pre-routing legacy cache key (Legion::LLM::Cache.key +
# Inference.build_cache_key) is deleted — the response cache is keyed by the
# exact Selection identity (selection_key) or not used at all. A response may
# never be served from a cache that no Selection backed.
RSpec.describe Legion::LLM::Inference, 'M2: no pre-routing response cache' do
  it 'has no legacy cache key builder' do
    expect(described_class).not_to respond_to(:build_cache_key)
    expect(Legion::LLM::Cache).not_to respond_to(:key)
  end
end

RSpec.describe Legion::LLM::Inference, 'executing-attempt answer cache', :ssot_v3 do
  let(:stored) { {} }
  let(:calls) { [] }

  def publish_reader(instance:, revision: nil, fail: false)
    callable = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |_op, args, _options, _block|
      calls << { instance: instance, messages: args.first }
      if fail
        publish_reader(instance: 'b')
        raise Legion::Extensions::Llm::OverloadedError, 'busy'
      end

      Legion::Extensions::Llm::Canonical::Response.build(
        text: instance, model: 'reader', stop_reason: :end_turn,
        usage: { input_tokens: 7, output_tokens: 2 }, routing: { model_revision: 'untrusted-provider-value' }
      )
    end)
    SsotV3SnapshotFactory.activate(
      provider_family: 'test', instance_id: instance, callable: callable,
      drafts: [SsotV3SnapshotFactory.offering_draft(model: 'reader', model_revision: revision, context: 100_000, max_output: 4096)]
    )
  end

  def answer(method: :chat_direct_raw, **)
    described_class.public_send(method, message: 'café ☄', provider: :test, model: 'reader', temperature: 0,
                               tools: [], tool_choice: :none, system: 'explicit prefix', **)
  end

  before do
    allow(Legion::LLM::Cache).to receive(:enabled?).and_return(true)
    allow(Legion::LLM::Cache).to receive(:get) { |key| stored[key] && Legion::JSON.load(stored[key]) }
    allow(Legion::LLM::Cache).to receive(:set) { |key, value| stored[key] = Legion::JSON.dump(value) }
  end

  it 'rehydrates a Canonical hit with fresh audit, zero invocations and producer usage' do
    publish_reader(instance: 'first', revision: 'revision-a')
    meters = []
    allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
    first = answer
    replay = answer(method: :chat_direct_governed, maximum_attempts: 1)
    expect(meters.last).to include(cache_hit: true, provider_submitted: false, cost_usd: 0)
    expect(meters.last.keys).not_to include(:input_tokens, :output_tokens, :total_tokens)
    expect(replay.audit[:execution_policy]).to be_frozen
    expect(replay.audit[:execution_policy][:maximum_router_attempts]).to eq(1)
    expect(first.routing[:model_revision]).to eq('revision-a')
    expect(calls.length).to eq(1)
    expect(replay.cache).to include(hit: true, replay: true)
    expect(replay.audit[:cache_producer][:usage]).to include(input_tokens: 7, output_tokens: 2)
    expect(replay.audit[:execution_policy]).to include(callable_invocations: 0, physical_submissions: nil)
    expect(replay.request_id).not_to eq(first.request_id)
    expect(replay.audit[:effective_input].last).to include(request_id: replay.request_id, outcome: :cache_replay)
    expect(replay.routing[:model_revision]).to eq('revision-a')
    field = first.audit[:effective_input].last[:text_fields].find { |row| row[:sha256] == Digest::SHA256.hexdigest('café ☄') }
    expect(field).to include(bytes: 'café ☄'.bytesize)
    expect(first.audit[:effective_input].last[:material][:messages].dig(*field[:path].drop(1))).to eq('café ☄')
  end

  it 'cannot replay B under A after a real failover and recomputes unknown revision identity' do
    publish_reader(instance: 'a', fail: true)
    first = answer
    expect(first.message[:content]).to eq('b')
    expect(first.routing).not_to have_key(:model_revision)
    expect(first.audit[:effective_input].map { |row| row[:outcome] }).to eq(%i[uncertain callable_completed])
    expect(first.audit[:execution_policy]).to include(callable_invocations: 2, physical_submissions: nil)
    publish_reader(instance: 'a')
    pinned = answer(instance: 'a')
    expect(pinned.message[:content]).to eq('a')
    expect(calls.last[:instance]).to eq('a')
    expect(first.audit[:effective_input].map { |row| row[:instance] }).to eq(%w[a b])
  end

  it 'misses for changed revision, projected system, and explicit cache exclusion' do
    publish_reader(instance: 'first', revision: 'revision-a')
    answer
    answer(system: 'changed prefix')
    answer(cache: false)
    answer(cache: { cacheable: false })
    answer(temperature: 0.5)
    publish_reader(instance: 'first', revision: 'revision-b')
    answer
    expect(calls.length).to eq(6)
    expect(stored.size).to eq(3)
  end
end
