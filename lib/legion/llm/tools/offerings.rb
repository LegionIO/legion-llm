# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/llm/types'
require 'legion/llm/router'
require 'legion/llm/fleet/dispatcher'

module Legion
  module LLM
    module Tools
      # A read-only projection of SSoT. Each result comes from one inventory
      # generation and contains only public routing fields.
      module Offerings
        NAME = 'legion_list_llm_offerings'

        class << self
          include Legion::Logging::Helper

          def properties(**)
            {
              provider:      { type: 'string', minLength: 1, description: 'Exact provider family.' },
              instance:      { type: 'string', minLength: 1, description: 'Exact instance name.' },
              model:         { type: 'string', minLength: 1, description: 'Exact model name, including any tag or prefix.' },
              tier:          { type: 'string', enum: Legion::Extensions::Llm::Taxonomies::TIERS.map(&:to_s) },
              type:          { type: 'string', enum: Legion::Extensions::Llm::Taxonomies::TYPES.map(&:to_s) },
              capability:    { type: 'string', enum: Legion::Extensions::Llm::Capabilities::CANONICAL.map(&:to_s) },
              chat_eligible: { type: 'boolean', description: 'Filter by readiness for a new chat with the default token budget.' }
            }
          end
          private :properties

          def definition(**)
            Legion::LLM::Types::ToolDefinition.build(
              name:        NAME,
              description: 'List live LLM providers, instances, models and lane IDs from Legion. Call with {} for all visible offerings. ' \
                           'For Plexus use chat_eligible=true, then copy a lane_id or an exact model name. ' \
                           'The actual prompt and tools are checked again at dispatch.',
              parameters:  { type: 'object', properties: properties, additionalProperties: false },
              source:      { type: :special, handler: :llm_offerings, pinned: true }
            )
          end

          def inventory(**filters)
            request = Legion::LLM::Inference::Request.build(messages: [])
            router = Legion::LLM::Router.new(request: request, operation: :chat, body_model: nil)
            evaluations = router.candidate_evaluations
            providers = {}
            models = {}
            counts = { providers: 0, instances: 0, models: 0, lanes: 0 }
            evaluations.candidates.each do |candidate|
              lane = candidate.lane
              next unless candidate.policy_state == :allowed && Legion::LLM::Router.tier_available?(lane.tier)

              type = Legion::Extensions::Llm::Taxonomies.lane_type_for(operation: lane.operation)
              next unless match?(lane: lane, type: type, filters: filters)

              info = details(candidate: candidate, router: router)
              next if filters.key?(:chat_eligible) && filters[:chat_eligible] != info[:chat_eligible]
              next if filters[:capability] && !info[:capabilities].key?(filters[:capability].to_sym)

              provider = providers[lane.provider_family] ||= { instances: {} }
              instance = provider[:instances][lane.instance_id] ||= { availability: candidate.availability_state, models: {} }
              model = instance[:models][lane.model] ||= {}
              (model[lane.tier] ||= {})[type] = info
              models[lane.model] = true
              counts[:lanes] += 1
            end
            counts[:providers] = providers.size
            counts[:instances] = providers.values.sum { |provider| provider[:instances].size }
            counts[:models] = models.size
            log.debug { "[llm][tools] action=list_offerings generation=#{evaluations.inventory_generation} lanes=#{counts[:lanes]}" }
            { generation: evaluations.inventory_generation, counts: counts, providers: providers }
          end

          def match?(lane:, type:, filters:, **)
            return false if filters[:provider] && filters[:provider].to_s != lane.provider_family.to_s
            return false if filters[:instance] && filters[:instance].to_s != lane.instance_id
            return false if filters[:model] && filters[:model].to_s != lane.model
            return false if filters[:tier] && filters[:tier].to_s != lane.tier.to_s

            !filters[:type] || filters[:type].to_s == type.to_s
          end
          private :match?

          def details(candidate:, router:, **)
            lane = candidate.lane
            capabilities = lane.capability_evidence.each_with_object({}) do |(name, evidence), supported|
              supported[name] = true if evidence.status == :supported
            end
            blocker = chat_blocker(candidate: candidate, router: router)
            {
              lane_id: lane.lane_id, chat_eligible: blocker.nil?, chat_blocker: blocker, capabilities: capabilities,
              context_window: (lane.context_evidence.value if lane.context_evidence.known?),
              max_output_tokens: (lane.max_output_evidence.value if lane.max_output_evidence.known?)
            }.compact
          end
          private :details

          def chat_blocker(candidate:, router:, **)
            tier = candidate.lane.tier
            return 'not_inference' unless candidate.operation_state == :supported
            return 'tier_disabled' unless Legion::LLM::Router.tier_priority.include?(tier)
            return 'fleet_unavailable' if tier == :fleet && !(router.fleet_enabled? && Legion::LLM::Fleet::Dispatcher.fleet_available?)
            return if candidate.ready?
            return 'instance_unavailable' unless candidate.availability_state == :available
            return "context_#{candidate.context_state}" if %i[unknown rejected].include?(candidate.context_state)
            return 'weight_disabled' if candidate.weight_state == :disabled
            return 'fleet_contract' if tier == :fleet && candidate.fleet_contract_state != :supported

            'not_ready'
          end
          private :chat_blocker
        end
      end
    end
  end
end
