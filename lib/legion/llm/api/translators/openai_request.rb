# frozen_string_literal: true

require 'securerandom'
require 'legion/logging/helper'
require 'legion/llm/api/client_translators/shared_extractors'

module Legion
  module LLM
    module API
      module Translators
        module OpenAIRequest
          extend Legion::Logging::Helper
          extend Legion::LLM::API::ClientTranslators::SharedExtractors

          TEXT_BLOCK_SEPARATOR = "\n\n"

          module_function

          def normalize(body)
            log.debug('[llm][translator][openai_request] action=normalize')
            messages, system = extract_messages_and_system(body[:messages] || body['messages'] || [])
            tools = normalize_tools(body[:tools] || body['tools'])
            model = body[:model] || body['model']
            stream = body[:stream] || body['stream']
            max_tokens = body[:max_tokens] || body['max_tokens']
            temperature = body[:temperature] || body['temperature']

            result = {
              messages:    messages,
              model:       model,
              stream:      stream == true,
              max_tokens:  max_tokens,
              temperature: temperature,
              tools:       tools
            }
            result[:system] = system if system

            log.debug("[llm][translator][openai_request] action=normalized messages=#{messages.size} has_system=#{!system.nil?} tools=#{tools&.size || 0}")
            result.compact
          end

          def extract_messages_and_system(raw)
            split_chat_messages(messages: raw) do |message, role|
              entry = { role: role, content: extract_content(message[:content]) }
              entry[:tool_calls] = normalize_assistant_tool_calls(message[:tool_calls]) if role == :assistant && message[:tool_calls]
              entry[:tool_call_id] = message[:tool_call_id] if role == :tool
              entry[:name] = message[:name] if role == :tool
              role == :tool ? entry.compact : entry
            end
          end

          def normalize_assistant_tool_calls(tool_calls)
            return nil unless tool_calls.is_a?(Array) && tool_calls.any?

            tool_calls.filter_map do |tc|
              tc = tc.transform_keys(&:to_sym) if tc.respond_to?(:transform_keys)
              fn = tc[:function]
              fn = fn.transform_keys(&:to_sym) if fn.respond_to?(:transform_keys)
              next unless fn.is_a?(Hash)

              {
                id:        tc[:id] || "call_#{fn[:name]}_#{SecureRandom.hex(8)}",
                name:      fn[:name].to_s,
                arguments: fn[:arguments].is_a?(String) ? Legion::JSON.parse(fn[:arguments]) : (fn[:arguments] || {})
              }
            rescue StandardError => e
              log.warn("[llm][translator][openai_request] action=normalize_tool_call error=#{e.message}")
              nil
            end
          end

          def extract_content(content)
            return content if content.is_a?(String)
            return content unless content.is_a?(Array)

            # Normalize keys once up front to avoid repeated transform_keys calls.
            normalized = content.map do |block|
              block.respond_to?(:transform_keys) ? block.transform_keys(&:to_sym) : block
            end

            has_non_text = normalized.any? { |part| !part.is_a?(Hash) || part[:type].to_s != 'text' }
            return canonicalize_content_parts(normalized) if has_non_text

            normalized.filter_map do |b|
              b[:text] if b[:type].to_s == 'text'
            end.join(TEXT_BLOCK_SEPARATOR)
          end

          def normalize_tools(raw_tools)
            return nil if raw_tools.nil? || !raw_tools.is_a?(Array) || raw_tools.empty?

            raw_tools.filter_map do |tool|
              t = tool.respond_to?(:transform_keys) ? tool.transform_keys(&:to_sym) : tool
              unless t[:type].to_s == 'function'
                log.debug("[llm][translator][openai_request] action=skip_unsupported_tool type=#{t[:type]}")
                next
              end

              fn = t[:function]
              fn = fn.transform_keys(&:to_sym) if fn.respond_to?(:transform_keys)
              next unless fn.is_a?(Hash)

              {
                name:        fn[:name].to_s,
                description: fn[:description].to_s,
                parameters:  fn[:parameters] || {}
              }
            end
          end
        end
      end
    end
  end
end
