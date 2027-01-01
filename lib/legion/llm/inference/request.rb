# frozen_string_literal: true

require 'securerandom'
require 'legion/llm/routing_context'
require 'legion/llm/routing/settings_state'
require 'legion/llm/routing/header_constraints'

module Legion
  module LLM
    module Inference
      AUTO_ROUTING_MODEL_KEY = 'legionio'

      Request = ::Data.define(
        :id, :conversation_id, :history_mode, :idempotency_key, :schema_version,
        :system, :messages, :tools, :tool_choice,
        :routing, :tokens, :stop, :generation, :thinking,
        :response_format, :stream, :fork, :context_strategy,
        :cache, :priority, :ttl,
        :extra, :metadata, :enrichments, :predictions,
        :tracing, :classification, :caller, :agent,
        :billing, :test, :modality, :hooks,
        # Trusted server routing context, the settings generation captured at
        # ingress, and X-Legion-*/internal constraints. Requirements construction
        # owns the body-model decision; `routing` remains compatibility metadata.
        :routing_context, :routing_settings_snapshot, :trusted_constraints
      ) do
        # N x N law: Inference::Request#messages is Array<Canonical::Message>.
        # Every pipeline entry (client translators, native/inference APIs,
        # daemon-internal chat) funnels through build; canonical objects pass
        # through, plain strings and wire hashes are translated to canonical at
        # this boundary, and anything else raises loudly. No hash-shaped
        # messages survive past this point.
        def self.canonicalize_messages(messages)
          Array(messages).map { |message| canonicalize_inbound_message(message) }
        end

        def self.canonicalize_inbound_message(message)
          canonical = Legion::Extensions::Llm::Canonical::Message
          return message if message.is_a?(canonical)
          return canonical.build(role: :user, content: message) if message.is_a?(String)
          return canonical.from_hash(message) if message.is_a?(Hash)

          raise ArgumentError,
                "Inference::Request messages must be Canonical::Message, String, or Hash, got #{message.class}"
        end

        # SSOT v3 §7.2 additive build order. `routing_context` is injected only by
        # build_for_test; otherwise a fresh server seed is created here. The new
        # trusted fields are always populated (derived from existing routing kwargs
        # when a caller has not yet migrated), so every Request carries them.
        def self.build(routing_context: nil, routing_headers: nil, **kwargs)
          history_mode = kwargs.fetch(:history_mode, :replay)
          history_mode = history_mode.to_sym if history_mode.is_a?(String)
          raise ArgumentError, "history_mode must be :delta or :replay, got #{history_mode.inspect}" unless %i[delta replay].include?(history_mode)

          routing, extra = normalize_auto_routing(
            kwargs.fetch(:routing, { provider: nil, model: nil }),
            kwargs.fetch(:extra, {})
          )

          ctx = routing_context || Legion::LLM::RoutingContext.build
          settings_snapshot = kwargs[:routing_settings_snapshot] || Legion::LLM::Routing::SettingsState.current
          trusted = kwargs[:trusted_constraints]
          # A protocol model is a body hint. Only explicit server routing
          # controls can pin a lane. Validate against this request's snapshot.
          trusted ||= Legion::LLM::Routing::HeaderConstraints.call(headers: routing_headers, settings_snapshot: settings_snapshot) if routing_headers
          trusted ||= trusted_from_routing(routing, settings_snapshot)

          # Preserve the raw body-model metadata for Requirements construction.
          # Client translators supply client_model:; this is its single bridge
          # into the request, not a trusted routing pin.
          metadata = kwargs.fetch(:metadata, {})
          metadata = metadata.merge(client_model: kwargs[:client_model]) unless kwargs[:client_model].nil?

          new(
            routing_context:           ctx,
            routing_settings_snapshot: settings_snapshot,
            trusted_constraints:       trusted,
            id:                        kwargs[:id] || "req_#{SecureRandom.hex(12)}",
            conversation_id:           kwargs[:conversation_id],
            history_mode:              history_mode,
            idempotency_key:           kwargs[:idempotency_key],
            schema_version:            kwargs.fetch(:schema_version, '1.0.0'),
            system:                    kwargs[:system],
            messages:                  canonicalize_messages(kwargs.fetch(:messages, [])),
            tools:                     kwargs.key?(:tools) ? kwargs[:tools] : nil,
            tool_choice:               kwargs.fetch(:tool_choice, { mode: :auto }),
            routing:                   routing,
            tokens:                    resolve_tokens(kwargs[:tokens]),
            stop:                      kwargs.fetch(:stop, { sequences: [] }),
            generation:                kwargs.fetch(:generation, {}),
            thinking:                  Legion::Extensions::Llm::Canonical::Request.normalize_thinking!(kwargs[:thinking], 'Inference::Request.build'),
            response_format:           kwargs.fetch(:response_format, { type: :text }),
            stream:                    kwargs.fetch(:stream, false),
            fork:                      kwargs[:fork],
            context_strategy:          kwargs.fetch(:context_strategy, :auto),
            cache:                     kwargs.fetch(:cache, { strategy: :default, cacheable: true }),
            priority:                  kwargs.fetch(:priority, :normal),
            ttl:                       kwargs[:ttl],
            extra:                     extra,
            metadata:                  metadata,
            enrichments:               kwargs.fetch(:enrichments, {}),
            predictions:               kwargs.fetch(:predictions, {}),
            tracing:                   kwargs[:tracing],
            classification:            kwargs[:classification],
            caller:                    kwargs[:caller],
            agent:                     kwargs[:agent],
            billing:                   kwargs[:billing],
            test:                      kwargs[:test],
            modality:                  kwargs[:modality],
            hooks:                     kwargs[:hooks]
          )
        end

        def tool_choice_mode(**)
          return tool_choice unless tool_choice.is_a?(Hash)

          choice = self.class.normalize_hash(tool_choice)
          choice[:choice] || choice[:mode] || choice[:type]
        end

        def tools_disabled?(**)
          tool_choice_mode.to_s == 'none'
        end

        def self.from_chat_args(**kwargs)
          request_id = kwargs[:request_id] || kwargs[:id]
          # Plain strings, wire hashes, and canonical objects are all translated
          # to Array<Canonical::Message> by build's canonicalize_messages.
          messages = kwargs[:messages] || kwargs[:message] || []
          messages = [messages] unless messages.is_a?(Array)

          routing = {
            provider: kwargs[:provider],
            model:    kwargs[:model]
          }
          routing.merge!(kwargs.slice(:instance, :instance_id, :provider_instance, :maximum_attempts).compact)
          routing[:tier] = kwargs[:tier] if kwargs[:tier] && kwargs[:tier].to_s != 'auto'
          generation = (kwargs[:generation] || {}).merge(
            kwargs.slice(:temperature, :top_p, :top_k, :seed, :frequency_penalty, :presence_penalty).compact
          )
          tokens = kwargs[:tokens] || {}
          tokens = tokens.merge(max: kwargs[:max_tokens]) unless kwargs[:max_tokens].nil?
          format = kwargs[:schema] ? { type: :json_schema, schema: kwargs[:schema] } : kwargs[:response_format]

          extra = kwargs.except(
            :message, :messages, :model, :provider, :system,
            :temperature, :top_p, :top_k, :seed, :frequency_penalty, :presence_penalty, :max_tokens, :schema,
            :tools, :tool_choice, :stream, :caller, :classification, :billing,
            :agent, :test, :tracing, :priority, :conversation_id, :history_mode,
            :request_id, :id, :generation, :thinking, :response_format,
            :context_strategy, :cache, :fork, :tokens, :stop,
            :modality, :hooks, :idempotency_key, :ttl, :metadata,
            :enrichments, :predictions
          )

          build_args = {
            messages:         messages,
            system:           kwargs[:system],
            routing:          routing,
            tools:            kwargs.key?(:tools) ? kwargs[:tools] : nil,
            tool_choice:      kwargs[:tool_choice] || { mode: :auto },
            stream:           kwargs.fetch(:stream, false),
            generation:       generation,
            thinking:         kwargs[:thinking],
            response_format:  format || { type: :text },
            context_strategy: kwargs.fetch(:context_strategy, :auto),
            cache:            kwargs.fetch(:cache, { strategy: :default, cacheable: true }),
            fork:             kwargs[:fork],
            tokens:           tokens,
            stop:             kwargs[:stop] || { sequences: [] },
            modality:         kwargs[:modality],
            hooks:            kwargs[:hooks],
            caller:           kwargs[:caller],
            classification:   kwargs[:classification],
            billing:          kwargs[:billing],
            agent:            kwargs[:agent],
            test:             kwargs[:test],
            tracing:          kwargs[:tracing],
            priority:         kwargs.fetch(:priority, :normal),
            conversation_id:  kwargs[:conversation_id],
            history_mode:     kwargs.fetch(:history_mode, :replay),
            idempotency_key:  kwargs[:idempotency_key],
            ttl:              kwargs[:ttl],
            metadata:         kwargs[:metadata] || {},
            enrichments:      kwargs[:enrichments] || {},
            predictions:      kwargs[:predictions] || {},
            extra:            extra
          }
          build_args[:id] = request_id if request_id
          build(**build_args)
        end

        # Ruby requests keep their public { type: :json_schema, schema: ... }
        # member. Budget and send the same schema envelope as HTTP clients.
        def dispatch_response_format(**)
          return response_format unless response_format.is_a?(Hash)

          format = self.class.normalize_hash(response_format)
          return format unless format[:type].to_s == 'json_schema'

          definition = format.fetch(:json_schema) { format.except(:type) }
          return format unless definition.is_a?(Hash)

          definition = self.class.normalize_hash(definition)
          definition = self.class.schema_definition(schema: definition[:schema]) if !format.key?(:json_schema) && definition.keys == [:schema] && definition[:schema].is_a?(Hash)

          { type: 'json_schema', json_schema: definition }
        end

        # A named definition supplied via schema: is already wrapped. A
        # document title or a property named "name" stays in the document.
        def self.schema_definition(schema:, **)
          definition = normalize_hash(schema)
          return definition if definition.key?(:name) && definition[:schema].is_a?(Hash) && (definition.keys - %i[name description strict schema]).empty?

          { schema: schema }
        end

        # Resolve the omitted limit once at ingress. Routing and provider
        # dispatch consume this same request value, including after tool rounds.
        def self.resolve_tokens(tokens)
          tokens ||= {}
          return tokens unless tokens[:max].nil?

          tokens.merge(max: Legion::Settings[:llm][:max_output_tokens])
        end

        private_class_method :resolve_tokens

        # SSOT v3 §7.2 test helper: delegates to the production normalization
        # path, substituting only a deterministic RoutingContext. It cannot
        # bypass body policy, constraint derivation, or request freezing.
        def self.build_for_test(routing_seed:, **keywords)
          build(routing_context: Legion::LLM::RoutingContext.for_test(routing_seed: routing_seed), **keywords)
        end

        # Derive trusted constraints from a legacy `routing` hash for callers not
        # yet migrated to pass an explicit trusted_constraints value. The routing
        # hash is trusted internal input (not an untrusted client body field).
        def self.trusted_from_routing(routing, settings_snapshot)
          routing ||= {}
          instance = routing[:instance] || routing[:instance_id] || routing[:provider_instance]
          Legion::LLM::Routing::HeaderConstraints.from_internal(
            provider: routing[:provider], instance_id: instance, model: routing[:model],
            tier: routing[:tier], maximum_attempts: routing[:maximum_attempts], settings_snapshot: settings_snapshot
          )
        end

        def self.auto_routing_model?(model)
          # SSOT v4: auto_routing_model_aliases is a router tunable — read it from
          # the canonical [:llm][:router] home (default in settings/router.rb) so
          # ingress normalization agrees with the Router's body-model-hint ladder
          # (filter.rb). No .dig / no || shadow-default: the default guarantees the key.
          configured = Legion::Settings[:llm][:router][:auto_routing_model_aliases]
          aliases = Array(configured).map { |entry| entry.to_s.strip.downcase }.reject(&:empty?)
          aliases = [AUTO_ROUTING_MODEL_KEY] if aliases.empty?
          aliases.include?(model.to_s.strip.downcase)
        end

        def self.default_auto_routing_intent
          intent = Legion::Settings[:llm][:routing][:default_intent]
          intent = intent.is_a?(Hash) ? normalize_hash(intent) : {}
          intent.merge(operation: :chat, effort: :moderate)
        end

        def self.normalize_auto_routing(routing, extra)
          normalized_routing = normalize_hash(routing)
          normalized_extra = normalize_hash(extra)
          return [normalized_routing, normalized_extra] unless auto_routing_model?(normalized_routing[:model])

          normalized_routing = normalized_routing.dup
          normalized_routing[:model] = nil
          normalized_extra = normalized_extra.dup
          normalized_extra[:requested_model_alias] = Legion::LLM::Inference::AUTO_ROUTING_MODEL_KEY
          if normalized_routing.values_at(:provider, :instance, :instance_id, :provider_instance).compact.any? ||
             normalized_extra[:tier]
            return [normalized_routing, normalized_extra]
          end

          normalized_extra[:intent] ||= default_auto_routing_intent
          normalized_extra[:auto_route] = true
          [normalized_routing, normalized_extra]
        end

        def self.normalize_hash(value)
          return {} unless value.is_a?(Hash)

          value.each_with_object({}) do |(key, hash_value), normalized|
            normalized[key.respond_to?(:to_sym) ? key.to_sym : key] = hash_value
          end
        end
      end
    end
  end
end
