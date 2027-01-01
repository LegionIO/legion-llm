# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/openai/embeddings'

RSpec.describe 'Embedding request accounting' do
  let(:meters) { [] }
  let(:prompts) { [] }
  let(:calls) { [] }
  let(:cache) { {} }
  let(:sample) { 'private-embed-marker' }
  let(:batch) { [sample, 'second', sample] }

  before do
    MatrixHelper.configure_for_fake!
    @cache_enabled = Legion::Settings[:llm][:embedding][:cache][:enabled]
    Legion::Settings[:llm][:embedding][:cache][:enabled] = false
    allow(Legion::LLM::Cache).to receive(:get) { |key| cache[key] }
    allow(Legion::LLM::Cache).to receive(:set) { |key, value, **| cache[key] = value }
    allow(Legion::LLM::Metering).to receive(:emit) { |event| meters << event }
    allow(Legion::LLM::Audit).to receive(:emit_prompt) { |event| prompts << event }
    SsotV3SnapshotFactory.reset!
    publish(instance: 'primary', tier: :direct, weight: 200)
    publish(instance: 'fallback', tier: :cloud, weight: 10)
  end

  after do
    Legion::Settings[:llm][:embedding][:cache][:enabled] = @cache_enabled
    MatrixHelper.restore_started_state!
  end

  def publish(instance:, tier:, weight:, **)
    draft = SsotV3SnapshotFactory.offering_draft(
      model: 'embed-test', tier: tier, supported: [:embed], capabilities: { embedding: :supported },
      context: 1024, embedding_dimensions: [2], base_weight: weight,
      weight_inputs: { tier: 1, provider: 1, instance: weight, model_or_offering: 1 }
    )
    callable = SsotV3SnapshotFactory::FactoryCallable.new(responder: lambda do |op, _args, opts, _emit|
      raise 'unexpected operation' unless op == :embed

      texts = Array(opts[:text])
      calls << [instance, texts.size]
      raise Legion::Extensions::Llm::OverloadedError, 'not available' if @fault == :busy && instance == 'primary'

      vectors = texts.map { |text| text == 'second' ? [-2.0, 0.25] : [1.0, -0.5] }
      usage = case @fault
              when :missing then nil
              when :zero then { input_tokens: 0 }
              else Legion::Extensions::Llm::Canonical::Usage.build(input_tokens: 7, output_tokens: 0)
              end
      { embedding: @fault == :partial ? [] : vectors, usage: usage }
    end)
    SsotV3SnapshotFactory.activate(provider_family: 'fake', instance_id: instance, drafts: [draft], callable: callable)
  end

  def submit(input:, headers: {}, dimensions: 2, **)
    payload = { input: input, model: 'embed-test', dimensions: dimensions, caller: { identity: 'untrusted' } }
    options = { 'CONTENT_TYPE' => 'application/json', 'HTTP_X_CLIENT_REQUEST_ID' => 'repeated-id', input: Legion::JSON.dump(payload) }
    Rack::MockRequest.new(app).post(path, options.merge(headers))
  end

  def expect_pair
    expect(prompts.size).to eq(1)
    expect(meters.size).to eq(1)
    expect(prompts.first[:request_id]).not_to be_nil
    expect(prompts.first[:message_context]).to eq(meters.first.slice(:request_id, :conversation_id))
    expect(prompts.first[:caller]).to eq(meters.first[:caller])
    (prompts + meters).each do |event|
      expect(event).to include(request_type: 'embedding', operation: :embed)
      expect(event.keys).not_to include(:text, :input, :messages, :embedding, :vector, :response_content)
      expect(event.inspect).not_to include(sample, 'untrusted')
    end
  end

  %i[namespaces legacy alternate].each do |registration|
    context "on the #{registration} route" do
      let(:path) { registration == :alternate ? '/api/llm/inference/v1/embeddings' : '/v1/embeddings' }
      let(:app) do
        next MatrixHelper.app_class if registration == :namespaces

        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          helpers Legion::Logging::Helper
          register Legion::LLM::API::Native::Helpers
          register Legion::LLM::API::OpenAI::Embeddings
        end
      end

      it 'emits one pair with the complete provider count and preserves duplicates in order' do
        result = submit(input: batch)
        expect(result.status).to eq(200)
        expect(calls).to eq([['primary', 3]])
        body = Legion::JSON.load(result.body)
        expect(body[:usage]).to eq(prompt_tokens: 7, total_tokens: 7)
        expect(body[:data].map { |entry| entry[:embedding] }).to eq([[1.0, -0.5], [-2.0, 0.25], [1.0, -0.5]])
        expect_pair
        expect(prompts.first[:tokens]).to include(input_tokens: 7, output_tokens: 0)
        expect(meters.first).to include(input_tokens: 7, total_tokens: 7, output_tokens: 0, provider_instance: 'primary', route_attempts: 1)
      end

      it 'uses one measured total for a batch split into many chunks' do
        result = submit(input: [sample * 300, 'second'])
        expect(result.status).to eq(200)
        expect(calls.size).to eq(1)
        expect(calls.first.last).to be > 2
        expect(Legion::JSON.load(result.body)[:usage]).to eq(prompt_tokens: 7, total_tokens: 7)
        expect_pair
        expect(meters.first[:input_tokens]).to eq(7)
      end

      it 'preserves measured zero and leaves unknown provider usage unreported' do
        @fault = :zero
        expect(submit(input: batch).status).to eq(200)
        expect_pair
        expect(meters.first).to include(input_tokens: 0, total_tokens: 0)
        expect(meters.first[:context_accounting]).to include(usage_complete: true)
        @fault = :missing
        result = submit(input: batch)
        expect(result.status).to eq(200)
        expect(Legion::JSON.load(result.body)[:usage]).to eq(prompt_tokens: 0, total_tokens: 0)
        expect(meters.last.keys).not_to include(:input_tokens, :total_tokens, :cost_usd)
        expect(prompts.last).not_to have_key(:tokens)
        expect(meters.last[:context_accounting]).to include(usage_complete: false, reported_usage: {})
        expect(meters.map { |event| event[:request_id] }.uniq.size).to eq(2)
      end

      it 'keeps the served cache workload without repeating provider spending or the anonymous single meter' do
        Legion::Settings[:llm][:embedding][:cache][:enabled] = true
        2.times { expect(submit(input: sample).status).to eq(200) }
        expect(calls.size).to eq(1)
        expect(meters.size).to eq(2)
        expect(prompts.map { |event| event[:request_id] }).to eq(meters.map { |event| event[:request_id] })
        expect(meters.first).to include(cache_hit: false, input_tokens: 7, provider_submitted: true)
        expect(meters.last).to include(cache_hit: true, input_tokens: 7, provider_submitted: false, cost_usd: 0)
        expect(meters.last[:context_accounting]).to include(usage_by_submission: [], reported_usage: {})
      end

      it 'keeps unreported submissions distinct from cache service on a later lane' do
        Legion::Settings[:llm][:embedding][:cache][:enabled] = true
        expect(submit(input: sample, headers: { 'HTTP_X_LEGION_INSTANCE' => 'fallback' }).status).to eq(200)
        @fault = :busy
        expect(submit(input: sample).status).to eq(200)
        expect(calls.map(&:first)).to eq(%w[fallback primary])
        expect(meters.last).to include(cache_hit: true, provider_submitted: true, provider_instance: 'fallback')
        expect(meters.last).not_to have_key(:cost_usd)
        expect(meters.last[:route_attempt_details]).to contain_exactly(include(provider_instance: 'primary', status: :failure))
        expect(meters.last[:context_accounting]).to include(usage_complete: false, reported_usage: {})
      end

      it 'retains admitted failed usage without returning malformed vectors' do
        @fault = :partial
        result = submit(input: batch)
        expect(result.status).to be >= 400
        expect(Legion::JSON.load(result.body)).not_to have_key(:data)
        expect_pair
        expect(meters.first).to include(status: 'failed', provider_submitted: true, route_attempts: calls.size)
        expect(meters.first.dig(:context_accounting, :reported_usage, :total_tokens)).to eq(calls.size * 7)
      end

      it 'records a routing rejection without inventing a submission or charging invalid input' do
        expect(submit(input: [1, 2]).status).to eq(400)
        expect(meters).to be_empty
        expect(prompts).to be_empty
        expect(submit(input: batch, dimensions: 3).status).to eq(400)
        expect(calls).to be_empty
        expect_pair
        expect(meters.first).to include(status: 'rejected', provider_submitted: false, route_attempts: 0)
        expect(meters.first.keys).not_to include(:provider, :model_id, :total_tokens, :cost_usd)
      end
    end
  end

  it 'leaves ordinary Ruby calls as one hash or an ordered array without assigning batch usage to an index' do
    result = Legion::LLM.embed(sample, model: 'embed-test', dimensions: 2)
    expect(result).to include(tokens: 7, vector: [1.0, -0.5])
    expect(result.keys).not_to include(:accounting, :usage_reported)
    results = Legion::LLM.embed_batch(batch, model: 'embed-test', dimensions: 2)
    expect(prompts).to be_empty
    expect(meters.size).to eq(2)
    expect(meters).to all(include(request_type: 'embedding', input_tokens: 7, total_tokens: 7))
    expect(meters.last.dig(:caller, :requested_by)).to include(type: :system)
    expect(results.map { |entry| entry[:index] }).to eq([0, 1, 2])
    expect(results).to all(satisfy { |entry| !entry.key?(:tokens) })
  end

  it 'cannot suppress metering by supplying additional Ruby options or a return listener' do
    reports = []
    Legion::LLM.embed(sample, model: 'embed-test', dimensions: 2, accounting: Object.new) { |count| reports << count }
    Legion::LLM.embed_batch(batch, model: 'embed-test', dimensions: 2, accounting: Object.new) { |count| reports << count }
    expect(reports).to eq([7, 7])
    expect(meters.map { |event| event[:total_tokens] }).to eq([7, 7])
    expect(prompts).to be_empty
  end

  it 'forwards the measured total once from each embedding helper' do
    helper = Object.new.extend(Legion::LLM::Helper)
    reports = []
    single = helper.llm_embed(sample, model: 'embed-test', dimensions: 2) { |count| reports << count }
    many = helper.llm_embed_batch(batch, model: 'embed-test', dimensions: 2) { |count| reports << count }
    expect(single).to include(tokens: 7, vector: [1.0, -0.5])
    expect(many.map { |entry| entry[:index] }).to eq([0, 1, 2])
    expect(reports).to eq([7, 7])
    expect(meters.map { |event| event[:total_tokens] }).to eq(reports)
  end

  it 'records one system event for a retried Ruby batch with unknown usage' do
    @fault = :busy
    Legion::LLM.embed_batch(batch, model: 'embed-test', dimensions: 2)
    expect(calls.map(&:first)).to eq(%w[primary fallback])
    expect(meters).to contain_exactly(include(route_attempts: 2, total_tokens: 7, provider_instance: 'fallback'))
    expect(meters.first[:context_accounting]).to include(usage_complete: false)
    @fault = :missing
    Legion::LLM.embed_batch(batch, model: 'embed-test', dimensions: 2)
    expect(meters.size).to eq(2)
    expect(meters.last.keys).not_to include(:input_tokens, :total_tokens)
    expect(prompts).to be_empty
  end
end
