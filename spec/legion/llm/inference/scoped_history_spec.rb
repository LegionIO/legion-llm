# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::Executor, 'principal-scoped conversation history' do
  let(:history) { Legion::LLM::Inference::Conversation }
  let(:public_id) { 'shared-thread' }
  let(:owner) { { type: :human, principal_id: 'person-one', issuer: 'login', tenant_id: 'tenant', identity: 'same-name' } }
  let(:other) { owner.merge(principal_id: 'person-two') }

  before do
    history.reset!
    Legion::Settings[:llm][:conversation][:auto_compact] = false
    Legion::Settings[:llm][:context_curation][:enabled] = false
    Legion::Settings[:llm][:context_curation][:archive_dropped_turns] = false
  end

  after { history.reset! }

  def executor_for(principal:, text: 'continue', conversation_id: public_id, **)
    request = Legion::LLM::Inference::Request.build(
      conversation_id: conversation_id, messages: [{ role: :user, content: text }],
      caller: { requested_by: principal, context: { requested_by: owner } }, metadata: { requested_by: owner }
    )
    described_class.new(request)
  end

  def loaded_text(executor)
    executor.send(:step_context_load)
    Array(executor.enrichments['context:conversation_history']).map { |row| row[:content] }
  end

  it 'keeps generated and tool rows with the same principal, separate from other logins and the public ID' do
    writer = executor_for(principal: owner, text: 'first question')
    tool = Legion::Extensions::Llm::Canonical::Message.build(role: :tool, content: 'private result', tool_call_id: 'call-one')
    allow(writer).to receive(:context_store_generated_messages).and_return([tool])
    writer.instance_variable_set(:@raw_response, Legion::Extensions::Llm::Canonical::Response.build(text: 'private reply'))
    writer.send(:step_context_store)
    key = history.history_key(request: writer.request)
    expect(writer.request.conversation_id).to eq(public_id)
    expect(history.messages(key).first[:conversation_id]).to eq(public_id)
    expect(history.messages(public_id)).to be_empty
    expect(history.replay_state(conversation_id: key)).to be_frozen
    expect(history.replay_state(conversation_id: public_id)).to be_nil

    followup = executor_for(principal: owner.merge(identity: 'renamed'))
    expect(loaded_text(followup)).to eq(['first question', 'private result', 'private reply'])
    [other, owner.merge(issuer: 'second-login'), owner.merge(tenant_id: 'other'), owner.merge(type: :service),
     owner.except(:principal_id), nil].each do |principal|
      expect(loaded_text(executor_for(principal: principal))).to be_empty
    end
    expect(loaded_text(executor_for(principal: nil, conversation_id: key.to_s))).to be_empty
  end

  it 'separates trusted projects without accepting a client project override' do
    project = owner.merge(project: 'project-one')
    executor_for(principal: project, text: 'project-specific note').send(:step_context_store)
    expect(loaded_text(executor_for(principal: project))).to eq(['project-specific note'])
    expect(loaded_text(executor_for(principal: owner.merge(project: 'project-two')))).to be_empty

    request = Legion::LLM::Inference::Request.build(
      conversation_id: public_id, messages: ['continue'],
      caller: { requested_by: owner, context: { project: 'project-one' } }, metadata: { project: 'project-one' }
    )
    expect(loaded_text(described_class.new(request))).to be_empty
  end

  it 'keeps background curation and sticky tool results in the owner record' do
    writer = executor_for(principal: owner, text: 'earlier question')
    key = history.history_key(request: writer.request)
    Legion::Settings[:llm][:context_curation][:enabled] = true
    allow(Legion::LLM::Inference::Background).to receive(:post).and_return(true)
    writer.send(:step_context_store)
    expect(Legion::LLM::Inference::Background).to have_received(:post).with(workload: :curation, key: key)

    allow(writer).to receive(:registry_tool_snapshot).and_return(deferred: [], by_name: {})
    writer.step_sticky_runners
    writer.instance_variable_get(:@pending_tool_history) << { tool_name: 'lookup', args: { query: 'private lookup' }, result: '{}' }
    writer.step_sticky_persist
    reader = executor_for(principal: owner)
    reader.step_tool_history_inject
    expect(reader.enrichments.fetch('tool:call_history')[:content]).to include('private lookup')
    stranger = executor_for(principal: other)
    stranger.step_tool_history_inject
    expect(stranger.enrichments).not_to have_key('tool:call_history')
    expect(history.read_sticky_state(public_id)).to be_empty
  end

  it 'uses the existing conversation limit and never rehydrates an owner from unscoped history after restart' do
    Legion::Settings[:llm][:conversation][:max_conversations] = 1
    executor_for(principal: owner, text: 'first').send(:step_context_store)
    executor_for(principal: other, text: 'second').send(:step_context_store)
    expect(loaded_text(executor_for(principal: owner))).to be_empty
    expect(loaded_text(executor_for(principal: other))).to eq(['second'])
    history.reset!
    history.append(public_id, role: :user, content: 'legacy')
    expect(loaded_text(executor_for(principal: nil))).to eq(['legacy'])
    expect(loaded_text(executor_for(principal: owner))).to be_empty
  end

  it 'keeps owner history in process when the archive cannot enforce owner scope' do
    key = history.history_key(request: executor_for(principal: owner).request)
    curator = Legion::LLM::Context::Curator.new(conversation_id: key)
    allow(curator).to receive(:archive_backend).and_return(:local)
    Legion::Settings[:llm][:context_curation].merge!(archive_dropped_turns: true, target_context_tokens: 1, archive_preserve_recent: 1)
    rows = [{ role: :user, content: 'prior private question' }, { role: :assistant, content: 'prior private answer' }]
    expect(curator.prepare_archive(messages: rows, conversation_id: key)).to be_nil
    expect(curator.prepare_archive(messages: rows, conversation_id: public_id)).to include(backend: :local)
  end

  it 'keeps public knowledge while excluding legacy conversation archives from general and tagged searches' do
    executor = executor_for(principal: owner)
    fact = { id: 'one', content: 'public fact' }
    legacy = { id: 'two', content: 'other owner', tags: ['llm_conversation_history'] }
    allow(executor).to receive(:apollo_retrieve_general).and_return([legacy, fact])
    expect(executor).not_to receive(:apollo_retrieve_conversation_history)
    result = executor.send(:apollo_retrieve, query: 'prior question', strategy: :rag)
    expect(result[:entries]).to eq([fact])
  end

  it 'keeps guided replies and inherited context out of shared capture without disabling ordinary capture' do
    Legion::Settings[:llm][:knowledge_capture].merge!(enabled: true, local_ingest_enabled: true)
    writer = executor_for(principal: owner, text: 'guided question')
    allow(writer).to receive(:gaia_guidance_dispatched?).and_return(true)
    writer.instance_variable_set(:@raw_response, Legion::Extensions::Llm::Canonical::Response.build(text: 'guided answer'))
    writer.send(:step_context_store)
    continuation = executor_for(principal: owner)
    expect(loaded_text(continuation)).to include('guided answer')
    [writer, continuation].each do |executor|
      expect(executor).not_to receive(:current_response)
      expect(executor.send(:knowledge_capture_requested?)).to be(false)
      executor.step_knowledge_capture(async: false)
    end
    ordinary = executor_for(principal: other)
    allow(ordinary).to receive(:local_capture_enabled?).and_return(true)
    expect(ordinary.send(:knowledge_capture_requested?)).to be(true)
  end
end
