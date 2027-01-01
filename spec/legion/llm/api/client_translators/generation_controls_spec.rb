# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/api/client_translators/shared_extractors'

RSpec.describe Legion::LLM::API::ClientTranslators::SharedExtractors do
  let(:schema) { { type: 'object', properties: { count: { type: 'integer' } }, required: ['count'], additionalProperties: false } }

  it 'leaves absent controls alone and does not promote unrelated body fields' do
    body = { model: 'hint', provider: 'example', text: { verbosity: 'low' }, output_config: { effort: 'high' } }
    expect(described_class.generation_params(body: body)).to be_nil
    expect(described_class.generation_controls(body: body)).to eq({})
  end

  it 'keeps native limits, zero sampling values and typed stop sequences' do
    sampling = { temperature: 0, top_p: 0.9, top_k: 42, frequency_penalty: 0, presence_penalty: -0.5, seed: 0 }
    body = { tokens: { max: 137 }, generation: sampling, stop: { sequences: ['END'] } }
    expect(described_class.generation_controls(body: body)).to eq(body)
  end

  it 'retains explicit native controls when the corresponding header is blank' do
    controls = described_class.inference_controls(
      body: {}, env: { 'HTTP_X_LEGION_INSTANCE' => ' ', 'HTTP_X_LEGION_MODEL' => 'selected' },
      instance: 'chosen', model: 'original'
    )
    expect(controls.fetch(:routing_headers)).to eq('HTTP_X_LEGION_INSTANCE' => 'chosen', 'HTTP_X_LEGION_MODEL' => 'selected')
  end

  it 'keeps a body tier advisory and rejects non-string hints' do
    expect(described_class.inference_controls(body: { tier: 'cloud' }, env: {})[:routing_headers]).to be_empty
    expect { described_class.tier_hint(value: 1) }.to raise_error(Legion::LLM::Errors::InvalidRequest)
  end

  it 'preserves the complete named schema across Chat and Responses formats' do
    definition = { name: 'answer', description: 'Selected count', strict: false, schema: schema }
    expected = { type: 'json_schema', json_schema: definition }
    chat = { response_format: expected, max_completion_tokens: 137, stop: 'END', temperature: 0 }
    responses = { text: { format: definition.merge(type: 'json_schema') }, max_output_tokens: 137, stop_sequences: 'END', temperature: 0 }
    controls = { response_format: expected, tokens: { max: 137 }, generation: { temperature: 0 }, stop: { sequences: ['END'] } }
    [chat, responses].each do |body|
      before = Legion::JSON.dump(body)
      expect(described_class.generation_controls(body: body)).to eq(controls)
      expect(Legion::JSON.dump(body)).to eq(before)
    end
  end

  it 'does not invent names or strictness for unnamed schemas' do
    format = { type: 'json_schema', schema: schema }
    [{ output_config: { format: format } }, { output_format: format }, { schema: schema }, { json_schema: schema }].each do |body|
      expect(described_class.generation_controls(body: body)).to eq(response_format: { type: 'json_schema', json_schema: { schema: schema } })
    end
  end

  it 'unwraps a named schema shorthand once and preserves explicit schema documents' do
    definition = { name: 'answer', description: 'Selected count', strict: false, schema: schema }
    expected = { type: 'json_schema', json_schema: definition }
    expect(described_class.generation_controls(body: { schema: definition })).to eq(response_format: expected)
    explicit = { type: 'json_schema', json_schema: { schema: definition } }
    expect(described_class.generation_controls(body: { response_format: explicit })).to eq(response_format: explicit)
  end

  it 'preserves JSON object mode without manufacturing a schema' do
    params = described_class.generation_params(body: { text: { format: { type: 'json_object' } } })
    expect(params).to be_a(Legion::Extensions::Llm::Canonical::Params)
    expect(params.response_format).to eq(type: 'json_object')
  end

  [
    { max_tokens: 0 }, { max_output_tokens: -1 }, { max_completion_tokens: 1.5 }, { num_predict: false },
    { tokens: 10 }, { tokens: { max: '137' } }, { temperature: 'warm' }, { generation: [] },
    { generation: { seed: 0.5 } }, { stop: ['END', 1] }, { stop: {} }, { response_format: 1 },
    { response_format: { type: 'json_schema', json_schema: { name: 'missing' } } },
    { text: { format: { type: 'json_schema', schema: [] } } },
    { output_config: { format: { type: 'json_schema', schema: {}, strict: 'false' } } }
  ].each do |body|
    it "rejects invalid controls #{body.inspect} before routing" do
      expect { described_class.generation_controls(body: body) }.to raise_error(Legion::LLM::Errors::InvalidRequest)
    end
  end
end
