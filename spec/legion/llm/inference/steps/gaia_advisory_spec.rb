# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::LLM::Inference::Steps::GaiaAdvisory do
  let(:klass) do
    Class.new do
      include Legion::LLM::Inference::Steps::GaiaAdvisory

      attr_accessor :request, :enrichments, :timeline, :warnings

      def initialize(request)
        @request = request
        @enrichments = {}
        @timeline = Legion::LLM::Inference::Timeline.new
        @warnings = []
      end
    end
  end

  let(:request) do
    Legion::LLM::Inference::Request.build(
      messages: [{ role: :user, content: 'list files' }],
      caller:   { requested_by: { identity: 'user:matt', type: :user } }
    )
  end

  describe '#step_gaia_advisory' do
    before do
      Legion::Settings[:llm][:gaia][:advisory_enabled] = true
    end

    it 'skips when GAIA advisory is disabled by settings' do
      Legion::Settings[:llm][:gaia][:advisory_enabled] = false
      gaia_mod = Module.new
      allow(gaia_mod).to receive(:advise)
      allow(gaia_mod).to receive(:started?).and_return(true)
      stub_const('Legion::Gaia', gaia_mod)

      step = klass.new(request)
      step.step_gaia_advisory

      expect(gaia_mod).not_to have_received(:advise)
      expect(step.enrichments).not_to have_key('gaia:advisory')
      expect(step.warnings).to be_empty
    end

    it 'populates enrichments when GAIA returns advisory' do
      gaia_mod = Module.new
      allow(gaia_mod).to receive(:advise).and_return({
                                                       valence:   [0.7],
                                                       tool_hint: ['list_files'],
                                                       suppress:  [:billing]
                                                     })
      stub_const('Legion::Gaia', gaia_mod)
      allow(gaia_mod).to receive(:started?).and_return(true)

      step = klass.new(request)
      step.step_gaia_advisory

      expect(step.enrichments).to have_key('gaia:advisory')
      expect(step.enrichments['gaia:advisory'][:data][:tool_hint]).to eq(['list_files'])
      expect(step.enrichments['gaia:advisory'][:data][:valence]).to eq([0.7])
    end

    it 'skips silently when GAIA is unavailable' do
      stub_const('Legion::Gaia', Module.new)
      allow(Legion::Gaia).to receive(:started?).and_return(false)

      step = klass.new(request)
      step.step_gaia_advisory

      expect(step.enrichments).not_to have_key('gaia:advisory')
      expect(step.warnings).to include(match(/GAIA unavailable/))
    end

    it 'skips when GAIA is not defined' do
      hide_const('Legion::Gaia')

      step = klass.new(request)
      step.step_gaia_advisory

      expect(step.enrichments).not_to have_key('gaia:advisory')
    end

    it 'continues when the optional host has loaded the namespace without the service' do
      stub_const('Legion::Gaia', Module.new)
      step = klass.new(request)
      step.step_gaia_advisory
      expect(step.enrichments).to be_empty
      expect(step.warnings).to include(match(/GAIA unavailable/))
    end

    it 'does not expose host error messages in response warnings' do
      stub_const('Legion::Gaia', Module.new)
      allow(Legion::Gaia).to receive(:started?).and_return(true)
      allow(Legion::Gaia).to receive(:advise).and_raise(RuntimeError, 'private context')
      step = klass.new(request)
      expect(step).to receive(:handle_exception).with(an_instance_of(RuntimeError), level: :warn, operation: 'llm.pipeline.steps.gaia_advisory')
      step.step_gaia_advisory
      expect(step.enrichments).to be_empty
      expect(step.warnings).to eq(['GAIA advisory unavailable'])
    end

    it 'ignores malformed advice from an incompatible host' do
      stub_const('Legion::Gaia', Module.new)
      allow(Legion::Gaia).to receive(:started?).and_return(true)
      allow(Legion::Gaia).to receive(:advise).and_return('not an advisory')
      step = klass.new(request)
      step.step_gaia_advisory
      expect(step.enrichments).to be_empty
    end

    it 'propagates an argument error inside an available advisor without retrying' do
      failure = ArgumentError.new('unknown keyword: :inner_field')
      stub_const('Legion::Gaia', Module.new)
      allow(Legion::Gaia).to receive(:started?).and_return(true)
      expect(Legion::Gaia).to receive(:advise).once.and_raise(failure)
      expect { klass.new(request).step_gaia_advisory }.to(raise_error { |error| expect(error).to equal(failure) })
    end

    it 'does not recover a rejected adapter turn from client metadata' do
      stub_const('Legion::Gaia', Module.new)
      allow(Legion::Gaia).to receive(:started?).and_return(true)
      expect(Legion::Gaia).not_to receive(:advise)
      %w[api openai_compat openai_responses anthropic_compat].each do |source|
        step = klass.new(request.with(caller: request.caller.merge(source: source)))
        step.step_gaia_advisory
        expect(step.enrichments).to be_empty
      end
    end

    it 'records timeline event' do
      gaia_mod = Module.new
      allow(gaia_mod).to receive(:advise).and_return({ valence: [0.5] })
      allow(gaia_mod).to receive(:started?).and_return(true)
      stub_const('Legion::Gaia', gaia_mod)

      step = klass.new(request)
      step.step_gaia_advisory

      keys = step.timeline.events.map { |e| e[:key] }
      expect(keys).to include('gaia:advisory')
    end
  end

  describe 'calibration weight integration' do
    let(:gaia_mod) do
      mod = Module.new
      allow(mod).to receive(:started?).and_return(true)
      allow(mod).to receive(:advise).and_return({ valence: [0.6] })
      mod
    end

    before do
      stub_const('Legion::Gaia', gaia_mod)
      Legion::Settings[:llm][:gaia][:advisory_enabled] = true
    end

    context 'when calibration weights exist in Apollo Local' do
      before do
        apollo_local = double('Apollo::Local', started?: true)
        allow(apollo_local).to receive(:query).and_return({
                                                            success: true,
                                                            results: [{
                                                              content: '{"weights":{"tone_adjustment":0.3,"verbosity_adjustment":0.8}}'
                                                            }]
                                                          })
        stub_const('Legion::Apollo::Local', apollo_local)
      end

      it 'includes calibration_weights in advisory enrichment' do
        step = klass.new(request)
        step.step_gaia_advisory

        advisory_data = step.enrichments['gaia:advisory'][:data]
        expect(advisory_data[:calibration_weights]).to eq(
          tone_adjustment: 0.3, verbosity_adjustment: 0.8
        )
      end
    end

    context 'when Apollo Local unavailable' do
      before { hide_const('Legion::Apollo::Local') }

      it 'proceeds without calibration weights' do
        step = klass.new(request)
        expect { step.step_gaia_advisory }.not_to raise_error
        expect(step.enrichments).to have_key('gaia:advisory')
      end
    end

    context 'when Apollo Local not started' do
      before do
        stub_const('Legion::Apollo::Local', double('Apollo::Local', started?: false))
      end

      it 'proceeds without calibration weights' do
        step = klass.new(request)
        step.step_gaia_advisory

        advisory_data = step.enrichments['gaia:advisory'][:data]
        expect(advisory_data[:calibration_weights]).to be_nil
      end
    end
  end

  describe 'advisory meta recording' do
    let(:gaia_mod) do
      mod = Module.new
      allow(mod).to receive(:started?).and_return(true)
      allow(mod).to receive(:advise).and_return({
                                                  valence:         [0.6],
                                                  partner_context: { standing: :good }
                                                })
      allow(mod).to receive(:record_advisory_meta)
      mod
    end

    before do
      Legion::Settings[:llm][:gaia][:advisory_enabled] = true
      stub_const('Legion::Gaia', gaia_mod)
      stub_const('Legion::Gaia::BondRegistry', double('BondRegistry', partner?: true))
      apollo_local = double('Apollo::Local', started?: true)
      allow(apollo_local).to receive(:query).and_return({ success: false, results: [] })
      stub_const('Legion::Apollo::Local', apollo_local)
    end

    it 'keeps an offered advisory out of applied signals before dispatch' do
      step = klass.new(request)
      allow(gaia_mod).to receive(:advise).and_return(advisory_id: 'unused', tool_hint: ['example'])
      step.instance_variable_set(:@applied_signals, {
                                   advisory_id: nil, behavioral_synapse_ids: [], trace_ids: [],
        advisory_types: [], envelope_keys: [], prediction_id: nil, response_stats: {}
                                 })
      step.step_gaia_advisory
      expect(step.instance_variable_get(:@applied_signals)).to include(advisory_id: nil, advisory_types: [])
    end
  end
end
