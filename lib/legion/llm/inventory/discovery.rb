# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/llm/inference/request'
require 'legion/llm/router'

module Legion
  module LLM
    module Inventory
      # Live model facts over the inventory registry, and embedding readiness
      # delegated to the Router's eligibility rules. No cached availability or
      # independent provider/model selection.
      module Discovery
        extend Legion::Logging::Helper

        class << self
          # Optional embedding work requires a currently eligible lane, not merely
          # a published embedding capability. The router remains the policy owner.
          def can_embed?
            request = Legion::LLM::Inference::Request.build(messages: [], routing: {})
            router = Legion::LLM::Router.new(request: request, operation: :embed, body_model: nil)
            router.lane_available?
          end

          # Check whether a specific model is available from any registered provider.
          # Reads the registry lanes — no discovery cache.
          def model_available?(model, provider: nil, instance: nil)
            psym = provider&.to_sym
            isym = instance&.to_sym
            Legion::LLM::Inventory.snapshot.each_lane.any? do |l|
              name_matches?(l.model, model.to_s) &&
                (psym.nil? || l.provider_family == psym) &&
                (isym.nil? || l.instance_id.to_s == isym.to_s)
            end
          end

          # Return the size in bytes for a discovered model, or nil if unknown.
          # After P3, size_bytes is not stored on lanes; always nil.
          def model_size(_model, **)
            nil
          end

          private

          # Match model names allowing prefix matching for tagged variants (e.g. "llama3" matches "llama3:8b")
          def name_matches?(discovered_name, query_name)
            return false if discovered_name.nil? || query_name.nil?

            dn = discovered_name.to_s
            qn = query_name.to_s
            dn == qn || dn.start_with?("#{qn}:")
          end
        end
      end
    end
  end
end
