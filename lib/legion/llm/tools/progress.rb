# frozen_string_literal: true

require 'legion/extensions/llm/canonical'
require 'legion/logging/helper'

module Legion
  module LLM
    module Tools
      # The executor owns correlation. A synchronous child tool inherits the
      # outer stream, whose client only knows the outer server call ID.
      module Progress
        class << self
          include Legion::Logging::Helper
        end

        module_function

        def report(message:, metadata: {}, **)
          ::Thread.current[:legion_current_tool_progress]&.call(message: message, metadata: metadata)
          nil
        end

        def during(request:, tool_call:, stream:, **)
          return yield unless stream

          previous = ::Thread.current[:legion_current_tool_progress]
          raise ArgumentError, 'tool progress requires a Canonical::ToolCall' unless tool_call.is_a?(Legion::Extensions::Llm::Canonical::ToolCall)

          index = 0
          # Unwind past the SDK's tool exception handler on a client write
          # failure. A disconnected stream is never a failed tool execution.
          failure = catch do |abort|
            ::Thread.current[:legion_current_tool_progress] = lambda do |message:, metadata:|
              chunk = Legion::Extensions::Llm::Canonical::Chunk.tool_progress(
                request_id: request.id, conversation_id: request.conversation_id, exchange_id: tool_call.exchange_id,
                tool_call_id: tool_call.id, delta: message, metadata: metadata, index: index
              )
              index += 1
              stream.call(chunk)
            rescue StandardError => e
              handle_exception(e, level: :warn, handled: false, operation: :tool_progress)
              throw abort, e
            end
            return yield
          end
          raise failure
        ensure
          ::Thread.current[:legion_current_tool_progress] = previous if stream
        end
      end
    end
  end
end
