# frozen_string_literal: true

require 'spec_helper'
require 'rack/mock'
require 'legion/llm/api/response_delivery'

RSpec.describe Legion::LLM::API::ResponseDelivery, 'ordinary visible replies' do
  let(:history) { Legion::LLM::Inference::Conversation }
  let(:message) { Legion::Extensions::Llm::Canonical::Message }
  let(:env) { Rack::MockRequest.env_for('http://localhost/reply', 'rack.response_finished' => []) }
  let(:recordings) { [] }
  let(:text) { 'The orchard opens at noon.' }
  let(:key) { history.history_key(conversation_id: 'garden', requested_by: { type: :human, principal_id: 'owner' }) }
  let(:result) do
    history.ingest_turn(conversation_id: key, messages: [message.build(content: 'When is the orchard open?')],
                        assistant_message: message.build(role: :assistant, content: text), generated_messages: [])
  end
  let(:target) do
    { plain: true, conversation_id: key, generation: result[:generation],
      prompt_id: result[:request_messages].first[:id], message_id: result[:assistant_message][:id] }
  end
  let(:receipt) do
    { identity: 'owner', advisory_id: 'proposal',
      applied: { conversation_id: 'garden', exchange_id: 'turn', adjustment_ids: ['hint'],
                 behavioral_synapse_ids: [], trace_ids: [] } }
  end
  let(:renderer) { double('renderer', rendered_reply_target: target, delivery_receipt: receipt) }

  before do
    history.reset!
    sink = recordings
    gaia = Module.new
    gaia.define_singleton_method(:record_response_applied) do |**fields, &reader|
      sink << [fields, reader&.call, reader]
    end
    stub_const('Legion::Gaia', gaia)
  end

  after { history.reset! }

  def render(content: text, progress: nil, rack: env)
    count = recordings.length
    described_class.rendered!(env: rack, executor: renderer, response_id: 'reply', progress:) { content }
    wire = Legion::JSON.dump({ content: content })
    body = described_class.wrap(env: rack, body: wire)
    body.each { |part| expect(part).to eq(wire) }
    body.close
    expect(recordings.size).to eq(count)
  end

  def finish(error: nil, rack: env)
    rack.fetch('rack.response_finished').reverse_each { |hook| hook.call(rack, 200, {}, error) }
  end

  it 'shares the confirmed answer once, without retaining its content or querying history' do
    expect(history).not_to receive(:messages)
    render
    2.times { finish }
    expect(recordings.size).to eq(1)
    fields, visible, reader = recordings.first
    expect(visible).to eq(text)
    expect(Legion::JSON.dump(fields)).not_to include(text)
    expect(reader.call).to be_nil
  end

  it 'does not expose a different answer or one deleted before the write completes' do
    render
    history.tombstone_item(conversation_id: key, item_id: target[:message_id])
    finish
    expect(recordings.first.drop(1)).to eq([nil, nil])
  end

  it 'rejects a rendered candidate with different content' do
    render(content: 'The orchard opens at dawn.')
    finish
    expect(recordings.first.drop(1)).to eq([nil, nil])
  end

  it 'does not transfer a visible answer to a receipt for another conversation' do
    receipt[:applied][:conversation_id] = 'field'
    render
    finish
    expect(recordings.first.drop(1)).to eq([nil, nil])
  end

  it 'does not reuse earlier narration as a terminal comparison' do
    target[:terminal_bytes] = text.bytesize
    render(content: "Checking.\n#{text}", progress: ['Checking.'])
    finish
    expect(recordings.first.drop(1)).to eq([nil, nil])
  end

  it 'withholds a progress transcript even when the terminal text needs no trimming' do
    target[:terminal_bytes] = text.bytesize
    render(progress: ['Checking.'])
    finish
    expect(recordings.first.drop(1)).to eq([nil, nil])
  end

  it 'cannot use a second Rack completion to reinterpret an earlier narrated answer as plain' do
    target[:terminal_bytes] = text.bytesize
    render(content: "Checking.\n#{text}")
    finish
    other = Rack::MockRequest.env_for('http://localhost/reply', 'rack.response_finished' => [])
    render(rack: other)
    finish(rack: other)
    expect(recordings.map { |row| row.drop(1) }).to eq([[nil, nil], [nil, nil]])
  end

  it 'checks the connection belonging to each Rack completion' do
    other = Rack::MockRequest.env_for('http://localhost/reply', 'rack.response_finished' => [])
    render(rack: other)
    other['puma.connection_closed?'] = -> { true }
    finish(rack: other)
    expect(recordings).to be_empty
  end

  it 'does not confirm a failed write' do
    render
    finish(error: IOError.new('disconnected'))
    expect(recordings).to be_empty
  end
end
