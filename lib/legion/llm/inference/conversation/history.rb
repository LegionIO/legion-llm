# frozen_string_literal: true

require 'date'
require 'legion/logging/helper'
require 'legion/extensions/llm/canonical'

module Legion
  module LLM
    module Inference
      module Conversation
        class InvariantError < StandardError
          def initialize(message:, **)
            super(message)
          end
        end

        class InvalidHistoryTokenError < InvariantError
          attr_reader :reason

          def initialize(reason:, **)
            @reason = reason
            super(message: "Invalid conversation history token: #{reason}")
          end
        end

        class ReentrantHistoryOperationError < InvariantError
          attr_reader :operation

          def initialize(operation:, **)
            @operation = operation
            super(message: "Reentrant conversation history operation: #{operation}")
          end
        end

        class PendingArchiveError < StandardError
          def initialize(conversation_id:, intent_id:, **)
            super("Conversation #{conversation_id} has pending archive #{intent_id}")
          end
        end

        class HistoryLease
          include Legion::Logging::Helper

          attr_reader :record, :thread
          attr_accessor :active, :revision, :snapshot

          def initialize(record:, **)
            @record = record
            @thread = ::Thread.current
            @active = true
            @revision = record[:revision]
          end
        end

        class Snapshot
          include Legion::Logging::Helper

          attr_reader :generation, :raw_messages, :messages, :owned_regular_ids, :protected_context, :visible_only

          def initialize(lease:, raw_messages:, messages:, owned_regular_ids: nil, revision: lease.revision,
                         generation: lease.record[:generation], protected_context: lease.record[:protected_context], visible_only: false, **)
            @lease = lease
            @revision = revision
            @generation = generation
            @protected_context = protected_context == true
            @visible_only = visible_only
            if visible_only
              raw_messages = Legion::LLM::Inference::Conversation.visible_rows(rows: raw_messages)
              messages = Legion::LLM::Inference::Conversation.visible_rows(rows: messages)
            end
            @raw_messages = raw_messages.freeze
            @messages = messages.freeze
            @owned_regular_ids = (owned_regular_ids || messages.map { |row| row[:id] }).freeze
            freeze
          end

          private

          attr_reader :lease, :revision
        end

        class PreparedReplacement
          include Legion::Logging::Helper

          def initialize(lease:, revision:, rows:, **)
            @lease = lease
            @revision = revision
            @rows = rows.freeze
            freeze
          end

          private

          attr_reader :lease, :revision, :rows
        end

        class ArchiveIntent
          include Legion::Logging::Helper

          attr_reader :generation, :operation_id, :status, :backend, :payload,
                      :owned_regular_ids, :prepared_retained_rows, :dropped_message_ids, :accounting, :projection_superseded

          def initialize(generation:, operation_id:, status:, backend:, payload:, owned_regular_ids:,
                         prepared_retained_rows:, dropped_message_ids:, accounting:, projection_superseded: false, **)
            @generation = generation
            @operation_id = operation_id.dup.freeze
            @status = status
            @backend = backend
            @payload = payload
            @owned_regular_ids = owned_regular_ids
            @prepared_retained_rows = prepared_retained_rows
            @dropped_message_ids = dropped_message_ids
            @accounting = accounting
            @projection_superseded = projection_superseded
            freeze
          end

          def confirmed(**)
            self.class.new(generation: generation, operation_id: operation_id, status: :confirmed,
                           backend: backend, payload: payload, owned_regular_ids: owned_regular_ids,
                           prepared_retained_rows: prepared_retained_rows,
                           dropped_message_ids: dropped_message_ids, accounting: accounting, projection_superseded: projection_superseded)
          end

          def supersede_projection(**)
            return self if projection_superseded

            self.class.new(generation: generation, operation_id: operation_id, status: status,
                           backend: backend, payload: payload, owned_regular_ids: owned_regular_ids,
                           prepared_retained_rows: prepared_retained_rows,
                           dropped_message_ids: dropped_message_ids, accounting: accounting, projection_superseded: true)
          end
        end

        module HistoryValues
          module_function

          def copy(value:, immutable: false, ancestors: {}.compare_by_identity, **)
            return value if value.nil? || value == true || value == false || value.is_a?(Symbol) ||
                            value.is_a?(Integer) || value.is_a?(Float) || value.is_a?(Rational)

            raise ArgumentError, 'Cyclic conversation value' if ancestors.key?(value)

            ancestors[value] = true
            begin
              result = case value
                       when String, Time, Date then value.dup
                       when Array
                         value.map { |item| copy(value: item, immutable: immutable, ancestors: ancestors) }
                       when Hash
                         value.to_h do |key, item|
                           [copy(value: key, immutable: immutable, ancestors: ancestors),
                            copy(value: item, immutable: immutable, ancestors: ancestors)]
                         end
                       when Legion::Extensions::Llm::Canonical::Message,
                            Legion::Extensions::Llm::Canonical::ContentBlock,
                            Legion::Extensions::Llm::Canonical::ToolCall
                         fields = value.members.to_h do |member|
                           [member, copy(value: value.public_send(member), immutable: immutable, ancestors: ancestors)]
                         end
                         value.class.build(**fields)
                       else
                         raise ArgumentError, "Unsupported conversation value: #{value.class}"
                       end
              immutable ? freeze_graph(value: result) : result
            ensure
              ancestors.delete(value)
            end
          end

          def freeze_graph(value:, **)
            case value
            when Hash
              value.each do |key, item|
                freeze_graph(value: key)
                freeze_graph(value: item)
              end
            when Array
              value.each { |item| freeze_graph(value: item) }
            when Legion::Extensions::Llm::Canonical::Message,
                 Legion::Extensions::Llm::Canonical::ContentBlock,
                 Legion::Extensions::Llm::Canonical::ToolCall
              value.members.each { |member| freeze_graph(value: value.public_send(member)) }
            end
            value.freeze
          end
        end

        private_constant :HistoryLease, :PreparedReplacement, :HistoryValues
      end
    end
  end
end
