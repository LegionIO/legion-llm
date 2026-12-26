# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module LLM
    module Inference
      module Prompt
        extend Legion::Logging::Helper

        module_function

        # Auto-routed: Router picks the best provider+model based on intent.
        # Primary entry point for most LLM calls.
        # When provider/model are passed explicitly, they take precedence over routing.
        def dispatch(message,
                     intent: nil,
                     tier: nil,
                     provider: nil,
                     model: nil,
                     schema: nil,
                     tools: nil,
                     escalate: nil,
                     max_escalations: 3,
                     thinking: nil,
                     temperature: nil,
                     max_tokens: nil,
                     tracing: nil,
                     agent: nil,
                     caller: nil,
                     cache: nil,
                     quality_check: nil,
                     **)
          # The request builder resolves automatic model aliases independently
          # from explicit provider, instance and tier constraints.
          routing_explicit = { provider: !provider.nil?, model: !model.nil?, tier: !tier.nil? }
          intent ||= Legion::LLM::Inference::Request.default_auto_routing_intent if Legion::LLM::Inference::Request.auto_routing_model?(model)

          request(message,
                  provider:         provider,
                  model:            model,
                  intent:           intent,
                  tier:             tier,
                  schema:           schema,
                  tools:            tools,
                  escalate:         escalate,
                  max_escalations:  max_escalations,
                  thinking:         thinking,
                  temperature:      temperature,
                  max_tokens:       max_tokens,
                  tracing:          tracing,
                  agent:            agent,
                  caller:           caller,
                  cache:            cache,
                  quality_check:    quality_check,
                  routing_explicit: routing_explicit,
                  **)
        end

        # Pinned: caller specifies exact provider+model. Full pipeline runs in-process.
        def request(message,
                    provider:,
                    model:,
                    intent: nil,
                    tier: nil,
                    schema: nil,
                    tools: nil,
                    escalate: nil,
                    max_escalations: 3,
                    thinking: nil,
                    temperature: nil,
                    max_tokens: nil,
                    tracing: nil,
                    agent: nil,
                    caller: nil,
                    cache: nil,
                    quality_check: nil,
                    **)
          # SSOT v3: provider/model resolution is the executor/RoutingSession's job.
          # Forward explicit-or-nil and only raise when nothing can resolve the
          # request — no explicit pin, no auto-routing placeholder, no inventory
          # lane, no configured default, and no active SSOT registry.
          auto_route = Inference::Request.auto_routing_model?(model)
          unless routing_resolvable?(provider, model, auto_route)
            raise LLMError, "Prompt.request: provider and model must be set (got provider=#{provider.inspect}, model=#{model.inspect}). " \
                            'Configure Legion::Settings[:llm][:default_provider] and [:default_model], publish an inventory lane, or pass them explicitly.'
          end

          pipeline_request = build_pipeline_request(
            message, provider: provider, model: model, intent: intent, tier: tier,
                     schema: schema, tools: tools,
                     escalate: escalate, max_escalations: max_escalations,
                     thinking: thinking, temperature: temperature, max_tokens: max_tokens,
                     tracing: tracing, agent: agent, caller: caller, cache: cache,
                     quality_check: quality_check, **
          )

          executor = Inference::Executor.new(pipeline_request)
          executor.call
        end

        # Condense a conversation or feedback history into a shorter form.
        def summarize(messages, tools: [], **)
          prompt = build_summarize_prompt(messages)
          dispatch(prompt, tools: tools, **)
        end

        # Extract structured data from unstructured text.
        def extract(text, schema:, tools: [], **)
          prompt = build_extract_prompt(text)
          dispatch(prompt, schema: schema, tools: tools, **)
        end

        # Pick from a set of options with reasoning.
        def decide(question, options:, tools: [], **)
          prompt = build_decide_prompt(question, options)
          dispatch(prompt, tools: tools, **)
        end

        # --- Private helpers ---

        # True when the pipeline can resolve a provider/model for the request:
        # an explicit pin, an auto-routing placeholder, a configured default,
        # or an active SSOT (Phase 1) registry generation.
        def routing_resolvable?(provider, model, auto_route)
          return true if provider || model || auto_route
          return true if Legion::Settings[:llm][:default_provider] || Legion::Settings[:llm][:default_model]

          ssot_registry_active?
        end

        def ssot_registry_active?
          Legion::Extensions::Llm::Inventory::Registry.snapshot.generation.positive?
        rescue StandardError => e
          # A registry read fault reports "inactive" (the request is
          # rejected loudly by routing_resolvable?) — the fault itself must
          # not be silent.
          handle_exception(e, level: :warn, operation: 'llm.prompt.ssot_registry_active')
          false
        end

        def build_pipeline_request(message, provider:, model:, intent:, tier:, schema:, tools:,
                                   escalate:, max_escalations:, thinking:, temperature:,
                                   max_tokens:, tracing:, agent:, caller:, cache:,
                                   quality_check:, **rest)
          Legion::LLM::Inference::Request.from_chat_args(
            message: message, model: model, provider: provider, intent: intent, tier: tier,
            schema: schema, tools: tools || [], thinking: thinking, temperature: temperature,
            max_tokens: max_tokens, tracing: tracing, agent: agent, caller: caller, cache: cache,
            escalate: escalate, max_escalations: max_escalations, quality_check: quality_check, **rest
          )
        end

        def build_summarize_prompt(messages)
          text = if messages.is_a?(Array)
                   messages.map { |m| m.is_a?(Hash) ? m[:content] : m.to_s }.join("\n")
                 else
                   messages.to_s
                 end
          "Summarize the following content concisely, preserving key points:\n\n#{text}"
        end

        def build_extract_prompt(text)
          "Extract structured data from the following text. Return only the JSON matching the provided schema.\n\n#{text}"
        end

        def build_decide_prompt(question, options)
          options_text = options.each_with_index.map { |opt, i| "#{i + 1}. #{opt}" }.join("\n")
          "#{question}\n\nOptions:\n#{options_text}\n\nPick the best option and explain your reasoning."
        end

        private_class_method :routing_resolvable?, :ssot_registry_active?, :build_pipeline_request,
                             :build_summarize_prompt, :build_extract_prompt, :build_decide_prompt
      end
    end
  end
end
