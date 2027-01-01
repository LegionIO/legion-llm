# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/llm/inference/conversation/history'
require 'legion/llm/inference/conversation/replay_state'

module Legion
  module LLM
    module Inference
      module Conversation
        # The answer ID is local to this generation. A replacement answer
        # cannot reuse the earlier reply's delivery while Rack is finishing.
        TurnBinding = ::Data.define(:context, :answer_id)
        private_constant :TurnBinding

        # A private projection of one admitted prompt. The dialogue and replay
        # journal always describe the original messages, including on retries.
        class TurnContext
          include Legion::Logging::Helper

          REFERENCE_KEYS = %i[advisory_id identity context_key exchange_id conversation_id].freeze
          private_constant :REFERENCE_KEYS

          attr_reader :block, :reference, :issuer, :lifetime, :profile, :artifact

          def initialize(block:, reference:, profile: nil, artifact: nil, issuer: :gaia, lifetime: :turn, **)
            raise ArgumentError, 'Expected GAIA turn context' unless issuer == :gaia && lifetime == :turn
            raise ArgumentError, 'Invalid GAIA profile' unless profile.nil? || present?(value: profile)
            unless (block.nil? && profile) || (block.is_a?(Legion::Extensions::Llm::Canonical::ContentBlock) && block.text? && present?(value: block.text))
              raise ArgumentError, 'Turn context requires a canonical text block'
            end
            raise ArgumentError, 'Incomplete turn context reference' unless reference.is_a?(Hash) && REFERENCE_KEYS.all? { |key| present?(value: reference[key]) }

            ids = reference[:adjustment_ids]
            unless ids.is_a?(Array) && ids.empty? == block.nil? && ids.all? { |id| present?(value: id) } && ids.uniq.size == ids.size
              raise ArgumentError, 'Turn context requires distinct adjustment IDs'
            end
            if artifact && !(artifact.is_a?(Hash) && ids.include?(artifact[:id]) && present?(value: artifact[:text]) && block.text.end_with?(artifact[:text]))
              raise ArgumentError, 'Requested work must match the pending context'
            end

            @issuer = issuer
            @lifetime = lifetime
            @profile = profile&.dup&.freeze
            @artifact = HistoryValues.copy(value: artifact, immutable: true) if artifact
            @block = HistoryValues.copy(value: block, immutable: true)
            @reference = HistoryValues.copy(value: reference.slice(*REFERENCE_KEYS, :adjustment_ids), immutable: true)
            freeze
          end

          def for_prompt?(conversation_id:, message:, **)
            conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey) && reference[:conversation_id] == conversation_id.public_id &&
              message&.role == :user && !message.tool_call_id && Array(message.tool_calls).empty?
          end

          private

          def present?(value:)
            value.is_a?(String) && !value.strip.empty?
          end
        end

        class << self
          # Replay only exact earlier input occurrences from this caller's
          # journal. A delta also requires the exact journal that validated
          # its restored or echoed dialogue on this request.
          def turn_contexts(conversation_id:, messages:, history_mode:, verified_dialogue: nil, **)
            return {} unless conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey) && block_given?
            return {} unless history_mode == :replay || (history_mode == :delta && verified_dialogue.is_a?(Hash))
            return {} if messages.size < 2

            state, known = turn_context_snapshot(conversation_id: conversation_id)
            return {} unless known&.any?
            return {} if verified_dialogue && !verified_dialogue[:state].equal?(state)

            # A supplied transcript must be the complete suffix of live
            # deliveries. A restored prefix already passed local curation.
            replayed = state.replayed_prompts(messages: verified_dialogue ? messages[...-1] : messages, delta: verified_dialogue)
            matched = replayed.select do |id, _|
              known[id]&.answer_id && known[id].answer_id == state.binding_for(message_id: id)[:delivered_answer_id]
            end
            return {} if matched.empty?

            # The issuer checks the actual delivery and live policy. Never
            # invoke it while holding a registry lock, row lock or history pin.
            authorized = matched.select { |id, _| yield(known.fetch(id).context.reference) == true }
            mutate_record(conversation_id) do |record|
              next if record[:deleted] || !record[:replay_state].equal?(state)

              current = record[:turn_contexts]
              expired = matched.keys - authorized.keys
              expired.select! { |id| current[id].equal?(known[id]) }
              record[:turn_contexts] = current.except(*expired).freeze unless expired.empty?
              authorized.each_with_object({}) do |(id, index), result|
                result[index] = current[id].context.block if current[id].equal?(known[id])
              end
            end || {}
          end

          # A pending client call can continue the same turn. It does not
          # turn the accompanying host profile into historical guidance.
          def pending_turn_context(conversation_id:, messages:, client_results:, **)
            return unless conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey) && client_results

            state, known = turn_context_snapshot(conversation_id: conversation_id)
            id = state&.client_handoff&.fetch(:prompt_id)
            return unless id && known.key?(id) && !known[id].answer_id && state.pending_results?(messages: messages, client_results: client_results)

            mutate_record(conversation_id) do |record|
              next if record[:deleted] || !record[:replay_state].equal?(state)

              known[id].context if record[:turn_contexts][id].equal?(known[id])
            end
          end

          # Structural curation can omit or rewrite rows without physically
          # replacing the conversation. Only retire rows in its own snapshot.
          def prune_turn_contexts!(conversation_id:, source:, retained:, **)
            return unless conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)

            _, known = turn_context_snapshot(conversation_id: conversation_id)
            return unless known&.any?

            # Compare long histories outside the payload lock. Never retire a
            # newer context issued while that comparison was running.
            remaining = retained_turn_contexts(contexts: known, source: source, retained: retained)
            return if remaining.equal?(known)

            removed = known.keys - remaining.keys
            mutate_record(conversation_id) do |record|
              current = record[:turn_contexts]
              removed.select! { |id| current[id].equal?(known[id]) }
              record[:turn_contexts] = current.except(*removed).freeze unless removed.empty?
            end
            nil
          end

          private

          def turn_context_snapshot(conversation_id:)
            with_record(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize { [record[:replay_state], record[:turn_contexts]] }
            end
          end

          def next_turn_contexts(record:, handoff:, input:, fresh:, context:, answer_id:)
            return {}.freeze if record[:deleted]

            contexts = record[:turn_contexts]
            return contexts if contexts.empty? && !context

            previous = record[:replay_state].client_handoff&.fetch(:prompt_id)
            pending = handoff && !handoff.key?(:results) ? handoff[:prompt_id] : nil
            contexts = contexts.except(previous).freeze if previous && previous != pending && contexts.key?(previous)
            return contexts unless input

            # A regenerated answer can supersede its own context. The journal
            # alone cannot resurrect an erased or compressed prompt.
            id = input.fetch(:message_id)
            return contexts.except(id).freeze if id == pending && !context
            return contexts unless context && (id == fresh&.fetch(:id) || contexts.key?(id))
            return contexts if id != pending && (context.profile || context.artifact || !answer_id)

            contexts.merge(id => TurnBinding.new(context: context, answer_id: id == pending ? nil : answer_id)).freeze
          end

          def without_turn_sources(contexts:, ids:)
            return contexts if contexts.empty? || ids.empty?

            removed = ids.to_set
            contexts.reject { |id, entry| removed.include?(id) || removed.include?(entry.answer_id) }.freeze
          end

          def retained_turn_contexts(contexts:, source:, retained:)
            return contexts if contexts.empty?

            watched = contexts.keys.to_set
            contexts.each_value { |entry| watched << entry.answer_id if entry.answer_id }
            removed = {}
            source.each { |row| removed[row[:id]] = row if watched.include?(row[:id]) }
            retained.each do |row|
              original = removed[row[:id]]
              next unless original && row[:role] == original[:role] && !row[:__deleted__] && !row[:curated]
              next if row[:sidechain] || row[:agent_id] || row[:tool_call_id] || Array(row[:tool_calls]).any?

              removed.delete(row[:id]) if original[:content] == row[:content]
            end
            without_turn_sources(contexts: contexts, ids: removed.keys)
          end
        end
      end
    end
  end
end
