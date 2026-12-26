# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/llm/inference/enrichment_injector'
require 'legion/llm/inference/registry_tools'
require_relative 'logging'
module Legion
  module LLM
    module Inference
      module Steps
        module GaiaAdvisory
          include Legion::LLM::Inference::RegistryTools
          include Legion::Logging::Helper
          include Steps::Logging

          def step_gaia_advisory
            @gaia_projection_reason = nil
            @gaia_advisory_reference = nil
            @gaia_handoff = nil
            @gaia_projection = nil
            @gaia_injected_system = nil
            @gaia_rendered = false
            @delivery_receipt = nil
            if Legion::Settings[:llm][:gaia][:advisory_enabled] == false
              @gaia_projection_reason = :disabled_by_settings
              log_step_debug(:gaia_advisory, :skipped, reason: :disabled_by_settings)
              return
            end
            # GAIA is an optional host integration. Some clients load its
            # namespace without installing the advisory service.
            unless defined?(Legion::Gaia.started?) && defined?(Legion::Gaia.advise) && Legion::Gaia.started?
              @gaia_projection_reason = :gaia_unavailable
              log_step_debug(:gaia_advisory, :skipped, reason: :gaia_unavailable)
              @warnings << 'GAIA unavailable for pre-request shaping'
              return
            end

            if @client_results
              @gaia_handoff = gaia_pending_handoff
              @gaia_projection_reason = :no_pending_guidance unless @gaia_handoff
              return
            end

            advisory = request_gaia_advice
            unless advisory.is_a?(Hash) && !advisory.empty?
              @gaia_projection_reason = :empty_advisory
              log_step_debug(:gaia_advisory, :skipped, reason: :empty_advisory)
              return
            end

            if @human_identity
              @gaia_advisory_reference = human_advisory_reference(advisory: advisory)
              unless gaia_guidance_current?
                @gaia_projection_reason = :not_current
                @gaia_advisory_reference = nil
                return
              end

              advisory = advisory.slice(:advisory_id, :selected, :system_prompt) if @gaia_advisory_reference[:delivered]
              @gaia_projection = Legion::LLM::Inference::EnrichmentInjector.gaia_projection(
                advisory: advisory, identity: @human_identity, conversation_id: @human_conversation_id,
                context_key: @human_observation[:context_key], plain_text: @human_plain_text
              )
              @gaia_projection_reason = :no_selected_text unless @gaia_projection
            end

            # The audit and response receive operational hints only. Human guidance
            # comes from the scoped GAIA projection, never a second Apollo lookup.
            advisory = public_advisory(advisory: advisory)
            unless @human_identity
              enrich_advisory_with_partner_context(advisory)
              calibration_weights = fetch_calibration_weights
              advisory[:calibration_weights] = calibration_weights if calibration_weights
            end

            @enrichments['gaia:advisory'] = {
              content:   advisory_summary(advisory),
              data:      advisory,
              timestamp: Time.now
            }

            if advisory[:routing_hint]
              hint = advisory[:routing_hint]
              tier_value = hint[:tier] || hint[:recommended_tier] || 'none'
              log_step_info(:gaia_advisory, :routing_hint_injected, tier: tier_value)
              @enrichments['gaia:routing_hint'] = {
                data:      advisory[:routing_hint],
                timestamp: Time.now
              }
            end

            @timeline.record(
              category: :enrichment, key: 'gaia:advisory',
              direction: :inbound, detail: advisory_summary(advisory),
              from: 'gaia', to: 'pipeline'
            )

            log_step_info(
              :gaia_advisory,
              :complete,
              advisory_types:    classify_advisory_types(advisory).join(','),
              has_system_prompt: !@gaia_projection&.dig(:content).nil?,
              has_turn_context:  !@gaia_projection&.dig(:turn_block).nil?,
              has_routing_hint:  advisory.key?(:routing_hint)
            )
          rescue IOError, SystemCallError, RuntimeError, EncodingError => e
            @gaia_projection_reason = :advisory_error
            @gaia_advisory_reference = nil
            @gaia_projection = nil
            @warnings << 'GAIA advisory unavailable'
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.gaia_advisory')
          end

          # Exposed as a public method so specs can stub it on instances.
          def build_partner_context(identity)
            unless apollo_local_available?
              log_step_debug(:gaia_advisory, :partner_context_default, reason: :apollo_unavailable)
              return default_partner_context
            end

            log_step_debug(:gaia_advisory, :partner_context_query)
            entries = ::Legion::Apollo::Local.query(
              text:  identity,
              tags:  ['partner'],
              limit: Legion::Settings[:llm][:gaia][:partner_context_limit]
            )

            results = entries.is_a?(Hash) ? (entries[:results] || []) : Array(entries)

            {
              standing:            extract_standing(results),
              compatibility:       extract_compatibility(results),
              recent_sentiment:    extract_sentiment(results),
              interaction_pattern: extract_interaction_pattern(results)
            }
          rescue StandardError => e
            handle_exception(e, level: :warn)
            nil
          end

          private

          # The host matched the returned client call IDs. Require the still
          # pending prompt, unaltered earlier rounds and the original owner's
          # current proposal too. A tool return never admits a new observation.
          def gaia_pending_handoff(**)
            return unless @client_results && Legion::Settings[:llm][:gaia][:advisory_enabled] == true
            return unless defined?(Legion::Gaia.advisory_current?) && Legion::Gaia.started?

            conversation = Legion::LLM::Inference::Conversation
            handoff = conversation.pending_turn_context(conversation_id: conversation.history_key(request: @request),
                                                        messages: @request.messages, client_results: @client_results)
            return unless handoff

            reference = handoff.reference
            return unless reference[:conversation_id] == @request.conversation_id
            return unless reference[:identity] == @request.caller.dig(:requested_by, :principal_id)
            return unless Legion::Gaia.advisory_current?(**reference.except(:adjustment_ids)) == true

            handoff
          rescue IOError, SystemCallError, RuntimeError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.gaia_advisory.handoff')
            nil
          end

          # Routing and every submission project the original canonical rows.
          # The caller, replay signatures and the learning input all keep the
          # exact human text. Tool rounds append to that same unmodified input.
          def gaia_turn_messages(messages:, **)
            @gaia_turn_tokens = 0
            @gaia_turn_bytes = 0
            @gaia_replayed_count = 0
            prompt = @gaia_handoff ? @request.messages.fetch(@client_results.fetch(:prompt_index)) : @human_message
            return messages unless prompt && (@gaia_handoff || prompt.equal?(@request.messages.last))

            current = @gaia_handoff ? @gaia_handoff.block : @gaia_projection&.dig(:turn_block)
            # A singleton delta can omit the entire dialogue. Work from
            # the retained canonical rows, never a text summary or the
            # current question in isolation.
            originals = @request.messages
            originals = @stored_dialogue + originals if @verified_dialogue&.dig(:stored)
            prior = gaia_replayed_turns(originals: originals)
            return messages unless current || prior.any?

            anchor = messages.rindex { |message| message.role == :user }
            return messages unless anchor && same_gaia_input?(row: messages[anchor], original: prompt)

            projected = messages.dup
            if prior.any?
              # Dispatch may trim a prefix, drop assistant or tool rows and
              # add a cache marker. Match the surviving user suffix, checking
              # the complete canonical row, never just a text or client ID.
              inputs = originals.each_index.select { |index| originals[index].role == :user }
              projected.each_index.reverse_each do |index|
                row = messages[index]
                next unless row.role == :user

                original_index = inputs.pop
                block = prior[original_index]
                next unless block && index < anchor

                original = originals.fetch(original_index)
                next unless same_gaia_input?(row: row, original: original)

                projected[index] = gaia_annotated_message(message: row, block: block)
                @gaia_replayed_count += 1
              end
            end
            projected[anchor] = gaia_annotated_message(message: messages[anchor], block: current) if current
            projected
          end

          def same_gaia_input?(row:, original:, **)
            row.equal?(original) || (row.cache_control && row.with(cache_control: nil) == original)
          end

          def gaia_annotated_message(message:, block:, **)
            content = message.content
            content = Legion::Extensions::Llm::Canonical::ContentBlock.text(content) if content.is_a?(String)
            annotated = message.with(content: [*Array(content), block])
            accounting = Legion::LLM::Inference::ContextAccounting
            @gaia_turn_bytes += block.text.bytesize
            @gaia_turn_tokens += accounting.estimate_text_tokens(annotated.text) - accounting.estimate_text_tokens(message.text)
            annotated
          end

          # Historical blocks are optional, owner-authorized and live only on
          # the original replayed user row. Never flatten one into the system
          # transcript used by delta clients or count it as a new adjustment.
          def gaia_replayed_turns(originals:, **)
            return {} if @incomplete_server_history || originals.length < 2
            return {} unless @request.history_mode == :replay || (@verified_dialogue && @gaia_advisory_reference)
            return {} unless Legion::Settings[:llm][:gaia][:advisory_enabled] == true
            # Optional GAIA hosts predating turn-scoped guidance cannot
            # reauthorize a past projection.
            return {} unless defined?(Legion::Gaia::Advisory.turn_contexts) && Legion::Gaia.started?

            scope = @gaia_handoff&.reference
            owner = scope ? scope[:identity] : @human_identity
            context = scope ? scope[:context_key] : @human_observation[:context_key]
            exchange = scope ? scope[:exchange_id] : @human_exchange_id
            return {} unless context && (scope || @human_conversation_id == @request.conversation_id)

            messages = scope ? originals.take(@client_results.fetch(:prompt_index) + 1) : originals
            current = scope ? scope[:advisory_id] : @gaia_advisory_reference&.dig(:advisory_id)
            current = nil if @gaia_advisory_reference&.dig(:delivered)
            conversation = Legion::LLM::Inference::Conversation
            key = conversation.history_key(request: @request)
            # Fetch a single owner view only after an exact delivered pair
            # matches. The next submission always gets a fresh decision.
            authorized = nil
            conversation.turn_contexts(conversation_id: key, messages: messages, history_mode: @request.history_mode,
                                       verified_dialogue: @verified_dialogue) do |reference|
              next false unless reference[:identity] == owner && reference[:context_key] == context
              next false unless reference[:conversation_id] == @request.conversation_id && reference[:exchange_id] != exchange

              authorized ||= Legion::Gaia::Advisory.turn_contexts(identity: owner, conversation_id: @request.conversation_id,
                                                                  context_key: context, current_advisory_id: current)
              authorized[reference[:advisory_id]] == reference.slice(:exchange_id, :adjustment_ids)
            end
          rescue IOError, SystemCallError, RuntimeError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.gaia_advisory.replay')
            {}
          end

          def gaia_context_for_history(pending:, **)
            return if @gaia_advisory_reference&.dig(:delivered)

            continuation = pending && @gaia_projection&.dig(:pending_block)
            block = continuation || @gaia_projection&.dig(:replay_block)
            profile = @gaia_projection&.dig(:content) if pending
            prompt = @gaia_projection&.dig(:visible_prompt)
            profile = nil if prompt && profile&.include?(prompt[:text])
            return unless (block || profile) && gaia_guidance_dispatched? && (pending || completed_human_response?)
            return unless @human_message.equal?(@request.messages.last) && @human_conversation_id == @request.conversation_id

            ids = continuation ? @gaia_projection[:pending_adjustment_ids] : @gaia_projection[:turn_adjustment_ids]
            reference = @gaia_advisory_reference.merge(identity: @human_identity, conversation_id: @human_conversation_id,
                                                       exchange_id: @human_exchange_id, adjustment_ids: Array(ids))
            artifact = @gaia_projection[:artifact] if continuation
            if artifact && profile
              # Reauthorizing the profile on a later exact retry requires
              # its original applied ID as well as the turn references.
              artifact = artifact.merge(profile_ids: @gaia_projection[:adjustment_ids].take(@gaia_projection[:profile_count]))
            end
            Legion::LLM::Inference::Conversation::TurnContext.new(block: block, reference: reference, profile: profile, artifact: artifact)
          end

          # A client tool result never becomes a human observation. Only a
          # completed chain bound by the conversation journal can return the
          # original draft for confirmation by the renderer.
          def gaia_handoff_receipt
            artifact = @gaia_handoff.artifact
            return unless artifact && @gaia_rendered && completed_plain_response?
            return unless @plain_reply_target && @plain_reply_target[:prompt_id] == @client_results.dig(:prior, :prompt_id)

            reference = @gaia_handoff.reference
            applied = reference.slice(:conversation_id, :exchange_id, :context_key).merge(
              adjustment_ids: (Array(artifact[:profile_ids]) | reference.fetch(:adjustment_ids)).freeze, behavioral_synapse_ids: [].freeze, trace_ids: [].freeze
            )
            reference.slice(:identity, :advisory_id).merge(applied: applied.freeze).freeze
          end

          # Match a whole section in both the provider's final answer and
          # the rendered text. Preserve wording, punctuation and item order.
          def gaia_artifact_visible?(artifact:, rendered:, **)
            draft = gaia_section(text: artifact.fetch(:text))
            return false if draft == "\n"

            [@raw_response.text, rendered].all? do |text|
              text.is_a?(String) && text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?) && gaia_section(text: text).include?(draft)
            end
          end

          def gaia_section(text:, **)
            section = +"\n"
            text.each_line do |line|
              value = line.strip
              next if value.empty?

              value = value.sub(/\A\#{1,6}[ \t]+/, '').sub(/\A[-*•][ \t]+/, '- ')
              value = value[2...-2] if value.size > 4 && value.start_with?('**') && value.end_with?('**')
              section << value << "\n"
            end
            section
          end

          def request_gaia_advice
            caller = @request.caller
            return unless caller.nil? || caller.is_a?(Hash)

            principal = caller&.dig(:requested_by)
            return unless principal.nil? || principal.is_a?(Hash)

            unless @human_identity
              # Legacy in-process jobs can still receive tool hints. A rejected
              # human or API turn must never be revived from caller metadata.
              return if principal&.dig(:type).to_s == 'human' || caller&.key?(:path)
              return if %w[api openai_responses openai_compat anthropic_compat].include?(caller&.dig(:source).to_s)

              return Legion::Gaia.advise(conversation_id: @request.conversation_id, messages: [], caller: caller)
            end
            return unless principal&.dig(:type).to_s == 'human' && principal[:principal_id] == @human_identity
            return unless @human_message&.role == :user && @human_exchange_id && @human_conversation_id

            observation = @human_observation
            return unless defined?(Legion::Gaia.advisory_current?) && observation[:context_key].is_a?(String) && !observation[:context_key].strip.empty?

            replay = same_human_turn? ? { same_turn: true } : {}
            Legion::Gaia.advise(
              caller: { requested_by: { type: :human, principal_id: @human_identity } },
              conversation_id: @human_conversation_id, exchange_id: @human_exchange_id,
              messages: [@human_advisory_message || @human_message], context_key: observation[:context_key], **replay
            )
          end

          def same_human_turn?
            @human_observation[:reason] == :duplicate && @human_observation[:same_turn] == true &&
              @human_conversation_id == @request.conversation_id
          end

          # A proposal may select a deferred tool without supplying any
          # prompt text. Bind it to the same admitted conversation and owner.
          def human_advisory_reference(advisory:, **)
            id = advisory[:advisory_id]
            return unless id.is_a?(String) && !id.strip.empty?

            selected = advisory[:selected]
            return unless selected.nil? || selected.is_a?(Hash)

            context = @human_observation.fetch(:context_key)
            return if selected&.key?(:context_key) && selected[:context_key] != context

            reference = { advisory_id: id.dup.freeze, context_key: context.dup.freeze }
            if selected&.key?(:delivered)
              return unless selected[:delivered] == true && same_human_turn?

              reference[:delivered] = true
            end
            reference.freeze
          end

          # A streaming preflight, a provider retry and the final response can
          # be separated by a pause, a scope change or a revoked proposal.
          def gaia_guidance_current?
            return false unless Legion::Settings[:llm][:gaia][:advisory_enabled] == true
            return false unless defined?(Legion::Gaia.started?) && defined?(Legion::Gaia.advisory_current?) && Legion::Gaia.started?
            return Legion::Gaia.advisory_current?(**@gaia_handoff.reference.except(:adjustment_ids)) == true if @gaia_handoff
            return false unless @gaia_advisory_reference

            Legion::Gaia.advisory_current?(
              **@gaia_advisory_reference, identity: @human_identity,
                                          conversation_id: @human_conversation_id, exchange_id: @human_exchange_id
            ) == true
          rescue IOError, SystemCallError, RuntimeError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.gaia_advisory.current')
            false
          end

          def public_advisory(advisory:)
            summary = advisory.slice(:high_stakes, :debate_recommended).select { |_field, value| [true, false].include?(value) }
            %i[tool_hint suppress].each do |field|
              next unless advisory[field].is_a?(Array)

              summary[field] = advisory[field].select { |value| value.is_a?(String) || value.is_a?(Symbol) }
            end
            summary[:valence] = advisory[:valence].grep(Numeric) if advisory[:valence].is_a?(Array)
            summary[:valence] = advisory[:valence] if advisory[:valence].is_a?(Numeric)
            hint = advisory[:routing_hint]
            summary[:routing_hint] = hint.slice(:tier, :recommended_tier, :model, :provider).select { |_key, value| value.is_a?(String) || value.is_a?(Symbol) } if hint.is_a?(Hash)
            window = advisory[:context_window]
            case window
            when Array then summary[:context_window] = window.size
            when Numeric then summary[:context_window] = window
            when Hash
              summary[:context_window] = window.slice(:limit, :max_entries, :context_limit, :rag, :rag_compact).select { |_key, value| value.is_a?(Numeric) }
            end
            summary
          end

          def advisory_summary(advisory)
            parts = []
            parts << 'valence' if advisory[:valence]
            parts << "tools:#{advisory[:tool_hint]&.length}" if advisory[:tool_hint]
            parts << "suppress:#{advisory[:suppress].size}" if advisory[:suppress]
            parts << 'guidance' if @gaia_projection
            parts.empty? ? 'no enrichment' : parts.join(', ')
          end

          def enrich_advisory_with_partner_context(advisory)
            return unless @request.caller&.dig(:requested_by, :type).to_s == 'agent'

            unless defined?(::Legion::Gaia::BondRegistry)
              log_step_debug(:gaia_advisory, :partner_context_skipped, reason: :bond_registry_unavailable)
              return
            end

            identity = @request.caller&.dig(:requested_by, :identity)
            unless identity
              log_step_debug(:gaia_advisory, :partner_context_skipped, reason: :no_identity)
              return
            end
            unless ::Legion::Gaia::BondRegistry.partner?(identity: identity)
              log_step_debug(:gaia_advisory, :partner_context_skipped, reason: :not_partner)
              return
            end

            partner_ctx = build_partner_context(identity)
            advisory[:partner_context] = partner_ctx if partner_ctx
            log_step_debug(:gaia_advisory, :partner_context_added, present: !partner_ctx.nil?)
          rescue StandardError => e
            handle_exception(e, level: :warn)
          end

          def apollo_local_available?
            defined?(::Legion::Apollo::Local) && ::Legion::Apollo::Local.started?
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.gaia_advisory.apollo_local_available')
            false
          end

          def default_partner_context
            {
              standing:            :unknown,
              compatibility:       nil,
              recent_sentiment:    :neutral,
              interaction_pattern: :unknown
            }
          end

          def extract_standing(results)
            entry = results.find { |r| r[:content].to_s.match?(/standing/i) }
            return :unknown unless entry

            content = entry[:content].to_s
            if content.match?(/good|trusted|positive/i)
              :good
            elsif content.match?(/poor|untrusted|negative/i)
              :poor
            else
              :neutral
            end
          end

          def extract_compatibility(results)
            entry = results.find { |r| r[:content].to_s.match?(/compat/i) }
            return nil unless entry

            match = entry[:content].to_s.match(/(\d+(?:\.\d+)?)/)
            match ? match[1].to_f : nil
          end

          def extract_sentiment(results)
            entry = results.find { |r| r[:content].to_s.match?(/sentiment|empathy|affect/i) }
            return :neutral unless entry

            content = entry[:content].to_s
            if content.match?(/positive|happy|pleasant/i)
              :positive
            elsif content.match?(/negative|unhappy|tense/i)
              :negative
            else
              :neutral
            end
          end

          def extract_interaction_pattern(results)
            entry = results.find { |r| r[:content].to_s.match?(/interaction|memory|trace/i) }
            return :unknown unless entry

            content = entry[:content].to_s
            if content.match?(/frequent|regular|daily/i)
              :frequent
            elsif content.match?(/occasional|sometimes/i)
              :occasional
            else
              :infrequent
            end
          end

          def fetch_calibration_weights
            unless apollo_local_available?
              log_step_debug(:gaia_advisory, :calibration_skipped, reason: :apollo_unavailable)
              return nil
            end

            result = ::Legion::Apollo::Local.query(
              text: 'bond calibration weights',
              tags: %w[bond calibration weights]
            )
            unless result[:success] && result[:results]&.any?
              log_step_debug(:gaia_advisory, :calibration_skipped, reason: :no_results)
              return nil
            end

            raw = Legion::JSON.load(result[:results].first[:content])
            log_step_debug(:gaia_advisory, :calibration_loaded)
            raw[:weights]
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.gaia_advisory.fetch_partner_weights')
            nil
          end

          def classify_advisory_types(advisory)
            types = []
            pc = advisory[:partner_context]
            return ['partner_hint'] unless pc

            types << 'partner_hint' if pc
            types << 'context_injection' if advisory[:context_window]
            types << 'tone_adjustment' if pc[:recent_sentiment] && pc[:recent_sentiment] != :neutral
            types << 'verbosity_adjustment' if pc[:interaction_pattern] && pc[:interaction_pattern] != :unknown
            types << 'format_adjustment' if pc[:compatibility]
            types.empty? ? ['partner_hint'] : types
          end

          def gaia_advisory_tool_entries
            hint_names = gaia_tool_hint_names
            return [] if hint_names.empty?

            entries = registry_tool_snapshot[:always_loaded] + registry_tool_snapshot[:deferred]
            entries.each_with_object([]) do |entry, selected|
              name = normalized_tool_name(registry_entry_name(entry))
              next unless hint_names.include?(name)
              next if gaia_tool_suppressed?(name)
              next if selected.any? { |existing| normalized_tool_name(registry_entry_name(existing)) == name }

              selected << entry
            end
          end

          def gaia_tool_hint_names
            Array(gaia_advisory_value(:tool_hint)).filter_map do |name|
              normalized = normalized_tool_name(name)
              normalized unless normalized.empty?
            end
          end

          def gaia_suppressed_tool_names
            @gaia_suppressed_tool_names ||= Array(gaia_advisory_value(:suppress)).filter_map do |name|
              normalized = normalized_tool_name(name)
              normalized unless normalized.empty?
            end
          end

          def gaia_tool_suppressed?(name)
            gaia_suppressed_tool_names.include?(normalized_tool_name(name))
          end

          def gaia_advisory_value(key)
            data = gaia_advisory_data
            return nil unless data.respond_to?(:key?)

            data[key] || data[key.to_s]
          end

          def gaia_advisory_data
            enrichment = @enrichments['gaia:advisory']
            return {} unless enrichment.respond_to?(:key?)

            enrichment[:data] || enrichment['data'] || {}
          end

          def registry_entry_name(entry)
            if entry.is_a?(Hash)
              entry[:name] || entry['name']
            elsif entry.respond_to?(:tool_name)
              entry.tool_name
            elsif entry.respond_to?(:name)
              entry.name
            end
          end

          def normalized_tool_name(name)
            name.to_s.tr('.', '_')
          end
        end
      end
    end
  end
end
