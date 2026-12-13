# frozen_string_literal: true

require 'legion/extensions/llm/canonical'

module Legion
  module LLM
    module Inference
      module ContextAccounting
        TOKEN_CHAR_DIVISOR = 4
        SCHEMA_VERSION = 1

        TOKEN_KEYS = %i[
          request_message_estimated_tokens
          loaded_history_estimated_tokens
          curated_history_estimated_tokens
          curation_saved_estimated_tokens
          stripped_thinking_estimated_tokens
          archived_history_estimated_tokens
          archive_saved_estimated_tokens
          context_window_saved_estimated_tokens
          rag_injected_estimated_tokens
          system_prompt_estimated_tokens
          baseline_system_estimated_tokens
          tool_definition_estimated_tokens
          final_context_estimated_tokens
        ].freeze

        COUNT_KEYS = %i[
          loaded_history_message_count
          curated_history_message_count
          archived_history_message_count
          stripped_thinking_message_count
          context_window_message_count_before
          context_window_message_count_after
          rag_entry_count
          tool_definition_count
        ].freeze

        CONTEXT_ACCOUNTING_STATUS_RANK = {
          'missing'             => 0,
          'profile_skipped'     => 1,
          'partial'             => 2,
          'estimated'           => 3,
          'provider_reconciled' => 4
        }.freeze

        module_function

        def empty(status: :estimated)
          {
            schema_version:   SCHEMA_VERSION,
            status:           status,
            estimator:        { name: :legion_char_div_four, version: 1 },
            counts:           COUNT_KEYS.to_h { |key| [key, 0] },
            tokens:           TOKEN_KEYS.to_h { |key| [key, 0] },
            reconciliation:   {},
            component_status: {
              context_load:   :not_observed,
              curation:       :not_observed,
              archive:        :not_observed,
              rag:            :not_observed,
              tools:          :not_observed,
              system:         :not_observed,
              context_window: :not_observed,
              thinking_strip: :not_observed
            },
            events:           []
          }
        end

        def estimate_text_tokens(text)
          (text.to_s.length / TOKEN_CHAR_DIVISOR.to_f).ceil
        end

        def estimate_message_tokens(messages)
          Array(messages).sum { |message| estimate_text_tokens(message_text(message)) }
        end

        # Net text reduction for one transformation, not bytes, tokens, or
        # cumulative reclaimed storage. Count blocks without joining their text.
        def text_reduction_counts(before_messages:, after_messages:)
          original_chars, result_chars = [before_messages, after_messages].map do |messages|
            Array(messages).sum do |message|
              content = case message
                        when Hash then message[:content] || message['content']
                        when Legion::Extensions::Llm::Canonical::Message then message.content
                        else message
                        end
              content_text_characters(content: content)
            end
          end
          { original_chars: original_chars, result_chars: result_chars, chars_removed: [original_chars - result_chars, 0].max }
        end

        # Keep wire-key normalization local to logging; token estimation is unchanged.
        def content_text_characters(content:)
          case content
          when Array
            content.sum { |part| content_text_characters(content: part) }
          when Legion::Extensions::Llm::Canonical::ContentBlock
            content_text_characters(content: content.text)
          when Hash
            text = content[:text] || content['text']
            text ? text.to_s.length : content_text_characters(content: content[:content] || content['content'])
          else
            part_text(content).length
          end
        end
        private_class_method :content_text_characters

        def estimate_json_tokens(value)
          estimate_text_tokens(Legion::JSON.dump(value || {}))
        end

        # Extract plain text from a message for token estimation.
        #
        # IMPORTANT: Canonical::Message is a Ruby data struct; #to_s returns the
        # struct's #inspect dump (timestamps, nested ContentBlocks, tool_calls,
        # etc.) — counting that as "text" inflates a hello-world payload to
        # ~3.4MB → ~854K char-div-4 "tokens" and breaks Router.request_lane's
        # context-window filter. Use the canonical #text accessor.
        def message_text(message)
          return message if message.is_a?(String)
          return content_text(message[:content]) if message.is_a?(Hash)
          return message.text.to_s if message.respond_to?(:text)

          ''
        end

        def content_text(content)
          case content
          when nil    then ''
          when String then content
          when Array  then content.map { |part| part_text(part) }.join("\n")
          else             part_text(content)
          end
        end

        def part_text(part)
          return part if part.is_a?(String)
          return (part[:text] || content_text(part[:content])).to_s if part.is_a?(Hash)
          # Canonical::ContentBlock — only text/thinking blocks carry textual content;
          # tool_use / tool_result / image have nil or non-text payloads.
          return part.text.to_s if part.respond_to?(:text?) && part.text?
          return part.text.to_s if part.respond_to?(:text) && !part.respond_to?(:text?)

          ''
        end

        def event(event_type:, component:, before_tokens:, after_tokens:, before_count: 0, after_count: 0, metadata: {})
          {
            event_type:              event_type,
            component:               component,
            estimated_tokens_before: before_tokens.to_i,
            estimated_tokens_after:  after_tokens.to_i,
            estimated_tokens_delta:  after_tokens.to_i - before_tokens.to_i,
            message_count_before:    before_count.to_i,
            message_count_after:     after_count.to_i,
            metadata:                metadata
          }
        end
      end
    end
  end
end
