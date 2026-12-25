# frozen_string_literal: true

require 'digest'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/extensions/llm/canonical'

module Legion
  module LLM
    module Inference
      module Conversation
        class ReplayState
          include Legion::Logging::Helper

          attr_reader :entries, :latest_pair, :client_handoff, :delivered_answer

          class << self
            def signature(message:, **)
              raise ArgumentError, 'replay requires a Canonical::Message' unless message.is_a?(Legion::Extensions::Llm::Canonical::Message)

              signature_fields(role: message.role, content: message.content, name: message.name,
                               tool_call_id: message.tool_call_id, tool_calls: message.tool_calls)
            end

            def rendered_signature(message:, **)
              return unless message.role == :assistant && !message.name && !message.tool_call_id && Array(message.tool_calls).empty?

              text = content_projection(content: message.content)
              "wire:#{Digest::SHA256.hexdigest(text)}" if text.is_a?(String)
            end

            # A status transcript cannot stand in for a plain answer.
            def progress_signature(items:, **)
              "progress:#{Digest::SHA256.hexdigest(Legion::JSON.dump(items))}".freeze
            end

            def legacy_signature(attributes:, **)
              raise ArgumentError, 'legacy message attributes must be a Hash' unless attributes.is_a?(Hash)

              role = attributes[:role]
              content = attributes[:content]
              calls = attributes[:tool_calls]
              return nil unless Legion::Extensions::Llm::Canonical::Message::ROLES.any? { |value| role == value || role == value.to_s }
              return nil unless canonical_content?(content: content)
              return nil unless legacy_value?(value: content_projection(content: content), ancestors: {}.compare_by_identity)
              return nil unless calls.nil? || (calls.is_a?(Array) && calls.all? { |call| legacy_tool_call?(call: call) })
              return nil unless [attributes[:name], attributes[:tool_call_id]].all? { |value| value.nil? || value.is_a?(String) }

              signature_fields(role: role, content: content, name: attributes[:name],
                               tool_call_id: attributes[:tool_call_id], tool_calls: calls)
            end

            private

            def canonical_content?(content:)
              content.nil? || content.is_a?(String) || content.is_a?(Legion::Extensions::Llm::Canonical::ContentBlock) ||
                (content.is_a?(Array) && content.all?(Legion::Extensions::Llm::Canonical::ContentBlock))
            end

            def signature_fields(role:, content:, name:, tool_call_id:, tool_calls:)
              raise ArgumentError, 'invalid canonical role' unless Legion::Extensions::Llm::Canonical::Message::ROLES.any? { |value| role == value || role == value.to_s }
              raise ArgumentError, 'canonical name and tool_call_id must be Strings or nil' unless [name, tool_call_id].all? { |value| value.nil? || value.is_a?(String) }
              raise ArgumentError, 'canonical tool_calls must be an Array or nil' unless tool_calls.nil? || tool_calls.is_a?(Array)

              calls = (tool_calls || []).map { |call| tool_call_projection(call: call) }
              fields = { role: role.to_s, content: content_projection(content: content), name: name,
                         tool_call_id: tool_call_id, tool_calls: calls }
              Digest::SHA256.hexdigest(Legion::JSON.dump(normalize(value: fields, ancestors: {}.compare_by_identity))).freeze
            end

            def legacy_tool_call?(call:)
              return false unless call.is_a?(Legion::Extensions::Llm::Canonical::ToolCall)

              call.id.is_a?(String) && call.name.is_a?(String) && call.arguments.is_a?(Hash) &&
                legacy_value?(value: call.arguments, ancestors: {}.compare_by_identity)
            end

            def tool_call_projection(call:)
              unless call.is_a?(Legion::Extensions::Llm::Canonical::ToolCall) && call.id.is_a?(String) &&
                     call.name.is_a?(String) && call.arguments.is_a?(Hash)
                raise ArgumentError, 'invalid canonical tool call'
              end

              { id: call.id, name: call.name, arguments: call.arguments }
            end

            def content_projection(content:)
              raise ArgumentError, 'invalid canonical content' unless canonical_content?(content: content)
              return content if content.nil? || content.is_a?(String)

              blocks = content.is_a?(Array) ? content : [content]
              projections = blocks.map do |block|
                block.members.each_with_object({}) do |member, fields|
                  next if member == :cache_control

                  value = block.public_send(member)
                  next if value.nil? || (member == :metadata && value == {})

                  fields[member] = value
                end
              end
              if projections.all? { |fields| fields[:type] == :text && fields[:text].is_a?(String) && (fields.keys - %i[type text]).empty? }
                projections.map { |fields| fields[:text] }.join
              else
                projections
              end
            end

            def legacy_value?(value:, ancestors:)
              case value
              when Hash
                return false if ancestors.key?(value)

                ancestors[value] = true
                begin
                  keys = value.keys
                  valid_keys = keys.all? { |key| key.is_a?(String) || key.is_a?(Symbol) }
                  normalized_keys = keys.map(&:to_s)
                  valid_keys && normalized_keys.uniq.size == normalized_keys.size &&
                    value.all? { |key, item| legacy_value?(value: key.to_s, ancestors:) && legacy_value?(value: item, ancestors:) }
                ensure
                  ancestors.delete(value)
                end
              when Array
                return false if ancestors.key?(value)

                ancestors[value] = true
                begin
                  value.all? { |item| legacy_value?(value: item, ancestors:) }
                ensure
                  ancestors.delete(value)
                end
              when String, Integer, TrueClass, FalseClass, NilClass, Symbol
                true
              when Float
                value.finite?
              else
                false
              end
            end

            def normalize(value:, ancestors:)
              case value
              when Hash, Array
                raise ArgumentError, 'cyclic canonical data' if ancestors.key?(value)

                ancestors[value] = true
                begin
                  value.is_a?(Hash) ? normalize_hash(value: value, ancestors: ancestors) : value.map { |item| normalize(value: item, ancestors: ancestors) }
                ensure
                  ancestors.delete(value)
                end
              when String, Integer, TrueClass, FalseClass, NilClass
                value
              when Symbol
                value.to_s
              when Float
                raise ArgumentError, 'nonfinite canonical number' unless value.finite?

                value
              else
                raise ArgumentError, "unsupported canonical value: #{value.class}"
              end
            end

            def normalize_hash(value:, ancestors:)
              normalized = {}
              value.each do |key, item|
                raise ArgumentError, 'canonical object keys must be Strings or Symbols' unless key.is_a?(String) || key.is_a?(Symbol)

                key = key.to_s
                raise ArgumentError, "conflicting canonical key: #{key}" if normalized.key?(key)

                normalized[key] = normalize(value: item, ancestors: ancestors)
              end
              normalized.keys.sort.to_h { |key| [key, normalized.fetch(key)] }
            end
          end

          def initialize(entries: [], latest_pair_ids: nil, client_handoff: nil, **)
            raise ArgumentError, 'journal entries must be an Array' unless entries.is_a?(Array)

            @by_id = {}
            @signature_positions = {}
            @entries = entries.map do |entry|
              unless entry.is_a?(Hash) && entry[:message_id].is_a?(String) &&
                     (entry[:signature].nil? ? entry[:origin] == :opaque : entry[:signature].is_a?(String) && %i[input generated opaque].include?(entry[:origin]))
                raise ArgumentError, 'invalid replay binding'
              end
              raise ArgumentError, 'duplicate replay message ID' if @by_id.key?(entry[:message_id])

              binding = { message_id: entry[:message_id].dup.freeze, signature: entry[:signature]&.dup&.freeze, origin: entry[:origin] }
              binding[:submission] = entry[:submission].dup.freeze if entry[:submission]
              binding[:client_prompt_id] = entry[:client_prompt_id].dup.freeze if entry[:client_prompt_id]
              binding[:delivered_answer_id] = entry[:delivered_answer_id].dup.freeze if entry[:origin] == :input && entry[:delivered_answer_id]
              if entry[:origin] == :generated && entry[:delivered_prompt_id]
                %i[delivered_prompt_id response_digest server_start_id].each do |field|
                  binding[field] = entry[field].dup.freeze if entry[field]
                end
                @has_server_replies = true if binding[:server_start_id]
                if entry[:answer_bytes]
                  binding[:answer_bytes] = entry[:answer_bytes]
                  %i[displayed_signature progress_signature].each do |field|
                    binding[field] = entry[field].dup.freeze if entry[field]
                  end
                end
              end
              if entry[:rendered_signature] && entry[:origin] == :generated
                binding[:rendered_signature] = entry[:rendered_signature].dup.freeze
                @has_rendered_replies = true
              end
              position = @by_id.size
              if entry[:replacement_id]
                binding[:replacement_id] = entry[:replacement_id].dup.freeze
                @has_replacements = true
              else
                (@signature_positions[binding[:rendered_signature]] ||= []) << position if binding[:rendered_signature]
                (@signature_positions[binding[:signature]] ||= []) << position if binding[:signature]
              end
              @by_id[binding[:message_id]] = position
              binding.freeze
            end.freeze
            @latest_pair = latest_pair_ids&.map { |id| @entries.fetch(@by_id.fetch(id)) }&.freeze
            @client_handoff = client_handoff
            @by_id.freeze
            @signature_positions.each_value(&:freeze)
            @signature_positions.freeze
            freeze
          end

          def binding_for(message_id:, **)
            index = position_for(message_id: message_id)
            entries[index] if index
          end

          def position_for(message_id:, **) = @by_id[message_id]

          # Keep pending replacement rows in the raw journal until
          # the renderer confirms the exact answer for this owner.
          def visible_attempts(rows:, **)
            return rows unless @has_replacements

            rows.reject { |row| binding_for(message_id: row[:id])&.key?(:replacement_id) }
          end

          def submitted_prompt(submission:, signature:, **)
            @signature_positions[signature]&.reverse_each do |position|
              prompt = entries[position]
              return prompt if prompt[:origin] == :input && prompt[:submission] == submission
            end
            nil
          end

          # Regeneration can put an older answer after its replacement.
          # Only a confirmed write updates the prompt's active answer ID.
          def active_answer(entry:, **)
            prompt = binding_for(message_id: entry[:delivered_prompt_id])
            return unless prompt && prompt[:delivered_answer_id]

            answer = binding_for(message_id: prompt[:delivered_answer_id])
            answer if answer && answer[:delivered_prompt_id] == prompt[:message_id]
          end

          # A trimmed replay can align a repeated question to its first
          # occurrence. Only the delivered answer identifies the right one.
          def replayed_prompts(messages:, delta: nil, **)
            return {} if delta && !delta_parent?(delta: delta)

            signatures = messages.map { |message| self.class.signature(message: message) }
            positions = delivered_suffix_positions(signatures: signatures, retry_submission: delta[:retry_submission]) if delta && !delta[:stored]
            pairs = confirmed_exchanges(messages: messages, signatures: signatures, reply_positions: positions)
            pairs.each_with_object({}) do |(id, (index, reply_index)), result|
              answer = binding_for(message_id: binding_for(message_id: id)[:delivered_answer_id])
              result[id] = index if matching_server_turn?(messages: messages, answer: answer, reply_index: reply_index, signatures: signatures)
            end
          end

          # Only an authenticated retry may look behind the attempts for
          # its own submission. A failed write has no confirmed binding.
          # Retain only a digest of the wire ID on the confirmed binding.
          def delta_parent?(delta:, **)
            submission = delta[:retry_submission]
            parent = delivered_answer
            if submission && latest_pair&.last&.dig(:submission) == submission
              parent = entries.reverse_each.find do |entry|
                entry[:delivered_prompt_id] && entry[:submission] != submission && active_answer(entry: entry).equal?(entry)
              end
            elsif submission && entries.any? { |entry| entry[:submission] == submission }
              return false
            end
            return false unless parent

            !delta[:parent_digest] || parent[:response_digest] == delta[:parent_digest]
          end
          private :delta_parent?

          # An incremental client can echo the whole thread repeatedly.
          # Input copies in the journal are not generated answers. Match
          # plain pairs backwards against consecutive confirmed deliveries,
          # then apply the same ambiguity and tool checks as a full replay.
          def delivered_suffix_positions(signatures:, retry_submission:, **)
            index = signatures.length
            return {} if index.odd?

            positions = {}
            entries.reverse_each do |answer|
              break if index.zero?
              next unless answer[:delivered_prompt_id] && active_answer(entry: answer).equal?(answer)
              next if retry_submission && answer[:submission] == retry_submission

              prompt = binding_for(message_id: answer[:delivered_prompt_id])
              return {} unless prompt[:signature] == signatures[index - 2] && answer[:signature] == signatures[index - 1]

              positions[index - 1] = position_for(message_id: answer[:message_id])
              index -= 2
            end
            index.zero? ? positions : {}
          end
          private :delivered_suffix_positions

          def confirmed_exchanges(messages:, signatures:, reply_positions: nil, **)
            aligned = reply_positions || align(signatures: signatures, messages: messages).to_h
            answers = {}
            prompt = nil
            messages.each_with_index do |message, index|
              if message.role == :user
                prompt = index
              elsif prompt && message.role == :assistant && Array(message.tool_calls).empty?
                answers[prompt] = [aligned[index], index]
              end
            end

            occurrences = {}
            answers.each do |index, (position, reply_index)|
              next unless position

              answer = entries.fetch(position)
              next unless active_answer(entry: answer).equal?(answer)

              id = answer.fetch(:delivered_prompt_id)
              signature = signatures.fetch(index)
              next unless binding_for(message_id: id)[:signature] == signature

              (occurrences[[signature, answer[:signature]]] ||= {})[id] = [index, reply_index]
            end

            # One copy of an identical pair cannot establish which of
            # several distinct turns contributed the accompanying guidance.
            counts = {}
            occurrences.each_with_object({}) do |((question, answer), matched), result|
              positions = @signature_positions.fetch(question)
              if positions.size > 1
                counts[question] ||= positions.filter_map do |index|
                  binding_for(message_id: entries[index][:delivered_answer_id])&.fetch(:signature)
                end.tally
                next unless counts[question][answer] == matched.size
              end
              result.merge!(matched)
            end
          end
          private :confirmed_exchanges

          # A generated tool exchange belongs to its exact original prompt.
          # Checking just the result and final answer misses changes to the
          # question, action name or arguments. Client handoffs have their
          # own pending-result checks and are not generated server rounds.
          def matching_server_turn?(messages:, answer:, reply_index:, signatures: nil, **)
            return true unless answer[:server_start_id]

            bindings = delivered_exchange(answer: answer)
            return false unless bindings && reply_index.positive?

            # A verified text-only rendering can omit the typed tool rows.
            width = messages[reply_index - 1].role == :user ? 1 : bindings.length - 1
            return false if reply_index < width

            width.times.all? do |offset|
              index = reply_index - width + offset
              digest = signatures ? signatures[index] : self.class.signature(message: messages[index])
              bindings[offset][:signature] == digest
            end
          end

          # Regeneration can insert another attempt after the same prompt.
          # Restore only the generated rows that belonged to this delivery.
          def delivered_exchange(answer:, **)
            prompt = @by_id[answer[:delivered_prompt_id]]
            first = @by_id[answer[:server_start_id]]
            last = @by_id[answer[:message_id]]
            return unless prompt && first && last && prompt < first && first < last
            return unless ((prompt + 1)..last).all? { |slot| @entries[slot][:origin] == :generated }

            [@entries[prompt], *@entries[first..last]]
          end
          private :delivered_exchange

          # Restore confirmed runs only when the original prompt, answer and
          # every generated row still exist in the visible scoped history.
          # A rendered Chat transcript can cover many rows in a single string.
          # A native stream can return only its exact terminal answer.
          def restored_tool_messages(messages:, history:, accepted_progress: nil, **)
            return messages unless @has_server_replies && messages.size >= 3

            indexed = nil
            restored = nil
            signatures = messages.map { |message| self.class.signature(message: message) }
            pairs = confirmed_exchanges(messages: messages, signatures: signatures)
            pairs.sort_by { |_, range| range.first }.reverse_each do |id, (index, reply_index)|
              prompt = binding_for(message_id: id)
              answer = binding_for(message_id: prompt[:delivered_answer_id])
              bindings = delivered_exchange(answer: answer)
              next unless bindings

              indexed ||= history.to_h { |row| [row[:id], row] }
              supplied = reply_index > index + 1 || (answer[:rendered_signature] && self.class.rendered_signature(message: messages[reply_index]) == answer[:rendered_signature])
              rows = visible_exchange(bindings: bindings, indexed: indexed, supplied: supplied)
              next unless rows&.any? { |row| row[:role] == :tool }

              unless matching_server_turn?(messages: messages, answer: answer, reply_index: reply_index, signatures: signatures)
                submitted = signatures[(index + 1)...reply_index]
                progress = nil
                if answer[:progress_signature]
                  progress = verified_progress(messages: messages[(index + 1)...reply_index], signature: answer[:progress_signature])
                  submitted = submitted.each_with_index.filter_map { |sig, slot| sig unless progress.key?(slot) } if progress
                end
                next unless itemized_tool_replay?(actions: rows[1...-1], submitted: submitted, progress: progress)

                progress&.each_value { |_, item_id, _| accepted_progress&.add(item_id) }
              end

              restored ||= messages.dup
              if block_given?
                rows.each_with_index do |row, offset|
                  yield(bindings[offset][:signature], row[:id]) if row[:role] == :tool
                end
              end
              restored[index + 1, reply_index - index] = rows.drop(1).map do |row|
                Legion::Extensions::Llm::Canonical::Message.build(**row.slice(:role, :content, :tool_calls, :tool_call_id, :name))
              end
            end
            restored || messages
          end

          # Do not discard arbitrary assistant rows between a question and
          # its answer. The exact commentary must have reached this owner.
          def verified_progress(messages:, signature:, **)
            calls = 0
            positions = {}
            messages.each_with_index do |message, index|
              calls += 1 if message.role == :tool
              id = message.metadata[:progress_item_id]
              next unless id && message.role == :assistant && !message.name && !message.tool_call_id && Array(message.tool_calls).empty? && message.content.is_a?(String)

              positions[index] = [calls, id, message.text]
            end
            positions if calls.positive? && positions.any? && self.class.progress_signature(items: positions.values) == signature
          end
          private :verified_progress

          # A full caller replay can overlap a summary of the same result.
          # Verify the original bytes before replacing that supplied payload
          # with a bounded typed projection. Never revive an omitted tool.
          def visible_exchange(bindings:, indexed:, supplied:, **)
            bindings.map do |binding|
              row = indexed[binding[:message_id]]
              break if !row || row[:sidechain] || row[:agent_id] || row[:__deleted__]

              if row[:curated]
                break unless supplied && row[:role] == :tool && row[:original_content].is_a?(String)

                row = row.merge(content: row[:original_content])
              end
              break unless self.class.legacy_signature(attributes: row) == binding[:signature]

              row
            end
          end
          private :visible_exchange

          # A single assistant action can issue several calls. Both MCP
          # history and Messages represent these as one receipt per call.
          # Verify every individual action and result before regrouping.
          def itemized_tool_replay?(actions:, submitted:, progress:, **)
            return false unless progress || actions.any? { |row| Array(row[:tool_calls]).size > 1 }

            pending = []
            expected = []
            actions.each do |row|
              if row[:role] == :assistant
                return false unless pending.empty?

                # A preamble is emitted as its own commentary immediately
                # before the call. Only its exact delivered bytes can stand in.
                return false if !row[:content].to_s.empty? && !progress&.each_value&.any? { |count, _, text| count == expected.size / 2 && text == row[:content] }

                pending = Array(row[:tool_calls]).dup
              else
                call = pending.shift
                return false unless call && row[:role] == :tool && row[:tool_call_id] == call.id && row[:name] == call.name

                expected << self.class.legacy_signature(attributes: { role: :assistant, content: '', tool_calls: [call] })
                expected << self.class.legacy_signature(attributes: row)
              end
            end
            pending.empty? && submitted == expected
          end
          private :itemized_tool_replay?

          # The next ingest replaces this snapshot and expires the wire
          # reference. This link never grants GAIA adjustment credit.
          def delivered_reply?(response_id:, **)
            @response_digest && @response_digest == Digest::SHA256.hexdigest(response_id)
          end

          # HumanTurn verifies the issued action and its result IDs. Before
          # reusing any context, also verify every earlier round in this turn
          # with the same signature chain used when committing the handoff.
          def pending_results?(messages:, client_results:, **)
            return false unless client_handoff && !client_handoff.key?(:results)
            return false unless client_results.is_a?(Hash) && client_results[:prior].equal?(client_handoff)

            count = client_results[:count]
            return false unless count.is_a?(Integer) && count.positive? && count < messages.length

            action = messages[-count - 1]
            return false unless action.equal?(client_results[:action]) && action.role == :assistant

            results = messages.last(count)
            return false unless results.all? { |message| message.role == :tool }
            return false unless Array(action.tool_calls).map(&:id).tally == results.map(&:tool_call_id).tally

            digest = handoff_digest(size: messages.size, results: client_results) do |index|
              self.class.signature(message: messages.fetch(index))
            end
            !digest.nil?
          end

          # A completed tool transcript is only a retry when every canonical
          # row from the original prompt through the last result still matches.
          def replayed_client_prompt(messages:, **)
            return unless client_handoff&.key?(:results) && messages.last&.role == :tool

            first = messages.rindex { |message| message.role == :user }
            return unless first

            digest = Digest::SHA256.new
            (first...messages.size).each { |index| digest.update(self.class.signature(message: messages[index])) }
            client_handoff.fetch(:prompt_id) if digest.hexdigest == client_handoff[:results]
          end

          # Preserve the canonical message and its signature. A completed
          # server tool transcript has an additional exact wire signature.
          def with_rendered_reply(message_id:, digest:, delivered_prompt_id: nil, response_digest: nil, answer_bytes: nil, displayed_signature: nil, progress_signature: nil, **)
            binding = binding_for(message_id: message_id)
            return self unless binding && binding[:origin] == :generated && !binding[:delivered_prompt_id]
            return self unless digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/)

            if delivered_prompt_id
              # Plain text must match the canonical answer exactly. Its
              # parent link never becomes a second replay signature.
              return self unless binding[:signature] == digest && delivery_pair?(answer: binding, prompt_id: delivered_prompt_id)

              source = self
              if binding[:replacement_id]
                # Only this exact write can release the corresponding attempt.
                released = entries.map { |entry| entry[:replacement_id] == message_id ? entry.except(:replacement_id) : entry }
                source = self.class.new(entries: released, latest_pair_ids: latest_pair&.map { |entry| entry[:message_id] }, client_handoff: client_handoff)
                binding = source.binding_for(message_id: message_id)
              end
              return source.dup.bind_delivery(answer: binding, prompt_id: delivered_prompt_id, response_digest: response_digest,
                                              answer_bytes: answer_bytes, displayed_signature: displayed_signature, progress_signature: progress_signature)
            end
            return self if binding[:rendered_signature]

            replacement = binding.merge(rendered_signature: "wire:#{digest}")
            updated = entries.map { |entry| entry.equal?(binding) ? replacement : entry }
            self.class.new(entries: updated, latest_pair_ids: latest_pair&.map { |entry| entry[:message_id] }, client_handoff: client_handoff)
          end

          def align(signatures:, messages: nil, **)
            raise ArgumentError, 'incoming signatures must be an Array of Strings or nil' unless signatures.is_a?(Array) && signatures.all? { |value| value.nil? || value.is_a?(String) }
            return [] if signatures.size < 2

            signatures = rendered_signatures(messages: messages, signatures: signatures) if messages && @has_rendered_replies
            pairs = []
            prefix = 0
            while prefix < signatures.size && prefix < entries.size && matching?(signature: signatures[prefix], journal_index: prefix)
              pairs << [prefix, prefix]
              prefix += 1
            end
            return pairs if prefix == signatures.size

            suffix = rightmost_subsequence(signatures: signatures, start: prefix)
            if suffix
              pairs.concat(suffix)
            else
              align_ranges(signatures: signatures, incoming_start: prefix, incoming_end: signatures.size,
                           journal_start: prefix, journal_end: entries.size, pairs: pairs)
            end
            pairs
          end

          def merge(input_bindings:, matches:, generated_bindings:, client_calls: nil, client_results: nil, **)
            raise ArgumentError, 'merge bindings and matches must be Arrays' unless input_bindings.is_a?(Array) && matches.is_a?(Array) && generated_bindings.is_a?(Array)

            input_bindings.each { |binding| validate_binding!(binding: binding) }
            generated_bindings.each { |binding| validate_binding!(binding: binding) }

            normalized_matches = matches.map do |pair|
              raise ArgumentError, 'invalid replay match' unless pair.is_a?(Array) && pair.size == 2 && pair.all?(Integer)

              pair
            end
            handoff = next_handoff(input: input_bindings, calls: client_calls, results: client_results)
            if handoff && client_results
              # The matched prompt owns these newly returned client rows and
              # any generated answer, even before the renderer confirms it.
              prompt = handoff.fetch(:prompt_id)
              link = { client_prompt_id: prompt, submission: binding_for(message_id: prompt)&.dig(:submission) }.compact
              input_bindings = input_bindings.dup
              first = input_bindings.size - client_results.fetch(:count) - 1
              (first...input_bindings.size).each do |index|
                row = input_bindings[index]
                input_bindings[index] = row.merge(link) unless @by_id.key?(row[:message_id])
              end
              generated_bindings = generated_bindings.map { |row| row.merge(link) }
            end
            merged = []
            input_index = 0
            journal_index = 0
            normalized_matches.each do |incoming, existing|
              unless incoming >= input_index && incoming < input_bindings.size && existing >= journal_index && existing < entries.size &&
                     input_bindings[incoming] == entries[existing] && entries[existing][:signature]
                raise ArgumentError, 'unordered or inconsistent replay match'
              end

              while journal_index < existing
                merged << entries[journal_index]
                journal_index += 1
              end
              while input_index < incoming
                merged << input_bindings[input_index]
                input_index += 1
              end
              merged << entries[existing]
              input_index += 1
              journal_index += 1
            end
            if normalized_matches.empty? || input_index < input_bindings.size
              while journal_index < entries.size
                merged << entries[journal_index]
                journal_index += 1
              end
              while input_index < input_bindings.size
                merged << input_bindings[input_index]
                input_index += 1
              end
              merged.concat(generated_bindings)
            else
              merged.concat(generated_bindings)
              while journal_index < entries.size
                merged << entries[journal_index]
                journal_index += 1
              end
            end
            binding = pair_ids(input_bindings: input_bindings, generated_bindings: generated_bindings)
            self.class.new(entries: merged, latest_pair_ids: binding, client_handoff: handoff)
          end

          protected

          # Plain delivery changes neither IDs nor signatures. The duplicate
          # shares both frozen indexes and every untouched entry.
          def bind_delivery(answer:, prompt_id:, response_digest:, answer_bytes:, displayed_signature:, progress_signature:, **)
            delivered = answer.merge(delivered_prompt_id: prompt_id.dup.freeze)
            delivered[:response_digest] = response_digest.dup.freeze if response_digest
            delivered[:progress_signature] = progress_signature.dup.freeze if progress_signature
            # A narrated stream can confirm its visible suffix for dialogue
            # without admitting a new signature into replay reconciliation.
            if answer[:rendered_signature] || displayed_signature || progress_signature
              delivered[:answer_bytes] = answer_bytes
              delivered[:displayed_signature] = displayed_signature.dup.freeze if displayed_signature && !answer[:rendered_signature]
            end
            position = @by_id.fetch(prompt_id)
            unless latest_pair
              delivered[:server_start_id] = entries.fetch(position + 1).fetch(:message_id)
              @has_server_replies = true
            end
            @delivered_answer = delivered.freeze
            updated = entries.dup
            updated[position] = entries[position].merge(delivered_answer_id: answer.fetch(:message_id)).freeze
            updated[@by_id.fetch(answer.fetch(:message_id))] = delivered
            @entries = updated.freeze
            @latest_pair = [binding_for(message_id: latest_pair.first[:message_id]), delivered].freeze if latest_pair
            @response_digest = delivered[:response_digest]
            freeze
          end

          private

          def delivery_pair?(answer:, prompt_id:, **)
            if latest_pair
              parent = client_handoff&.key?(:results) ? client_handoff.fetch(:prompt_id) : latest_pair.first[:message_id]
              return latest_pair.last.equal?(answer) && parent == prompt_id
            end

            # Server tool rounds are generated within this one request.
            # Never bridge across a different input or an opaque replay row.
            start = @by_id[prompt_id]
            finish = @by_id.fetch(answer[:message_id])
            return false unless start && entries[start][:origin] == :input && finish > start + 1

            ((start + 1)...finish).all? { |index| entries[index][:origin] == :generated }
          end

          # One outstanding client handoff belongs to this exact replay
          # generation. Keep signatures only. A retry must return the same
          # results, and unrelated work ends the chain.
          def next_handoff(input:, calls:, results:, **)
            return unless (calls || results) && input.last&.fetch(:origin) == :input
            return if results && !results[:prior].equal?(client_handoff)

            unless results
              prefix = Digest::SHA256.hexdigest(input.last.fetch(:signature)).freeze
              return { prompt_id: input.last.fetch(:message_id).dup.freeze, prefix: prefix, calls: calls }.freeze
            end

            complete = handoff_digest(size: input.size, results: results) { |index| input.fetch(index).fetch(:signature) }
            return unless complete
            return client_handoff.merge(results: complete).freeze unless calls

            { prompt_id: client_handoff.fetch(:prompt_id), prefix: complete, calls: calls }.freeze
          end

          def handoff_digest(size:, results:)
            action = size - results.fetch(:count) - 1
            prompt = results[:prompt_index]
            return unless prompt.is_a?(Integer) && prompt.between?(0, action - 1)

            digest = Digest::SHA256.new
            (prompt...action).each { |index| digest.update(yield(index)) }
            return unless digest.hexdigest == client_handoff[:prefix]

            (action...size).each { |index| digest.update(yield(index)) }
            complete = digest.hexdigest.freeze
            return if client_handoff[:results] && client_handoff[:results] != complete

            complete
          end

          # A fully replayed prompt inserts its new answer before the previous
          # answer. Preserve just the IDs of the last unambiguous exchange.
          def pair_ids(input_bindings:, generated_bindings:, **)
            return unless input_bindings.last&.fetch(:origin) == :input
            return unless generated_bindings.size == 1 && generated_bindings.first[:origin] == :generated

            [input_bindings.last[:message_id], generated_bindings.first[:message_id]]
          end

          def validate_binding!(binding:)
            unless binding.is_a?(Hash) && binding[:message_id].is_a?(String) &&
                   (binding[:signature].nil? ? binding[:origin] == :opaque : binding[:signature].is_a?(String) && %i[input generated opaque].include?(binding[:origin]))
              raise ArgumentError, 'invalid replay binding'
            end
          end

          def rendered_signatures(messages:, signatures:)
            signatures.each_with_index.map do |signature, index|
              key = self.class.rendered_signature(message: messages.fetch(index))
              key && @signature_positions.key?(key) ? key : signature
            end
          end

          def matching?(signature:, journal_index:)
            entry = entries[journal_index]
            return false if entry[:replacement_id]

            !signature.nil? && (signature == entry[:signature] || signature == entry[:rendered_signature])
          end

          def rightmost_subsequence(signatures:, start:)
            pairs = []
            journal = entries.size - 1
            (signatures.size - 1).downto(start) do |incoming|
              positions = @signature_positions[signatures[incoming]]
              next unless positions && positions.last >= start

              journal -= 1 while journal >= start && !matching?(signature: signatures[incoming], journal_index: journal)
              return nil if journal < start

              pairs << [incoming, journal]
              journal -= 1
            end
            # Every eligible input matched: largest-split Hirschberg chooses this same rightmost embedding.
            pairs.reverse!
          end

          def align_ranges(signatures:, incoming_start:, incoming_end:, journal_start:, journal_end:, pairs:)
            return if incoming_start >= incoming_end || journal_start >= journal_end

            if incoming_end - incoming_start == 1
              (journal_end - 1).downto(journal_start) do |index|
                next unless matching?(signature: signatures[incoming_start], journal_index: index)

                pairs << [incoming_start, index]
                break
              end
              return
            end

            midpoint = (incoming_start + incoming_end) / 2
            split = journal_split(signatures: signatures, incoming_start: incoming_start, incoming_end: incoming_end,
                                  midpoint: midpoint, journal_start: journal_start, journal_end: journal_end)
            align_ranges(signatures: signatures, incoming_start: incoming_start, incoming_end: midpoint,
                         journal_start: journal_start, journal_end: split, pairs: pairs)
            align_ranges(signatures: signatures, incoming_start: midpoint, incoming_end: incoming_end,
                         journal_start: split, journal_end: journal_end, pairs: pairs)
          end

          def journal_split(signatures:, incoming_start:, incoming_end:, midpoint:, journal_start:, journal_end:)
            forward = lcs_lengths(signatures: signatures, incoming_start: incoming_start, incoming_end: midpoint,
                                  journal_start: journal_start, journal_end: journal_end, reverse: false)
            backward = lcs_lengths(signatures: signatures, incoming_start: midpoint, incoming_end: incoming_end,
                                   journal_start: journal_start, journal_end: journal_end, reverse: true)
            width = journal_end - journal_start
            best = -1
            split = 0
            (0..width).each do |offset|
              score = forward[offset] + backward[width - offset]
              next if score < best

              best = score
              split = offset
            end
            journal_start + split
          end

          def lcs_lengths(signatures:, incoming_start:, incoming_end:, journal_start:, journal_end:, reverse:)
            height = incoming_end - incoming_start
            width = journal_end - journal_start
            match_ranges = {}
            match_count = 0
            incoming_start.upto(incoming_end - 1) do |incoming|
              signature = signatures[incoming]
              positions = @signature_positions[signature]
              next unless positions

              range = match_ranges[signature] ||= [
                positions,
                positions.bsearch_index { |index| index >= journal_start } || positions.size,
                positions.bsearch_index { |index| index >= journal_end } || positions.size
              ]
              match_count += range[2] - range[1]
            end

            if ((match_count + width) * width.bit_length) + height < height * width
              sparse_lcs_lengths(signatures: signatures, incoming_start: incoming_start, incoming_end: incoming_end,
                                 journal_start: journal_start, journal_end: journal_end, reverse: reverse, match_ranges: match_ranges)
            else
              dense_lcs_lengths(signatures: signatures, incoming_start: incoming_start, incoming_end: incoming_end,
                                journal_start: journal_start, journal_end: journal_end, reverse: reverse)
            end
          end

          def sparse_lcs_lengths(signatures:, incoming_start:, incoming_end:, journal_start:, journal_end:, reverse:, match_ranges:)
            width = journal_end - journal_start
            tree = Array.new(width + 1, 0)
            (incoming_end - incoming_start).times do |step|
              incoming = reverse ? incoming_end - step - 1 : incoming_start + step
              range = match_ranges[signatures[incoming]]
              next unless range

              positions, first, after = range
              # Descending traversal prevents a single incoming occurrence from extending itself.
              if reverse
                first.upto(after - 1) do |index|
                  offset = journal_end - positions[index] - 1
                  sparse_lcs_update(tree: tree, index: offset + 1)
                end
              else
                (after - first - 1).downto(0) do |reverse_index|
                  offset = positions[first + reverse_index] - journal_start
                  sparse_lcs_update(tree: tree, index: offset + 1)
                end
              end
            end

            Array.new(width + 1) do |offset|
              sparse_lcs_query(tree: tree, index: offset)
            end
          end

          def sparse_lcs_update(tree:, index:)
            value = sparse_lcs_query(tree: tree, index: index - 1) + 1
            while index < tree.size
              tree[index] = value if tree[index] < value
              index += index & -index
            end
          end

          def sparse_lcs_query(tree:, index:)
            value = 0
            while index.positive?
              value = tree[index] if tree[index] > value
              index -= index & -index
            end
            value
          end

          def dense_lcs_lengths(signatures:, incoming_start:, incoming_end:, journal_start:, journal_end:, reverse:)
            width = journal_end - journal_start
            previous = Array.new(width + 1, 0)
            current = Array.new(width + 1, 0)
            (incoming_end - incoming_start).times do |step|
              incoming = reverse ? incoming_end - step - 1 : incoming_start + step
              current[0] = 0
              1.upto(width) do |offset|
                journal = reverse ? journal_end - offset : journal_start + offset - 1
                current[offset] = if matching?(signature: signatures[incoming], journal_index: journal)
                                    previous[offset - 1] + 1
                                  else
                                    [previous[offset], current[offset - 1]].max
                                  end
              end
              previous, current = current, previous
            end
            previous
          end
        end
      end
    end
  end
end
