# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'

module Legion
  module LLM
    module API
      module Native
        # A returned assistant call is history. Execution authority is assigned
        # by the executor for this request, never by a replayed wire record.
        module ToolHandoff
          include Legion::Logging::Helper

          def native_history(messages:, **)
            messages.map do |message|
              next message unless message.is_a?(Hash) && message[:tool_calls]

              invalid_native_call! unless message[:tool_calls].is_a?(Array)
              next message if message[:tool_calls].empty?

              invalid_native_call! unless message[:role].to_s == 'assistant'

              calls = message[:tool_calls].map do |call|
                invalid_native_call! unless call.is_a?(Hash)
                invalid_native_call! unless call[:id].is_a?(String) && !call[:id].empty?
                function = call.fetch(:function, call)
                invalid_native_call! unless function.is_a?(Hash) && function[:name].is_a?(String) && !function[:name].empty?

                arguments = function.fetch(:arguments, {})
                arguments = Legion::JSON.load(arguments) if arguments.is_a?(String)
                invalid_native_call! unless arguments.is_a?(Hash)

                { id: call[:id], name: function[:name], arguments: arguments }
              end
              message.merge(tool_calls: calls)
            end
          rescue Legion::JSON::ParseError => e
            failure = e.class.new('Invalid native tool arguments')
            failure.set_backtrace(e.backtrace)
            handle_exception(failure, level: :warn, operation: :read_native_tool_arguments)
            invalid_native_call!
          end

          private

          def invalid_native_call!(**)
            halt 400, { 'Content-Type' => 'application/json' },
                 Legion::JSON.dump({ error: { code: 'invalid_messages', message: 'tool calls require a name and object arguments' } })
          end
        end
      end
    end
  end
end
