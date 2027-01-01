# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/json'

module Legion
  module LLM
    module API
      module ClientTranslators
        # OpenAI clients execute ordinary function calls regardless of their
        # completed status. Server executions therefore use visible assistant
        # content, preserving the exchange without requesting client execution.
        module ServerToolTranscript
          include Legion::Logging::Helper

          def pending_client_tool?(tool_call:, **)
            if tool_call.is_a?(Hash)
              # Older formatters accept a client function hash without a
              # source. Explicit server ownership always wins.
              item = tool_call.transform_keys(&:to_sym)
              return false if item[:source] && item[:source].to_s != 'client'

              return [nil, 'pending'].include?(item[:status]&.to_s) && item[:result].nil? && item[:error].nil?
            end

            tool_call.source == :client && [nil, :pending].include?(tool_call.status) && tool_call.result.nil? && tool_call.error.nil?
          end

          def completed_server_transcript(tools:, **)
            Array(tools).filter_map do |call|
              next unless call.is_a?(Legion::Extensions::Llm::Canonical::ToolCall)
              next unless %i[special registry extension mcp].include?(call.source)
              next if call.result.nil? && call.error.nil? && !%i[success error].include?(call.status)

              server_tool_exchange_text(tool_call: call)
            end.join
          end

          def server_tool_call_text(id:, name:, arguments:, **)
            arguments = Legion::JSON.load(arguments) if arguments.is_a?(String)
            record = { id: id, name: name, arguments: arguments }
            "\n\nLegionIO server tool call:\n#{Legion::JSON.dump(record)}\n"
          end

          def server_tool_result_text(id:, result:, **)
            text = result.is_a?(String) ? result : Legion::JSON.dump(result)
            "\nLegionIO server tool result (#{id}):\n#{text}\n\n"
          end

          def server_tool_exchange_text(tool_call:, **)
            result = tool_call.result.nil? ? tool_call.error : tool_call.result
            server_tool_call_text(id: tool_call.id, name: tool_call.name, arguments: tool_call.arguments) +
              server_tool_result_text(id: tool_call.id, result: result)
          end
        end
      end
    end
  end
end
