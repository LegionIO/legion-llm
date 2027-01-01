# frozen_string_literal: true

require 'spec_helper'
require 'rack/test'
require 'sinatra/base'
require 'sinatra/namespace'
require 'legion/llm/api/namespaces/registration'

RSpec.describe 'Phase 3 media namespace registration' do
  include Rack::Test::Methods

  before do
    header 'Host', 'localhost'
    allow(Legion::LLM).to receive(:started?).and_return(true)
  end

  let(:app) do
    a = Class.new(Sinatra::Base)
    Legion::LLM::API::Namespaces::Registration.registered(a)
    a
  end

  it 'mounts POST /v1/images/generations' do
    allow(Legion::LLM::Call::Registry).to receive(:all_instances).and_return([])
    post '/v1/images/generations', Legion::JSON.dump({ prompt: 'cat' }), 'CONTENT_TYPE' => 'application/json'
    # 501 = route found, capability check failed — not 404
    expect(last_response.status).not_to eq(404)
  end

  %w[transcriptions translations speech].each do |name|
    it "dispatches both the current and legacy #{name} paths to the audio handler" do
      allow(Legion::LLM::Call::Registry).to receive(:all_instances).and_return([])
      ["/v1/audio/#{name}", "/v1/audio/#{name}/#{name}"].each do |path|
        if name == 'speech'
          post path, Legion::JSON.dump({ model: 'tts-1', input: 'hi', voice: 'alloy' }), 'CONTENT_TYPE' => 'application/json'
        else
          post path, { model: 'whisper-1', file: 'data' }, 'CONTENT_TYPE' => 'multipart/form-data'
        end

        expect(last_response.status).to eq(501)
        expect(Legion::JSON.load(last_response.body).dig(:error, :type)).to eq('capability_not_supported')
      end
    end
  end
end
