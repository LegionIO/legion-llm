# frozen_string_literal: true

require 'spec_helper'
require 'rack/mock'
require 'sinatra/base'
require 'legion/llm/api/response_delivery'

RSpec.describe Legion::LLM::API::ResponseDelivery do
  let(:env) { Rack::MockRequest.env_for('http://localhost/reply', method: 'POST', 'rack.response_finished' => []) }
  let(:receipt) do
    {
      advisory_id: 'proposal', identity: 'principal',
      applied: {
        conversation_id: 'conversation', exchange_id: 'turn', context_key: 'scope', agent_id: 'agent',
        adjustment_ids: [+'preference', 'preference'], trace_ids: ['trace'], behavioral_synapse_ids: ['behavior'],
        prompt: 'unpublished', response_stats: { details: 'unpublished' }
      }
    }
  end
  let(:executor) { Struct.new(:delivery_receipt).new(receipt) }
  let(:recordings) { [] }
  let(:json) { Legion::JSON.dump({ id: 'reply', text: 'visible' }) }

  before do
    sink = recordings
    gaia = Module.new
    gaia.define_singleton_method(:record_response_applied) { |**fields| sink << fields }
    stub_const('Legion::Gaia', gaia)
  end

  def rendered!(response_id: 'reply', **)
    described_class.rendered!(env: env, executor: executor, response_id: response_id)
  end

  def wrap(body:, **)
    described_class.wrap(env: env, body: body)
  end

  def finish!(status: 200, error: nil, **)
    env.fetch('rack.response_finished').reverse_each { |hook| hook.call(env, status, {}, error) }
  end

  def deliver_json(**)
    rendered!
    body = wrap(body: json)
    body.each { |part| expect(part).to eq(json) }
    body.close
    body
  end

  it 'binds only immutable identifiers after the entire JSON body is written, closed and finished' do
    rendered!
    rendered!
    body = wrap(body: json)
    expect(body).not_to respond_to(:to_ary)
    expect(body.inspect).not_to include('principal', 'visible')
    expect(env['rack.response_finished'].size).to eq(1)
    receipt[:applied][:adjustment_ids].first.replace('changed')
    receipt[:applied][:trace_ids].clear
    expect(recordings).to be_empty
    body.each { |part| expect(part).to eq(json) }
    expect(recordings).to be_empty
    2.times { body.close }
    expect(recordings).to be_empty
    2.times { finish! }
    expect(recordings).to eq([{
                               advisory_id: 'proposal', identity: 'principal',
      applied: {
        conversation_id: 'conversation', exchange_id: 'turn', context_key: 'scope', agent_id: 'agent',
        adjustment_ids: ['preference'], trace_ids: ['trace'], behavioral_synapse_ids: ['behavior'],
        response_id: 'reply', delivery_status: :sent
      }
                             }])
  end

  it 'tracks the actual Sinatra stream until successful Rack completion without buffering the response' do
    stream = Sinatra::Helpers::Stream.new do |out|
      out << "data: first\n\n"
      out << "data: final\n\n"
      rendered!
    end
    body = wrap(body: stream)
    expect(body.each.to_a).to eq(["data: first\n\n", "data: final\n\n"])
    expect(stream).to be_closed
    expect(recordings).to be_empty
    body.close
    expect(recordings).to be_empty
    finish!
    expect(recordings).to contain_exactly(include(applied: include(response_id: 'reply', delivery_status: :sent)))
  end

  it 'leaves response bodies alone on a server without the Rack finish callback' do
    env.delete('rack.response_finished')
    expect(executor).not_to receive(:delivery_receipt)
    rendered!
    expect(wrap(body: json)).to equal(json)
    expect(recordings).to be_empty
  end

  it 'accepts a single visible adjustment only when it is in the applied set' do
    receipt[:applied][:visible_adjustment_ids] = ['unselected']
    deliver_json
    finish!
    expect(recordings).to be_empty
  end

  it 'drops visible adjustment attribution if the response fails after rendering' do
    receipt[:applied][:visible_adjustment_ids] = ['preference']
    deliver_json
    finish!(error: IOError.new('write failed'))
    expect(recordings).to be_empty
  end

  it 'does not infer a delivery from provider success or body closure alone' do
    rendered!
    body = wrap(body: json)
    body.close
    finish!
    expect(recordings).to be_empty
  end

  it 'rejects an empty body' do
    rendered!
    body = wrap(body: '')
    body.each { |part| expect(part).to be_empty }
    body.close
    finish!
    expect(recordings).to be_empty
  end

  it 'does not credit an unsuccessful render, even when a stream writes a partial response and closes' do
    stream = Sinatra::Helpers::Stream.new { |out| out << 'partial' }
    body = wrap(body: stream)
    body.each { |part| expect(part).to eq('partial') }
    body.close
    finish!
    expect(recordings).to be_empty
  end

  it 'rejects a short read and never credits a later duplicate callback' do
    rendered!
    body = wrap(body: %w[first last])
    expect(body.each.first).to eq('first')
    body.close
    2.times { finish! }
    expect(recordings).to be_empty
  end

  it 'remembers a failed write even if a stream handles the disconnect and returns normally' do
    caught = []
    stream = Sinatra::Helpers::Stream.new do |out|
      begin
        out << 'partial'
      rescue Errno::EPIPE => e
        caught << e
      end
      out << 'done'
      rendered!
    end
    body = wrap(body: stream)
    body.each { |part| raise Errno::EPIPE if part == 'partial' }
    body.close
    finish!
    expect(caught).to contain_exactly(a_kind_of(Errno::EPIPE))
    expect(recordings).to be_empty
  end

  it 'propagates a failed body close and withholds credit on retry' do
    rendered!
    content = [json]
    content.define_singleton_method(:close) { raise IOError, 'close failed' }
    body = wrap(body: content)
    body.each { |part| expect(part).to eq(json) }
    expect { body.close }.to raise_error(IOError, 'close failed')
    body.close
    finish!
    expect(recordings).to be_empty
  end

  it 'rejects a terminal write error even when Puma supplies a nil callback error from ensure' do
    body = deliver_json
    expect do
      raise IOError, 'flush failed'
    ensure
      body.close
      finish!
    end.to raise_error(IOError, 'flush failed')
    expect(recordings).to be_empty
  end

  it 'rejects an early callback before the body has closed' do
    rendered!
    body = wrap(body: json)
    body.each { |part| expect(part).to eq(json) }
    finish!
    body.close
    finish!
    expect(recordings).to be_empty
  end

  it 'rejects a server-reported failure even when response bytes have already been consumed' do
    deliver_json
    finish!(error: IOError.new('cancelled'))
    finish!
    expect(recordings).to be_empty
  end

  it 'checks the connection when Puma supplies its close predicate' do
    deliver_json
    env['puma.connection_closed?'] = -> { true }
    finish!
    expect(recordings).to be_empty
  end

  [202, 204, 206, 302, 403, 500].each do |code|
    it "denies credit for a final HTTP #{code} status" do
      deliver_json
      finish!(status: code)
      expect(recordings).to be_empty
    end
  end

  it 'does not credit an untrusted or unapplied result, missing correlation or a contradictory outcome' do
    values = receipt[:applied]
    invalid = [{ exchange_id: nil }, { conversation_id: '' }, { identity: 'other' }, { advisory_id: 'other' }, { response_id: 'other' },
               { success: false }, { delivered: false }, { error: 'rejected' }, { outcome: :partial }, { delivery_status: :sent },
               { adjustment_ids: [], trace_ids: [], behavioral_synapse_ids: [] }, { trace_ids: [''] }]
    invalid.each do |change|
      executor.delivery_receipt = receipt.merge(applied: values.merge(change))
      rendered!
    end
    [nil, receipt.merge(identity: ' '), receipt.merge(advisory_id: nil), receipt.merge(error: true)].each do |candidate|
      executor.delivery_receipt = candidate
      rendered!
    end
    executor.delivery_receipt = receipt
    rendered!(response_id: ' ')
    body = wrap(body: json)
    body.each { |part| expect(part).to eq(json) }
    body.close
    finish!
    expect(recordings).to be_empty
  end

  it 'ignores a loaded optional GAIA plugin that has no receipt operation' do
    stub_const('Legion::Gaia', Module.new)
    deliver_json
    expect { finish! }.not_to raise_error
    expect(recordings).to be_empty
  end

  it 'reports the original operational exception once without logging receipt parameters' do
    failure = IOError.new('unavailable')
    allow(Legion::Gaia).to receive(:record_response_applied).and_raise(failure)
    body = deliver_json
    expect(body).to receive(:handle_exception).once.with(equal(failure), level: :warn, operation: :record_response_delivery)
    2.times { finish! }
  end

  it 'preserves programming error identity for the Rack server' do
    failure = ArgumentError.new('invalid callback signature')
    allow(Legion::Gaia).to receive(:record_response_applied).and_raise(failure)
    deliver_json
    expect { finish! }.to raise_error(ArgumentError) { |error| expect(error).to equal(failure) }
    finish!
    expect(Legion::Gaia).to have_received(:record_response_applied).once
  end
end
