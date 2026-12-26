# frozen_string_literal: true

require 'digest/sha2'
require 'monitor'
require 'securerandom'

require 'legion/json'
require 'legion/logging/helper'
require 'legion/extensions/llm/canonical'
require 'legion/llm/inference/conversation/history'
require 'legion/llm/inference/conversation/replay_state'
require 'legion/llm/inference/conversation/turn_context'

module Legion
  module LLM
    module Inference
      module Conversation
        extend Legion::Logging::Helper

        METADATA_ROLE = :__metadata__
        CURATED_ROLE  = :__curated__

        # A wire ID can be any client-supplied string. Keep owned records in
        # a distinct key type, even if a caller replays a printed key.
        HistoryKey = ::Data.define(:public_id, :scope) do
          def to_s = public_id.to_s
        end

        class << self
          def append(conversation_id, role:, content:, parent_id: nil, sidechain: false,
                     message_group_id: nil, agent_id: nil, **metadata)
            prepared = build_row(role:, content:, parent_id:, sidechain:, message_group_id:, agent_id:, metadata:)
            signature = ReplayState.legacy_signature(attributes: prepared) unless internal_role?(role)
            row = nil
            with_record(conversation_id, create: true) do |record|
              if internal_role?(role)
                record[:write_monitor].synchronize do
                  row = prepared.merge(seq: next_seq(record)).freeze
                  record[:messages] = (record[:messages] + [row]).freeze
                end
              else
                record[:replay_mutex].synchronize do
                  state = record[:write_monitor].synchronize { record[:replay_state] } # rubocop:disable Legion/Framework/MutexNestedSync -- fixed replay -> payload lock order
                  binding = { message_id: prepared[:id], signature:, origin: signature ? :input : :opaque }
                  next_state = ReplayState.new(entries: state.entries + [binding])
                  record[:write_monitor].synchronize do # rubocop:disable Legion/Framework/MutexNestedSync -- fixed replay -> payload lock order
                    row = prepared.merge(seq: next_seq(record)).freeze
                    next_messages = (record[:messages] + [row]).freeze
                    ::Thread.handle_interrupt(::Exception => :never) do
                      record[:turn_contexts] = record[:turn_contexts].except(state.client_handoff[:prompt_id]).freeze if state.client_handoff
                      record[:messages] = next_messages
                      record[:replay_state] = next_state
                    end
                  end
                end
              end
            end
            detached(row)
          end

          def messages(conversation_id, expected_generation: nil, visible_only: false, **)
            result = with_record(conversation_id, create: false) do |record|
              next if expected_generation && record[:generation] != expected_generation

              record[:write_monitor].synchronize do
                rows = records_for_read(record: record, visible_only: visible_only).reject { |message| internal_role?(message[:role]) }
                ordered = chain_or_seq(rows)
                detached(visible_only ? visible_rows(rows: ordered) : ordered)
              end
            end
            result || (expected_generation ? nil : [])
          end

          def raw_messages(conversation_id, expected_generation: nil, **)
            result = with_record(conversation_id, create: false) do |record|
              next if expected_generation && record[:generation] != expected_generation

              record[:write_monitor].synchronize { detached(record[:messages]) }
            end
            result || (expected_generation ? nil : [])
          end

          def build_chain(conversation_id, include_sidechains: false, **)
            raw = all_raw_messages(conversation_id)
            raw = raw.reject { |message| message[:sidechain] } unless include_sidechains
            raw = raw.reject { |message| internal_role?(message[:role]) }
            detached(reconstruct_chain(raw))
          end

          def sidechain_messages(conversation_id, agent_id: nil, **)
            raw = all_raw_messages(conversation_id)
            result = raw.select { |message| message[:sidechain] && !internal_role?(message[:role]) }
            result = result.select { |message| message[:agent_id] == agent_id } unless agent_id.nil?
            detached(result.sort_by { |message| message[:seq] })
          end

          def ingest_turn(conversation_id:, messages:, generated_messages:, assistant_message:, task_id: nil, history_mode: :replay, protected_context: false,
                          client_calls: nil, client_results: nil, turn_context: nil, submission: nil, previous_delivery: false, **)
            raise ArgumentError, 'history_mode must be :delta or :replay' unless %i[delta replay].include?(history_mode)
            raise ArgumentError, 'Expected a TurnContext' unless turn_context.nil? || turn_context.is_a?(Legion::LLM::Inference::Conversation::TurnContext)

            canonical_class = Legion::Extensions::Llm::Canonical::Message
            input = validate_canonical_messages(messages, canonical_class)
            submission = scoped_submission(conversation_id: conversation_id, submission: submission, input: input)
            attach_context = turn_context&.for_prompt?(conversation_id: conversation_id, message: input.last)
            generated = validate_canonical_messages(generated_messages, canonical_class)
            validate_canonical_message(assistant_message, canonical_class) if assistant_message
            input_signatures = input.map { |message| ReplayState.signature(message:) }
            prepared_input = input.map { |message| canonical_storage_row(message:, conversation_id:, task_id:) }
            prepared_generated = generated.map do |message|
              canonical_storage_row(message:, conversation_id:, task_id:).merge(id: SecureRandom.uuid)
            end
            prepared_assistant = canonical_assistant_row(assistant_message)
            generated_signatures = generated.map { |message| ReplayState.signature(message:) }
            assistant_signature = ReplayState.signature(message: assistant_message) if assistant_message

            receipt = nil
            with_record(conversation_id, create: true) do |record|
              record[:replay_mutex].synchronize do
                state = record[:write_monitor].synchronize { record[:replay_state] } # rubocop:disable Legion/Framework/MutexNestedSync -- fixed replay -> payload lock order
                matches = replay_matches(state: state, input: input, signatures: input_signatures, history_mode: history_mode, submission: submission)
                matches_by_input = matches.to_h
                matched_ids = matches.map { |(_, journal_index)| state.entries[journal_index][:message_id] }
                new_input = []
                input_bindings = prepared_input.each_with_index.map do |row, index|
                  if matches_by_input.key?(index)
                    state.entries[matches_by_input[index]]
                  else
                    allocated = row.merge(id: SecureRandom.uuid)
                    new_input << allocated
                    { message_id: allocated[:id], signature: input_signatures[index], origin: :input }
                  end
                end
                generated_bindings = prepared_generated.each_with_index.map do |row, index|
                  signature = generated_signatures[index] unless input.empty?
                  { message_id: row[:id], signature:, origin: signature ? :generated : :opaque }
                end
                if prepared_assistant
                  signature = assistant_signature unless input.empty?
                  generated_bindings << { message_id: prepared_assistant[:id], signature:, origin: signature ? :generated : :opaque }
                end
                if submission
                  bind_submission!(submission: submission, state: state, answer: prepared_assistant, previous_delivery: previous_delivery,
                                   matches_by_input: matches_by_input, input_bindings: input_bindings, generated_bindings: generated_bindings)
                end
                next_state = state.merge(input_bindings:, matches:, generated_bindings:, client_calls: client_calls, client_results: client_results)
                new_generated = prepared_generated + (prepared_assistant ? [prepared_assistant] : [])
                record[:write_monitor].synchronize do # rubocop:disable Legion/Framework/MutexNestedSync -- fixed replay -> payload lock order
                  rows = assign_rows(record:, rows: new_input + new_generated)
                  next_messages = (record[:messages] + rows).freeze
                  contexts = next_turn_contexts(record: record, handoff: next_state.client_handoff, input: input_bindings.last,
                                                fresh: new_input.last, answer_id: prepared_assistant&.fetch(:id), context: attach_context ? turn_context : nil)
                  generated_rows = rows.drop(new_input.length)
                  receipt = {
                    request_messages:    detached(rows.take(new_input.length)),
                    generated_messages:  detached(generated_rows.take(prepared_generated.length)),
                    assistant_message:   prepared_assistant && detached(generated_rows.last),
                    matched_message_ids: detached(matched_ids),
                    generation:          record[:generation]
                  }
                  receipt[:client_prompt_id] = next_state.client_handoff[:prompt_id] if next_state.client_handoff&.key?(:results)
                  receipt.freeze
                  ::Thread.handle_interrupt(::Exception => :never) do
                    record[:protected_context] = true if protected_context || contexts.any?
                    record[:turn_contexts] = contexts
                    record[:messages] = next_messages
                    record[:replay_state] = next_state
                  end
                end
              end
            end
            receipt
          end

          def append_internal_batch(conversation_id:, generation:, messages:, **)
            raise ArgumentError, 'Internal messages must be an Array' unless messages.is_a?(Array)

            rows = messages.map do |message|
              row = validate_stored_row(message:)
              raise ArgumentError, 'Internal batch requires internal roles' unless internal_role?(row[:role])

              row
            end

            result = false
            with_record(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize do
                next unless record[:generation] == generation

                rows = changed_curation_rows(stored: record[:messages], rows: rows)
                if rows.empty?
                  result = true
                  next
                end

                next_messages = (record[:messages] + assign_rows(record:, rows:)).freeze
                if record[:turn_contexts].any?
                  replaced = rows.filter_map { |row| row[:source_id] if row[:role] == Legion::LLM::Inference::Conversation::CURATED_ROLE }
                  record[:turn_contexts] = without_turn_sources(contexts: record[:turn_contexts], ids: replaced)
                end
                record[:messages] = next_messages
                result = true
              end
            end
            result
          end

          # The host binds principal_id to its verified issuer and tenant.
          # Tool continuations carry the same caller without a human-turn marker.
          def history_key(request: nil, conversation_id: nil, requested_by: nil, **)
            if request
              conversation_id = request.conversation_id
              requested_by = request.caller[:requested_by] if request.is_a?(Legion::LLM::Inference::Request) && request.caller.is_a?(Hash)
            end
            return conversation_id unless conversation_id && requested_by.is_a?(Hash) && requested_by[:type].to_s == 'human'

            principal = requested_by[:principal_id]
            return conversation_id unless principal.is_a?(String) && !principal.strip.empty?

            # Only requested_by can carry a host-authorized project. Request
            # metadata and nested caller context are client-controlled.
            scope = Digest::SHA256.hexdigest(Legion::JSON.dump(requested_by.values_at(:issuer, :tenant_id, :principal_id, :project)))
            HistoryKey.new(public_id: detached(conversation_id, immutable: true), scope: scope.freeze)
          end

          # ReplayState freezes its entries and indexes. Reading an existing
          # journal never creates an empty conversation or clones its history.
          def replay_state(conversation_id:, **)
            with_record(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize { record[:replay_state] }
            end
          end

          # A late Rack callback must not recreate a deleted record or
          # bind a reply to a replacement conversation with the same ID.
          def record_rendered_reply(conversation_id:, generation:, prompt_id:, message_id:, digest: nil, answer_digest: nil, response_digest: nil,
                                    displayed_signature: nil, progress_signature: nil, **)
            return unless conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)

            with_record(conversation_id, create: false) do |record|
              next unless record[:generation] == generation

              record[:replay_mutex].synchronize do
                bind_rendered_reply(record: record, prompt_id: prompt_id, message_id: message_id, digest: digest, answer_digest: answer_digest,
                                    response_digest: response_digest, displayed_signature: displayed_signature, progress_signature: progress_signature)
              end
            end
          end

          # Maintenance and replay reconciliation still own the tombstones.
          # Public projections omit them and any summaries derived from them.
          def visible_rows(rows:, **)
            hidden = rows.filter_map { |row| row[:id] if row[:__deleted__] }.to_set
            return rows if hidden.empty?

            rows.reject { |row| row[:__deleted__] || (row[:role] == CURATED_ROLE && hidden.include?(row[:source_id])) }
          end

          def conversation_exists?(conversation_id)
            record = lookup_record(conversation_id)
            !record.nil? && !record[:deleted]
          end

          # Unknown IDs can start a new conversation. A user-supplied title
          # cannot tombstone a conversation or undo an actual deletion.
          def tombstone_conversation(conversation_id:, **)
            removed = registry.synchronize do
              record = conversations[conversation_id]
              return false unless record

              record[:deleted] = true
              record
            end
            removed[:write_monitor].synchronize { removed[:turn_contexts] = {}.freeze }
            true
          end

          def tombstoned?(conversation_id:, item_ids: [], snapshot: nil, **)
            if snapshot
              # Keep the scoped record pinned through this single check.
              # An evicted or recreated conversation cannot validate old IDs.
              rejected = with_record(conversation_id, create: false) do |record|
                tombstoned_rows?(record: record, item_ids: item_ids, snapshot: snapshot)
              end
              return rejected != false
            end

            record = lookup_record(conversation_id)
            return false unless record
            return true if record[:deleted]
            return false if item_ids.empty?

            tombstoned_rows?(record: record, item_ids: item_ids)
          end

          def create_conversation(conversation_id, **metadata)
            prepared_metadata = detached(metadata, immutable: true)
            registry.synchronize do
              while (old = conversations[conversation_id]) && old[:pins].positive?
                raise ReentrantHistoryOperationError.new(operation: :recreate) if pinned_by_current_thread?(old)

                registry_cv.wait
              end
              conversations[conversation_id] = new_record(conversation_id:, metadata: prepared_metadata)
              evict_if_needed
            end
            conversation_id
          end

          def reset!
            registry.synchronize do
              conversations.each_value do |record|
                raise ReentrantHistoryOperationError.new(operation: :reset) if pinned_by_current_thread?(record)
              end
              registry_cv.wait until conversations.values.all? { |record| record[:pins].zero? }
              conversations.clear
              @lru_counter = 0
            end
            nil
          end

          def store_metadata(conversation_id, title: nil, tags: nil, model: nil, **)
            append(conversation_id, role:    METADATA_ROLE,
                                    content: Legion::JSON.dump({ title:, tags:, model: }.compact))
          end

          def read_metadata(conversation_id, tail_n: Legion::Settings[:llm][:conversation][:metadata_tail_messages], **)
            tail = all_raw_messages(conversation_id).last(tail_n).select { |message| message[:role] == METADATA_ROLE }
            return nil if tail.empty?

            Legion::JSON.parse(tail.last[:content])
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, handled: true, operation: 'llm.conversation.metadata_json_parse')
            nil
          end

          def read_sticky_state(conversation_id, **)
            with_record(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize { detached(record[:sticky_state] || {}) }
            end || {}.freeze
          end

          def write_sticky_state(conversation_id, state, **)
            with_record(conversation_id, create: false) do |record|
              next unless record

              copied = detached(state)
              record[:write_monitor].synchronize { record[:sticky_state] = copied.freeze }
            end
          end

          def set_skill_state(conversation_id, skill_key:, resume_at:, **)
            with_record(conversation_id, create: true) do |record|
              record[:write_monitor].synchronize { record[:skill_state] = detached({ skill_key:, resume_at: }) }
            end
          end

          def skill_state(conversation_id, **)
            with_record(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize { detached(record[:skill_state]) }
            end
          end

          def clear_skill_state(conversation_id, **)
            mutate_record(conversation_id) { |record| record.delete(:skill_state) }
          end

          def cancel_skill!(conversation_id, **)
            result = nil
            mutate_record(conversation_id) do |record|
              result = record.delete(:skill_state)
              record[:skill_cancelled] = true if result
            end
            result
          end

          def skill_cancelled?(conversation_id, **)
            with_record(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize { record[:skill_cancelled] == true }
            end || false
          end

          def clear_cancel_flag(conversation_id, **)
            mutate_record(conversation_id) { |record| record.delete(:skill_cancelled) }
          end

          def tombstone_item(conversation_id:, item_id:, **)
            result = nil
            mutate_record(conversation_id, maintenance: true) do |record|
              record[:messages] = record[:messages].map do |message|
                next message if message[:id] != item_id || internal_role?(message[:role])

                result = message[:__deleted__] ? message : message.merge(__deleted__: true).freeze
              end
              record[:turn_contexts] = without_turn_sources(contexts: record[:turn_contexts], ids: [item_id]) if result
            end
            detached(result)
          end

          def replace(conversation_id, messages, **)
            record = lookup_record(conversation_id)
            raise PendingArchiveError.new(conversation_id:, intent_id: record[:pending_archive].operation_id) if record && record[:maintenance_owner] == Thread.current && record[:pending_archive]

            with_maintenance(conversation_id, create: true) do |current|
              intent = current[:pending_archive]
              raise PendingArchiveError.new(conversation_id:, intent_id: intent.operation_id) if intent

              rows = messages.map { |message| validate_stored_row(message:) }
              current[:write_monitor].synchronize do
                internal = current[:messages].select { |message| internal_role?(message[:role]) }
                replacement = assign_rows(record: current, rows: rows + internal, start_seq: 1).freeze
                contexts = retained_turn_contexts(contexts: current[:turn_contexts], source: current[:messages], retained: replacement)
                ::Thread.handle_interrupt(::Exception => :never) do
                  current[:turn_contexts] = contexts
                  current[:messages] = replacement
                  current[:revision] += 1
                end
              end
            end
          end

          def migrate_parent_links!(conversation_id, **)
            with_maintenance(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize do
                rows = record[:messages].sort_by { |message| message[:seq] }
                next if rows.empty? || rows.any? { |message| message[:parent_id] }

                previous = nil
                record[:messages] = rows.map do |message|
                  copy = message.merge(parent_id: previous)
                  previous = copy[:id]
                  copy.freeze
                end.freeze
              end
            end
          end

          def branch(conversation_id, from_message_id:, **)
            source = nil
            with_record(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize { source = { rows: detached(record[:messages]), replay_state: record[:replay_state] } }
            end
            target = source && source[:rows].find { |message| message[:id] == from_message_id }
            raise ArgumentError, "Message #{from_message_id} not found in #{conversation_id}" unless target

            prefix = reconstruct_chain(source[:rows]).select { |message| message[:seq] <= target[:seq] }
            child_id = SecureRandom.uuid
            with_record(child_id, create: true) do |record|
              record[:replay_mutex].synchronize do
                record[:write_monitor].synchronize do # rubocop:disable Legion/Framework/MutexNestedSync -- fixed replay -> payload lock order
                  id_map = prefix.to_h { |message| [message[:id], SecureRandom.uuid] }
                  rows = prefix.map do |message|
                    message.merge(id: id_map[message[:id]], conversation_id: child_id,
                                  parent_id: id_map[message[:parent_id]])
                  end
                  assigned = assign_rows(record:, rows:)
                  source_to_child = prefix.each_with_index.to_h { |message, index| [message[:id], assigned[index]] }
                  assigned = detached(assigned.map { |row| remap_branch_summary(row:, source_to_child:) }, immutable: true)
                  entries = source[:replay_state].entries.filter_map do |binding|
                    next unless id_map.key?(binding[:message_id])

                    binding.except(:rendered_signature, :delivered_prompt_id, :delivered_answer_id, :answer_bytes, :displayed_signature).merge(message_id: id_map[binding[:message_id]])
                  end
                  represented = entries.to_set { |binding| binding[:message_id] }
                  prefix.each do |message|
                    next if internal_role?(message[:role]) || represented.include?(id_map[message[:id]])

                    entries << { message_id: id_map[message[:id]], signature: nil, origin: :opaque }
                  end
                  next_state = ReplayState.new(entries:)
                  ::Thread.handle_interrupt(::Exception => :never) do
                    record[:messages] = assigned
                    record[:replay_state] = next_state
                  end
                end
              end
            end
            child_id
          end

          def remap_branch_summary(row:, source_to_child:)
            return row unless row[:role] == CURATED_ROLE

            source_id = row[:source_id]
            source = source_to_child[source_id]
            return row unless source && !internal_role?(source[:role])

            payload = Legion::JSON.parse(row[:content])
            return row unless payload[:source_id] == source_id

            payload[:source_id] = source[:id]
            payload[:source_seq] = source[:seq]
            row.merge(source_id: source[:id], source_seq: source[:seq], content: Legion::JSON.dump(payload))
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, handled: true, operation: 'llm.conversation.branch_summary')
            row
          end

          def with_history_snapshot(conversation_id:, create: false, wait: true, visible_only: false, **)
            result = nil
            with_maintenance(conversation_id, create:, wait:) do |record, lease|
              raw = record[:write_monitor].synchronize do
                detached(records_for_read(record: record, visible_only: visible_only), immutable: true)
              end
              public_rows = raw.reject { |message| internal_role?(message[:role]) }
              snapshot = Snapshot.new(lease:, raw_messages: raw, messages: chain_or_seq(public_rows), visible_only: visible_only)
              lease.snapshot = snapshot
              result = yield(snapshot)
            end
            result
          end

          def read_snapshot(conversation_id:, visible_only: false, **)
            with_record(conversation_id, create: false) do |record|
              record[:write_monitor].synchronize do
                raw = detached(records_for_read(record: record, visible_only: visible_only), immutable: true)
                public_rows = raw.reject { |message| internal_role?(message[:role]) }
                Snapshot.new(lease: nil, generation: record[:generation], revision: record[:revision], protected_context: record[:protected_context],
                             raw_messages: raw, messages: chain_or_seq(public_rows), owned_regular_ids: [], visible_only: visible_only)
              end
            end
          end

          def prepare_replacement(snapshot:, messages:, **)
            lease = snapshot_lease(snapshot)
            validate_snapshot!(snapshot, lease)
            rows = messages.map { |message| validate_stored_row(message:) }
            seen_ids = {}
            rows = rows.map do |row|
              raise InvalidHistoryTokenError.new(reason: :foreign_row) if row[:id] && seen_ids[row[:id]]
              raise InvalidHistoryTokenError.new(reason: :foreign_row) if row[:id] && !snapshot_owned_ids(snapshot).include?(row[:id])

              seen_ids[row[:id]] = true if row[:id]
              row.merge(id: row[:id] || SecureRandom.uuid, created_at: row[:created_at] || Time.now)
            end
            PreparedReplacement.new(lease:, revision: snapshot_revision(snapshot), rows: detached(rows, immutable: true))
          end

          def commit_replacement(snapshot:, replacement:, **)
            commit_projection(snapshot:, replacement:, intent: nil)
          end

          def pending_archive(snapshot:, **)
            lease = snapshot_lease(snapshot)
            validate_snapshot!(snapshot, lease)
            pending_archive_for(lease.record)
          end

          def begin_archive(snapshot:, plan:, **)
            lease = snapshot_lease(snapshot)
            validate_snapshot!(snapshot, lease)
            retained_rows = (plan[:retained_messages] || []).map { |row| validate_stored_row(message: row) }
            owned_ids = snapshot_owned_ids(snapshot).to_set
            seen_ids = {}
            retained_rows = retained_rows.map do |row|
              raise InvalidHistoryTokenError.new(reason: :foreign_row) if row[:id] && (!owned_ids.include?(row[:id]) || seen_ids[row[:id]])

              seen_ids[row[:id]] = true if row[:id]
              row.merge(id: row[:id] || SecureRandom.uuid, created_at: row[:created_at] || Time.now)
            end
            intent = nil
            lease.record[:write_monitor].synchronize do
              existing = lease.record[:pending_archive]
              if existing
                raise PendingArchiveError.new(conversation_id: lease.record[:conversation_id],
                                              intent_id:       existing.operation_id)
              end

              intent = ArchiveIntent.new(
                generation: lease.record[:generation], operation_id: SecureRandom.uuid, status: :pending,
                backend: plan[:backend], payload: detached(plan[:payload], immutable: true),
                owned_regular_ids: snapshot_owned_ids(snapshot).freeze,
                prepared_retained_rows: detached(retained_rows, immutable: true),
                dropped_message_ids: detached((plan[:dropped_messages] || []).map { |row| row[:id] }, immutable: true),
                accounting: detached(plan[:accounting] || {}, immutable: true)
              )
              lease.record[:pending_archive] = intent
            end
            intent
          end

          def attempt_archive(snapshot:, intent_id:, **)
            lease = snapshot_lease(snapshot)
            validate_snapshot!(snapshot, lease)
            intent = pending_archive_for(lease.record)
            raise InvalidHistoryTokenError.new(reason: :expired) unless intent && intent.operation_id == intent_id
            return true if intent.status == :confirmed

            confirmed_intent = intent.confirmed
            confirmed = false
            ::Thread.handle_interrupt(::Exception => :never) do
              result = ::Thread.handle_interrupt(::Exception => :on_blocking) do
                yield(payload: intent.payload, backend: intent.backend)
              end
              confirmed = result == true
              publish_archive_confirmation(record: lease.record, intent: confirmed_intent) if confirmed
            end
            confirmed
          end

          def commit_archive(snapshot:, intent_id:, **)
            lease = snapshot_lease(snapshot)
            validate_snapshot!(snapshot, lease)
            intent = pending_archive_for(lease.record)
            raise InvalidHistoryTokenError.new(reason: :expired) unless intent && intent.operation_id == intent_id
            raise InvariantError.new(message: 'Archive is not confirmed') unless intent.status == :confirmed

            replacement = PreparedReplacement.new(lease:, revision: snapshot_revision(snapshot),
                                                  rows: intent.prepared_retained_rows)
            commit_projection(snapshot:, replacement:, intent:)
          end

          def in_memory?(conversation_id)
            conversation_exists?(conversation_id)
          end

          private

          def registry
            @registry ||= Monitor.new
          end

          def registry_cv
            @registry_cv ||= registry.new_cond
          end

          def conversations
            @conversations ||= {}
          end

          def new_record(conversation_id:, metadata:)
            {
              conversation_id:, metadata: detached(metadata, immutable: true), messages: [].freeze, turn_contexts: {}.freeze,
              replay_state: ReplayState.new, generation: SecureRandom.uuid.freeze, revision: 0,
              write_monitor: Monitor.new, replay_mutex: Mutex.new, maintenance_mutex: Mutex.new, pending_archive: nil,
              pins: 0, pin_owners: Hash.new(0), lru_tick: next_tick, sticky_state: nil
            }
          end

          # The curator revisits older turns on each pass. Its encoded payload
          # contains the source hash and exact summary. Compare only with the
          # latest projection, so a changed policy can also change back.
          def changed_curation_rows(stored:, rows:)
            marker = rows.last
            return rows unless marker && marker[:role] == Legion::LLM::Inference::Conversation::CURATED_ROLE && marker[:curation_marker]

            pending = rows.filter_map { |row| row[:source_id] }.to_set
            latest = {}
            previous_marker = nil
            stored.reverse_each do |row|
              next unless row[:role] == Legion::LLM::Inference::Conversation::CURATED_ROLE

              previous_marker ||= row[:content] if row[:curation_marker]
              id = row[:source_id]
              latest[id] = row[:content] if pending.delete?(id)
              break if pending.empty? && previous_marker
            end

            changed = rows.reject do |row|
              row[:role] == Legion::LLM::Inference::Conversation::CURATED_ROLE && row[:source_id] && latest[row[:source_id]] == row[:content]
            end
            return [] if changed.one? && changed.first.equal?(marker) && previous_marker == marker[:content]

            changed
          end

          def tombstoned_rows?(record:, item_ids:, snapshot: nil, **)
            requested = item_ids.to_set
            record[:write_monitor].synchronize do
              next true if snapshot && (record[:deleted] || !record[:replay_state].equal?(snapshot))

              record[:messages].any? { |row| row[:__deleted__] && requested.include?(row[:id]) }
            end
          end

          def lookup_record(conversation_id)
            registry.synchronize { conversations[conversation_id] }
          end

          def with_record(conversation_id, create:)
            lease = Thread.current.thread_variable_get(:legion_llm_history_lease)
            return yield(lease.record) if lease&.active && lease.record[:conversation_id] == conversation_id

            record = nil
            ::Thread.handle_interrupt(::Exception => :never) do
              record = acquire_record(conversation_id, create:)
              return nil unless record

              ::Thread.handle_interrupt(::Exception => :immediate) { yield(record) }
            ensure
              unpin_record(record) if record
            end
          end

          def acquire_record(conversation_id, create:)
            registry.synchronize do
              record = conversations[conversation_id]
              return if record && record[:deleted]

              if !record && create
                record = new_record(conversation_id:, metadata: {})
                conversations[conversation_id] = record
              end
              if record
                pin_record(record)
                evict_if_needed
              end
              record
            end
          end

          def with_maintenance(conversation_id, create:, wait: true)
            if Thread.current.thread_variable_get(:legion_llm_history_lease)&.active
              return nil unless wait
              return nil unless create || conversation_exists?(conversation_id)

              raise ReentrantHistoryOperationError.new(operation: :maintenance)
            end

            record = nil
            lease = nil
            locked = false
            ::Thread.handle_interrupt(::Exception => :never) do
              record = acquire_record(conversation_id, create:)
              return nil unless record
              raise ReentrantHistoryOperationError.new(operation: :maintenance) if record[:maintenance_owner] == Thread.current

              if wait
                ::Thread.handle_interrupt(::Exception => :on_blocking) { record[:maintenance_mutex].lock }
                locked = true
              else
                locked = record[:maintenance_mutex].try_lock
                next unless locked
              end
              record[:maintenance_owner] = Thread.current
              lease = HistoryLease.new(record:)
              Thread.current.thread_variable_set(:legion_llm_history_lease, lease)
              ::Thread.handle_interrupt(::Exception => :immediate) { yield(record, lease) }
            ensure
              begin
                if lease&.snapshot
                  intent = pending_archive_for(record)
                  commit_archive(snapshot: lease.snapshot, intent_id: intent.operation_id) if intent&.status == :confirmed
                end
              ensure
                if lease
                  lease.active = false
                  Thread.current.thread_variable_set(:legion_llm_history_lease, nil)
                end
                if locked
                  record[:maintenance_owner] = nil
                  record[:maintenance_mutex].unlock
                end
                unpin_record(record) if record
              end
            end
          end

          def bind_rendered_reply(record:, prompt_id:, message_id:, digest:, answer_digest:, response_digest:, displayed_signature:, progress_signature:, **)
            record[:write_monitor].synchronize do
              latest = record[:messages].reverse_each.find { |row| !internal_role?(row[:role]) }
              next unless latest && latest[:id] == message_id && latest[:role].to_s == 'assistant'
              next if latest[:__deleted__] || record[:deleted]

              prompt = record[:messages].reverse_each.find { |row| row[:id] == prompt_id }
              next unless prompt && prompt[:role].to_s == 'user' && !prompt[:__deleted__]

              state = record[:replay_state]
              state = state.with_rendered_reply(message_id: message_id, digest: digest) if digest
              if answer_digest && latest[:content].is_a?(String)
                state = state.with_rendered_reply(message_id: message_id, digest: answer_digest, response_digest: response_digest,
                                                  delivered_prompt_id: prompt_id, answer_bytes: latest[:content].bytesize,
                                                  displayed_signature: displayed_signature, progress_signature: progress_signature)
              end
              record[:replay_state] = state
            end
          end

          def mutate_record(conversation_id, maintenance: false)
            if maintenance
              with_maintenance(conversation_id, create: false) do |record|
                record[:write_monitor].synchronize { yield(record) } if record
              end
            else
              with_record(conversation_id, create: false) do |record|
                record[:write_monitor].synchronize { yield(record) } if record
              end
            end
          end

          def pin_record(record)
            return unless record

            record[:pins] += 1
            record[:pin_owners][Thread.current] += 1
          end

          def unpin_record(record)
            registry.synchronize do
              record[:pins] -= 1
              record[:pin_owners][Thread.current] -= 1
              record[:pin_owners].delete(Thread.current) if record[:pin_owners][Thread.current].zero?
              record[:lru_tick] = next_tick
              evict_if_needed
              registry_cv.broadcast
            end
          end

          def pinned_by_current_thread?(record)
            record[:pin_owners][Thread.current].positive?
          end

          def evict_if_needed
            limit = Legion::Settings[:llm][:conversation][:max_conversations]
            while conversations.size > limit
              candidate = conversations.reject { |_, value| value[:pins].positive? }.min_by { |_, value| value[:lru_tick] }
              break unless candidate

              conversations.delete(candidate.first)
            end
          end

          def next_tick
            @lru_counter = (@lru_counter || 0) + 1
          end

          def all_raw_messages(conversation_id)
            raw_messages(conversation_id) || []
          end

          def detached(value, immutable: false)
            HistoryValues.copy(value:, immutable:)
          end

          def build_row(role:, content:, parent_id:, sidechain:, message_group_id:, agent_id:, metadata:)
            reserved = %i[id seq role content parent_id sidechain message_group_id agent_id created_at]
            extras = metadata.reject { |key, _| reserved.include?(key.to_sym) }
            detached(
              { **extras, id: SecureRandom.uuid, role:, content:,
                parent_id:, sidechain:, message_group_id:, agent_id:, created_at: Time.now },
              immutable: true
            )
          end

          def next_seq(record)
            last = record[:messages].map { |message| message[:seq] }.compact.max
            (last || 0) + 1
          end

          def assign_rows(record:, rows:, start_seq: nil)
            sequence = start_seq || next_seq(record)
            rows.each_with_index.map do |row, index|
              detached(row.merge(id: row[:id] || SecureRandom.uuid, seq: sequence + index,
                                 created_at: row[:created_at] || Time.now), immutable: true)
            end
          end

          def validate_stored_row(message:)
            raise ArgumentError, 'Conversation message must be a Hash' unless message.is_a?(Hash)

            detached(message)
          end

          def records_for_read(record:, visible_only:, **)
            rows = record[:messages]
            visible_only ? record[:replay_state].visible_attempts(rows: rows) : rows
          end

          def scoped_submission(conversation_id:, submission:, input:, **)
            return unless conversation_id.is_a?(HistoryKey) && input.last&.role == :user

            submission if submission.is_a?(String) && submission.match?(/\A[0-9a-f]{64}\z/)
          end

          # A user message preceded only by system instructions can be a
          # distinct occurrence. Repeating a complete conversation instead
          # regenerates its last answer, even with a fresh transport ID.
          def replay_matches(state:, input:, signatures:, history_mode:, submission:, **)
            return [] unless history_mode == :replay

            matches = state.align(signatures: signatures, messages: input)
            return matches unless submission && matches.last&.first == input.length - 1
            return matches unless input[...-1].all? { |row| row.role == :system }

            prior = state.entries.fetch(matches.last.last)[:submission]
            matches.pop if prior && prior != submission
            matches
          end

          # Generation precedes the Rack write. Keep the association
          # even if the result never reaches the client. An older,
          # re-sent prompt retains its original submission.
          def bind_submission!(submission:, state:, answer:, previous_delivery:, matches_by_input:, input_bindings:, generated_bindings:, **)
            prompt = input_bindings.last
            fresh = !matches_by_input.key?(input_bindings.length - 1)
            prompt[:submission] = submission if fresh
            generated_bindings.each { |item| item[:submission] = submission }
            return unless answer

            prior = state.submitted_prompt(submission: submission, signature: prompt[:signature])
            return unless previous_delivery == true || prior&.dig(:delivered_answer_id)

            # Keep the submitted question on a cold journal. Only a confirmed
            # write can publish the replacement answer and its generated rows.
            id = answer.fetch(:id)
            prompt[:replacement_id] = id if prior && fresh
            generated_bindings.each { |binding| binding[:replacement_id] = id }
          end

          def canonical_storage_row(message:, conversation_id:, task_id:)
            conversation_id = conversation_id.public_id if conversation_id.is_a?(HistoryKey)
            row = { role: message.role, content: message.text, conversation_id:, task_id: }
            row[:tool_calls] = detached(message.tool_calls) if message.tool_calls
            row[:tool_call_id] = message.tool_call_id if message.tool_call_id
            row[:name] = message.name if message.name
            detached(row, immutable: true)
          end

          def canonical_assistant_row(message)
            return nil unless message&.text && !message.text.empty?

            row = {
              id: SecureRandom.uuid, role: :assistant, content: message.text, provider: message.provider,
              model: message.model, input_tokens: message.input_tokens, output_tokens: message.output_tokens
            }
            row[:tool_calls] = message.tool_calls.map(&:to_h) if message.tool_calls && !message.tool_calls.empty?
            detached(row.compact, immutable: true)
          end

          def validate_canonical_messages(messages, klass)
            raise ArgumentError, 'Canonical messages must be an Array' unless messages.is_a?(Array)

            messages.each { |message| validate_canonical_message(message, klass) }
          end

          def validate_canonical_message(message, klass)
            raise ArgumentError, "Expected #{klass}" unless message.is_a?(klass)
          end

          def snapshot_lease(snapshot)
            raise InvalidHistoryTokenError.new(reason: :foreign) unless snapshot.is_a?(Snapshot)

            snapshot.send(:lease)
          end

          def snapshot_revision(snapshot)
            snapshot.send(:revision)
          end

          def pending_archive_for(record)
            return record[:pending_archive] if record[:maintenance_owner] == Thread.current

            record[:maintenance_mutex].synchronize { record[:pending_archive] }
          end

          def publish_archive_confirmation(record:, intent:)
            record[:pending_archive] = intent
          end

          def snapshot_owned_ids(snapshot)
            snapshot.send(:owned_regular_ids)
          end

          def validate_snapshot!(snapshot, lease)
            raise InvalidHistoryTokenError.new(reason: :foreign) unless lease && lease.thread.equal?(Thread.current)
            raise InvalidHistoryTokenError.new(reason: :expired) unless lease.active
            raise InvalidHistoryTokenError.new(reason: :generation_mismatch) unless lease.record[:generation] == snapshot.generation
            raise InvalidHistoryTokenError.new(reason: :consumed) unless lease.snapshot.equal?(snapshot)
            raise InvalidHistoryTokenError.new(reason: :ownership_changed) unless lease.revision == snapshot_revision(snapshot)
          end

          def commit_projection(snapshot:, replacement:, intent:)
            lease = snapshot_lease(snapshot)
            validate_snapshot!(snapshot, lease)
            raise InvalidHistoryTokenError.new(reason: :foreign) unless replacement.is_a?(PreparedReplacement) && replacement.send(:lease).equal?(lease)
            raise InvalidHistoryTokenError.new(reason: :ownership_changed) unless replacement.send(:revision) == snapshot_revision(snapshot)
            raise InvalidHistoryTokenError.new(reason: :generation_mismatch) if intent && intent.generation != snapshot.generation

            rows = replacement.send(:rows)
            record = lease.record
            record[:write_monitor].synchronize do
              internals, current_regular = record[:messages].partition { |message| internal_role?(message[:role]) }
              if intent&.projection_superseded
                dropped = intent.dropped_message_ids.to_set
                retained = current_regular.reject { |row| dropped.include?(row[:id]) }
                result_rows = assign_rows(record:, rows: retained + internals, start_seq: 1).freeze
                entry_ids = snapshot.messages.to_set { |row| row[:id] }
                submitted = result_rows.take(retained.length).select { |row| entry_ids.include?(row[:id]) }
                follow_on_rows = submitted
              else
                owned = (intent ? intent.owned_regular_ids : snapshot.owned_regular_ids).to_set
                current_by_id = current_regular.to_h { |message| [message[:id], message] }
                concurrent = current_regular.reject { |message| owned.include?(message[:id]) }
                retained = rows.map do |row|
                  current = current_by_id[row[:id]]
                  current ? row.merge(parent_id: current[:parent_id], __deleted__: current[:__deleted__]) : row
                end
                result_rows = assign_rows(record:, rows: retained + concurrent + internals, start_seq: 1).freeze
                submitted = result_rows.take(retained.length)
                follow_on_rows = submitted
                if intent
                  published_by_id = result_rows.to_h { |row| [row[:id], row] }
                  entry_tail = snapshot.messages.reject { |row| owned.include?(row[:id]) }
                  follow_on_rows += entry_tail.map { |row| published_by_id.fetch(row[:id]) }
                end
              end
              pending = record[:pending_archive]&.supersede_projection unless intent
              original_internals = snapshot.raw_messages.select { |row| internal_role?(row[:role]) }
              revision = lease.revision + 1
              follow_on = Snapshot.new(
                lease:, revision:, raw_messages: follow_on_rows + original_internals,
                messages: follow_on_rows, owned_regular_ids: submitted.map { |row| row[:id] }, visible_only: snapshot.visible_only
              )
              contexts = retained_turn_contexts(contexts: record[:turn_contexts], source: current_regular, retained: result_rows)
              ::Thread.handle_interrupt(::Exception => :never) do
                record[:turn_contexts] = contexts
                record[:messages] = result_rows
                record[:revision] = revision
                record[:pending_archive] = pending
                lease.revision = revision
                lease.snapshot = follow_on
              end
              follow_on
            end
          end

          def internal_role?(role)
            [METADATA_ROLE, CURATED_ROLE].include?(role)
          end

          def reconstruct_chain(msgs)
            return msgs.sort_by { |m| m[:seq] } if msgs.empty?
            return msgs.sort_by { |m| m[:seq] } unless msgs.any? { |m| m[:parent_id] }

            walk_parent_chain(msgs)
          end

          def walk_parent_chain(msgs)
            by_id    = msgs.to_h { |m| [m[:id], m] }
            by_group = msgs.group_by { |m| m[:message_group_id] }

            deepest_leaf = select_deepest_leaf(msgs, by_id)
            return msgs.sort_by { |m| m[:seq] } unless deepest_leaf

            chain_ids       = collect_chain_ids(deepest_leaf, by_id)
            all_ids_ordered = insert_group_siblings(chain_ids, by_id, by_group)
            build_ordered_result(all_ids_ordered, msgs, by_id)
          end

          def select_deepest_leaf(msgs, by_id)
            parent_ids    = msgs.map { |m| m[:parent_id] }.compact.to_set
            leaf_msgs     = msgs.reject { |m| parent_ids.include?(m[:id]) }
            rooted_leaves = leaf_msgs.select { |leaf| chain_reaches_root?(leaf, by_id) }
            candidates    = rooted_leaves.empty? ? leaf_msgs : rooted_leaves
            candidates.max_by { |m| m[:seq] }
          end

          def collect_chain_ids(leaf, by_id)
            chain_ids = []
            current   = leaf
            while current
              chain_ids.unshift(current[:id])
              break if current[:parent_id].nil?

              current = by_id[current[:parent_id]]
            end
            chain_ids
          end

          def insert_group_siblings(chain_ids, by_id, by_group)
            chain_id_set = chain_ids.to_set
            recovered    = collect_group_siblings(chain_ids, chain_id_set, by_id, by_group)
            all_ids      = chain_ids.dup
            recovered.each { |sibling| splice_sibling(all_ids, sibling, by_id) }
            all_ids
          end

          def collect_group_siblings(chain_ids, chain_id_set, by_id, by_group)
            recovered = []
            chain_ids.each do |cid|
              msg = by_id[cid]
              next unless msg[:message_group_id]

              (by_group[msg[:message_group_id]] || []).each do |sibling|
                recovered << sibling unless chain_id_set.include?(sibling[:id])
              end
            end
            recovered
          end

          def splice_sibling(all_ids, sibling, by_id)
            return if all_ids.include?(sibling[:id])

            anchor = all_ids.find { |cid| by_id[cid]&.dig(:message_group_id) == sibling[:message_group_id] }
            if anchor
              all_ids.insert(all_ids.index(anchor) + 1, sibling[:id])
            else
              all_ids << sibling[:id]
            end
          end

          def build_ordered_result(all_ids_ordered, msgs, by_id)
            resolved_ids = all_ids_ordered.to_set
            orphans      = msgs.reject { |m| resolved_ids.include?(m[:id]) }.sort_by { |m| m[:seq] }
            all_ids_ordered.filter_map { |cid| by_id[cid] } + orphans
          end

          def chain_reaches_root?(msg, by_id)
            visited = {}
            current = msg
            while current
              return false if visited[current[:id]]

              visited[current[:id]] = true
              return true if current[:parent_id].nil?
              return false unless by_id.key?(current[:parent_id])

              current = by_id[current[:parent_id]]
            end
            true
          end

          def chain_or_seq(msgs)
            return msgs.sort_by { |m| m[:seq] } unless msgs.any? { |m| m[:parent_id] }

            reconstruct_chain(msgs)
          end
        end
      end
    end
  end
end
