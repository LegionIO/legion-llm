# frozen_string_literal: true

require_relative 'matrix_helper'
require 'legion/llm/api/native/helpers'
require 'legion/llm/api/native/inference'
require 'legion/llm/api/namespaces/native/inference'
require 'legion/llm/api/translators/openai_request'
require 'legion/llm/api/openai/chat_completions'

RSpec.describe 'Server execution and client tool handoff', type: :request do
  before do
    MatrixHelper.configure_for_fake!
    MatrixHelper.register_legion_tool!
    allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_call_original
  end

  after do
    MatrixHelper.unregister_legion_tool!
    MatrixHelper.restore_started_state!
  end

  def submit(native:, stream:, name: 'fixture_lookup', **)
    schema = { name: name, description: 'Fixture', parameters: { type: 'object', properties: { city: { type: 'string' } } } }
    tool = native ? schema : { type: 'function', function: schema }
    path = native ? '/api/llm/inference' : '/v1/chat/completions'
    request = { model: MatrixHelper::FAKE_MODEL, messages: [{ role: 'user', content: 'list legionio tools' }], stream: stream, tools: [tool] }
    response = FakeProvider.with_scenario(:server_tool_legion) do
      Rack::MockRequest.new(app).post(
        path, input: Legion::JSON.dump(request), 'CONTENT_TYPE' => 'application/json',
        'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
      )
    end
    expect(response.status).to eq(200), response.body
    expect(response.body).not_to include('Passthrough to client:')
    response.body
  end

  def client_calls(bytes:, native:, stream:, pending:, **)
    events = stream ? MatrixHelper.parse_sse(bytes) : [[nil, Legion::JSON.load(bytes)]]
    if native
      done = stream ? events.to_h.fetch('done') : events.first.last.fetch(:data)
      expect(done[:requires_tool_result]).to eq(pending)
      expect(done[:stop_reason]).to eq(pending ? 'tool_use' : 'end_turn')
      expect(done.fetch(:tool_calls)).to all(include(source: 'client', status: 'pending'))
      return done.fetch(:tool_calls)
    end

    choices = events.filter_map { |_, item| item&.dig(:choices, 0) }
    expect(choices.last[:finish_reason]).to eq(pending ? 'tool_calls' : 'stop')
    calls = choices.flat_map { |choice| Array((choice[:message] || choice[:delta])&.[](:tool_calls)) }
    expect(calls.flat_map(&:keys)).not_to include(:source, :status)
    calls
  end

  def mix_client_call(mode:, **)
    allow(FakeProvider::Fixtures).to receive(:server_tool_legion_response).and_wrap_original do |original, model|
      response = original.call(model)
      next response if mode == :later && response.tool_calls.any?

      call = FakeProvider::Fixtures.tool_call(name: 'fixture_lookup', args: { city: 'Synthetic' }, id: 'fixture-1')
      response.with(text: '', tool_calls: [*response.tool_calls, call], stop_reason: :tool_use)
    end
  end

  %i[namespaces legacy].each do |tree|
    context "with #{tree} routes" do
      let(:app) do
        Class.new(Sinatra::Base) do
          set :host_authorization, permitted: :any
          helpers Legion::Logging::Helper
          if tree == :namespaces
            register Sinatra::Namespace
            helpers Legion::LLM::API::Namespaces::Helpers
            namespace('/api/llm/inference') { register Legion::LLM::API::Namespaces::Native::Inference }
            register Legion::LLM::API::Namespaces::OpenAI::Chat::Completions
          else
            register Legion::LLM::API::Native::Helpers
            register Legion::LLM::API::Native::Inference
            register Legion::LLM::API::OpenAI::ChatCompletions
          end
        end
      end

      [false, true].repeated_permutation(2) do |native, stream|
        context "on #{native ? 'native' : 'Chat'} with stream=#{stream}" do
          modes = stream ? %i[buffered unbuffered] : [:buffered]
          %i[server same later].product([false, true], modes).each do |mode, failure, buffering|
            it "executes server tool once and preserves the #{mode} handoff, failure=#{failure}, #{buffering}" do
              Legion::Settings[:llm][:streaming][:tool_call_buffering] = buffering
              allow(MatrixHelper::FakeLegionEcho).to receive(:call).and_raise(ArgumentError, 'fixture tool failed') if failure
              mix_client_call(mode: mode) unless mode == :server
              bytes = submit(native: native, stream: stream)
              expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
              expect(bytes).to include('call_fake_legion', failure ? 'fixture tool failed' : 'echo:ping')
              expect(FakeProvider.calls.size).to eq(mode == :same ? 1 : 2)
              calls = client_calls(bytes: bytes, native: native, stream: stream, pending: mode != :server)
              if mode == :server
                expect(calls).to be_empty
              else
                expect(calls.filter_map { |call| call.dig(:function, :name) }).to eq(['fixture_lookup'])
                expect(calls.filter_map { |call| call[:id] }).to eq(['fixture-1'])
                arguments = calls.filter_map { |call| call.dig(:function, :arguments) }.join
                expect(Legion::JSON.load(arguments)).to eq(city: 'Synthetic')
              end
            end
          end

          %i[client_tool_passthrough_pending_response client_tool_passthrough_pending_source_nil_response].each do |scenario|
            it "treats #{scenario} as pending despite an end_turn provider stop" do
              audits = Queue.new
              allow(Legion::LLM::Audit).to receive(:emit_tools) { |event| audits << event }
              response = FakeProvider::Fixtures.public_send(scenario, MatrixHelper::FAKE_MODEL)
              allow(FakeProvider::Fixtures).to receive(:server_tool_legion_response).and_return(response)
              bytes = submit(native: native, stream: stream, name: 'exec_command')
              calls = client_calls(bytes: bytes, native: native, stream: stream, pending: true)
              expect(calls.filter_map { |call| call.dig(:function, :name) }).to eq(['exec_command'])
              expect(MatrixHelper::FakeLegionEcho).not_to have_received(:call)
              expect(bytes).not_to include('event: tool-result', 'event: tool-error')
              audit = audits.pop(timeout: 5)
              expect(audit.fetch(:tool_call)).to include(status: :pending, source: { type: :client })
              expect(audit.fetch(:tool_call)).not_to have_key(:finished_at)
              expect(audit).not_to have_key(:result)
            end
          end
        end
      end

      it 'renders native canonical text blocks as ordered text' do
        canonical = Legion::Extensions::Llm::Canonical
        allow(FakeProvider::Fixtures).to receive(:stream_response) do |*, &emit|
          parts = ['Answer. ', 'Next.'].map { |text| canonical::ContentBlock.text(text) }
          emit.call(canonical::Chunk.text_delta(delta: parts, request_id: 'request'))
          emit.call(canonical::Chunk.done(request_id: 'request', stop_reason: :end_turn))
          FakeProvider::Fixtures.text_response(MatrixHelper::FAKE_MODEL).with(text: 'Answer. Next.')
        end
        bytes = submit(native: true, stream: true)
        events = MatrixHelper.parse_sse(bytes).to_h
        expect(events.dig('text-delta', :delta)).to eq('Answer. Next.')
        expect(events.dig('done', :content)).to eq('Answer. Next.')
      end

      [false, true].each do |stream|
        it "accepts a replay of its own native handoff with stream=#{stream}" do
          mix_client_call(mode: :same)
          bytes = submit(native: true, stream: stream)
          calls = client_calls(bytes: bytes, native: true, stream: stream, pending: true)
          messages = [
            { role: 'user', content: 'list legionio tools' },
            { role: 'assistant', content: '', tool_calls: calls },
            { role: 'tool', tool_call_id: 'fixture-1', content: 'fixture result' }
          ]
          response = Rack::MockRequest.new(app).post(
            '/api/llm/inference', 'CONTENT_TYPE' => 'application/json',
            input: Legion::JSON.dump({ model: MatrixHelper::FAKE_MODEL, messages: messages, stream: stream }),
            'HTTP_ACCEPT' => stream ? 'text/event-stream' : 'application/json'
          )
          expect(response.status).to eq(200), response.body
          expect(MatrixHelper::FakeLegionEcho).to have_received(:call).once
          history = FakeProvider.calls.last.fetch(:messages)
          expect(history.last.tool_call_id).to eq('fixture-1')
          expect(history[-2].tool_calls.first.arguments).to eq(city: 'Synthetic')
        end
      end

      it 'rejects malformed and non-object handoff arguments before provider dispatch' do
        ['{"never-logged":', '[]', 1].each do |arguments|
          call = { id: 'fixture', function: { name: 'fixture_lookup', arguments: arguments } }
          messages = [{ role: 'assistant', content: '', tool_calls: [call] }]
          response = Rack::MockRequest.new(app).post(
            '/api/llm/inference', 'CONTENT_TYPE' => 'application/json', input: Legion::JSON.dump({ messages: messages })
          )
          expect(response.status).to eq(400)
          expect(response.body).not_to include('never-logged')
        end
        expect(FakeProvider.calls).to be_empty
      end
    end
  end
end
