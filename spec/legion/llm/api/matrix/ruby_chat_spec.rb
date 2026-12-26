# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/helper'
require 'legion/extensions/llm/openai/translator'
require 'legion/extensions/llm/vllm/translator'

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

  context 'when a service request skips conversation setup' do
    let(:prompts) { [] }
    let(:meters) { [] }

    before do
      allow(Legion::LLM::Audit).to receive(:emit_prompt) { |event| prompts << event }
      allow(Legion::LLM::Inference::Steps::Metering).to receive(:publish_or_spool) { |event| meters << event }
    end

    it 'links every pending client tool to the service response without creating history' do
      events = Queue.new
      allow(Legion::LLM::Audit).to receive(:emit_tools) { |event| events << event }
      tool = Legion::LLM::Types::ToolDefinition.build(name: 'preview', source: { type: :client, executable: true })
      pending = %w[first second].map { |id| FakeProvider::Fixtures.tool_call(name: tool.name, args: {}, id: id) }
      answer = FakeProvider::Fixtures.text_response('fast-model').with(text: '', tool_calls: pending, stop_reason: :tool_use)
      allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(answer)

      response = helper.llm_chat('Preview both.', caller: owner, tools: [tool], metadata: { client_tool_passthrough: true })
      audits = pending.map { events.pop(timeout: 5) }

      expect(response.conversation_id).to match(/\Aconv_[a-f0-9]+\z/)
      expect(audits.map { |event| event.dig(:tool_call, :id) }).to contain_exactly('first', 'second')
      (audits + prompts + meters).each do |event|
        expect(event).to include(request_id: response.request_id, conversation_id: response.conversation_id)
      end
      expect(Legion::LLM::Inference::Conversation.messages(response.conversation_id)).to be_empty
    end

    it 'shares one conversation ID across audit, metering and each returned response' do
      responses = [
        helper.llm_chat('First', caller: owner),
        helper.llm_chat('Second', caller: owner) { |_chunk| nil },
        helper.llm_chat('Third', caller: owner, conversation_id: 'chosen')
      ]
      ids = responses.map(&:conversation_id)
      expect(ids).to match([a_string_matching(/\Aconv_[a-f0-9]+\z/), a_string_matching(/\Aconv_[a-f0-9]+\z/), 'chosen'])
      expect(ids.uniq.size).to eq(3)
      expect(prompts.map { |event| event.fetch(:conversation_id) }).to eq(ids)
      expect(meters.map { |event| event.fetch(:conversation_id) }).to eq(ids)
      expect(prompts.map { |event| event.fetch(:request_id) }).to eq(meters.map { |event| event.fetch(:request_id) })
    end
  end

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

  context 'with a Ruby output schema' do
    let(:schema) do
      {
        title:                'Book details',
        type:                 'object',
        properties:           { name: { type: 'string' }, strict: { type: 'boolean' } },
        required:             %w[name strict],
        additionalProperties: false
      }.freeze
    end
    let(:definition) { { name: 'book', description: 'Selected book', strict: false, schema: schema }.freeze }

    it 'reports the submitted ceiling and only counters supplied by the terminal provider' do
      raw = Legion::JSON.dump({ name: 'Example', strict: false })
      answer = FakeProvider::Fixtures.text_response('fast-model').with(text: raw)
      usage = canonical::Usage.build(input_tokens: 20, output_tokens: 8, cache_read_tokens: 7, cache_write_tokens: 0)
      allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(answer.with(usage: usage), answer.with(usage: canonical::Usage.build))
      request = { messages: [{ role: :user, content: 'Choose.' }], schema: schema, max_tokens: 4096, include_metadata: true }
      measured = Legion::LLM.structured(**request).fetch(:metadata)
      missing = Legion::LLM.structured(**request).fetch(:metadata)
      expect(calls.map { |call| call.fetch(:params).max_tokens }).to eq([1024, 1024])
      expect(measured[:output_limit]).to eq(requested_max_tokens: 4096, effective_max_tokens: 1024)
      expect(measured[:tokens]).to eq(input: 20, output: 8, total: 28, cache_read: 7, cache_write: 0)
      expect(missing[:tokens]).to eq({})
    end

    %i[error max_tokens content_filter end_turn stop_sequence].product([false, true]).each do |reason, retrying|
      it "requires completion before reading structured output, stop=#{reason}, corrective request=#{retrying}" do
        Legion::Settings[:llm][:structured_output] = { retry_on_parse_failure: true, max_retries: 1 }
        raw = Legion::JSON.dump({ name: 'private-fragment', strict: false })
        answer = FakeProvider::Fixtures.text_response('fast-model')
        replies = [answer.with(text: raw, stop_reason: reason)]
        replies.unshift(answer.with(text: 'invalid input')) if retrying
        allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(*replies)
        result = Legion::LLM.structured(
          messages: [{ role: :user, content: 'Choose.' }], system: 'Return a book.', schema: schema,
          tools: [], tool_choice: { mode: :none }, debate: false, caller: owner
        )
        expect(calls.size).to eq(retrying ? 2 : 1)
        if %i[end_turn stop_sequence].include?(reason)
          expect(result).to include(valid: true, data: { name: 'private-fragment', strict: false }, raw: raw)
        else
          expect(result).to include(valid: false, data: nil)
          expect(result.inspect).not_to include('private-fragment')
        end
        expect(result[:retried]).to be(true) if retrying
      end
    end

    it 'keeps the original Ruby member while reserving the complete dispatch envelope' do
      request = Legion::LLM::Inference::Request.from_chat_args(message: 'Choose.', schema: schema)
      format = { type: 'json_schema', json_schema: { schema: schema } }
      explicit = request.with(response_format: format)
      router = Legion::LLM::Router.new(request: request, operation: :chat, body_model: nil)
      other = Legion::LLM::Router.new(request: explicit, operation: :chat, body_model: nil)
      expect(request.response_format).to eq(type: :json_schema, schema: schema)
      expect(request.dispatch_response_format).to eq(format)
      expect(router.required_capabilities).to include(:structured_output)
      expect(router.input_bound).to eq(other.input_bound)
    end

    it 'does not treat a document title as the format name or add a strictness constraint' do
      raw = Legion::JSON.dump({ name: 'Example', strict: false })
      allow(FakeProvider::Fixtures).to receive(:chat_response).and_return(FakeProvider::Fixtures.text_response('fast-model').with(text: raw))
      result = Legion::LLM.structured(messages: [{ role: 'user', content: 'Choose.' }], schema: schema)
      expect(result).to include(valid: true, data: { name: 'Example', strict: false }, raw: raw)
      expect(calls.fetch(0).fetch(:params).response_format).to eq(type: 'json_schema', json_schema: { schema: schema })
    end

    [false, true].each do |stream|
      it "renders the same named schema exactly once for Ruby and HTTP forms with stream=#{stream}" do
        expected = { type: 'json_schema', json_schema: definition }
        helper.llm_chat(message: 'Choose.', stream: stream, schema: definition)
        helper.llm_chat(message: 'Choose.', stream: stream, response_format: definition.merge(type: :json_schema))
        helper.llm_chat(message: 'Choose.', stream: stream, response_format: expected)
        expect(calls.size).to eq(3)
        calls.each do |call|
          request = canonical::Request.build(messages: call.fetch(:messages), params: call.fetch(:params), stream: stream,
                                             metadata: { model: 'fast-model' })
          expect(request.params.response_format).to eq(expected)
          expect(Legion::Extensions::Llm::Openai::Translator.new.render_request(request)[:response_format]).to eq(expected)
          expect(Legion::Extensions::Llm::Vllm::Translator.new.render_request(request)[:response_format]).to eq(expected)
        end
      end
    end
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
        expect(params.response_format).to eq(type: 'json_schema', json_schema: { schema: { type: 'object' } })
        expect(result.routing).to include(provider: :other, instance: :spare)
        expect(chunks.size).to eq(stream ? 3 : 0)
      end
    end
  end
end
