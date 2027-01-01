# frozen_string_literal: true

require 'digest'

require 'legion/logging/helper'
require 'legion/llm/inference/context_accounting'
module Legion
  module LLM
    module Context
      class Curator
        include Legion::Logging::Helper

        CURATED_KEY = :__curated__

        # All known provider thinking tag variants.
        # Anthropic: <thinking>…</thinking>
        # DeepSeek / Qwen / Ollama / vLLM inline: <think>…</think>
        THINKING_TAG_PAIRS = [
          ['<thinking>', '</thinking>'],
          ['<think>',    '</think>']
        ].freeze

        def initialize(conversation_id:)
          @conversation_id = conversation_id
        end

        # Called async after each turn completes — zero latency impact.
        def curate_turn(turn_messages:, assistant_response:, generation:, **)
          return unless Legion::Settings[:llm][:context_curation][:enabled]

          current_turn_count = Array(turn_messages).size + (assistant_response ? 1 : 0)
          log.debug "[llm][curator] action=curate_turn conversation_id=#{@conversation_id} turn_messages=#{current_turn_count}"

          accepted = Legion::LLM::Inference::Background.post(workload: :curation, key: @conversation_id) do
            all_messages = Legion::LLM::Inference::Conversation.messages(@conversation_id, expected_generation: generation, visible_only: true)
            if all_messages.nil?
              log.debug "[llm][curator] action=discard conversation_id=#{@conversation_id} reason=stale_generation"
              next
            end

            # Count complete user turns in the snapshot seen by this worker.
            # A replay can append only a tool result or a regenerated answer.
            # Neither starts another turn or changes the preservation window.
            preserve_turns = Legion::Settings[:llm][:context_curation][:preserve_recent_turns].to_i
            preserve_turns = 1 unless preserve_turns.positive?
            older = all_messages.take(find_preserve_split(all_messages, preserve_turns))

            curated = older.map { |msg| curate_message(msg, assistant_response) }
            next if older.any? && !store_curated(curated_messages: curated, generation: generation)

            log.info do
              counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: older, after_messages: curated)
              "[llm][curator] action=curate_turn_complete stripped #{counts[:chars_removed]} characters from curated snapshot " \
                "conversation_id=#{@conversation_id} messages=#{older.size} " \
                "original_chars=#{counts[:original_chars]} result_chars=#{counts[:result_chars]} chars_removed=#{counts[:chars_removed]}"
            end
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.context_curator.curate_turn')
          end
          log.warn "[llm][curator] action=deferred conversation_id=#{@conversation_id} reason=background_unavailable policy=retain_raw_history" unless accepted
          accepted
        end

        # Called sync when building next API request.
        # Returns curated messages when available; nil means use raw history.
        def curated_messages(raw_messages:, **)
          return nil unless Legion::Settings[:llm][:context_curation][:enabled]

          projection = load_curated(raw_messages: raw_messages)
          if projection
            Legion::LLM::Inference::Conversation.prune_turn_contexts!(
              conversation_id: @conversation_id, source: raw_messages, retained: projection
            )
          end
          projection
        end

        # Prepare an exact archive submission before the owner installs its intent.
        def prepare_archive(messages:, conversation_id:, **)
          raise ArgumentError, 'archive messages must be an Array' unless messages.is_a?(Array)
          return nil unless Legion::Settings[:llm][:context_curation][:archive_dropped_turns]
          return nil if messages.empty?

          target_tokens = Legion::Settings[:llm][:context_curation][:target_context_tokens]
          estimated = Legion::LLM::Context::Compressor.estimate_tokens(messages)
          return nil if estimated <= target_tokens

          preserve_recent = Legion::Settings[:llm][:context_curation][:archive_preserve_recent].to_i
          preserve_recent = 1 unless preserve_recent.positive?
          return nil if messages.size <= preserve_recent

          backend = archive_backend
          return nil unless backend

          # These backends accept public knowledge or database principal IDs.
          # A verified issuer-scoped string cannot authorize a private archive.
          if conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)
            log.warn '[llm][context_curator] action=archive_deferred reason=owner_scope_unavailable policy=retain_history'
            return nil
          end

          retained = messages.last(preserve_recent)
          dropped = messages[0...-preserve_recent]
          payload = archived_history_payload(dropped, conversation_id: conversation_id)
          return nil if payload[:content].empty?

          {
            retained_messages: retained,
            dropped_messages:  dropped,
            backend:           backend,
            payload:           payload,
            accounting:        {
              before_tokens: Legion::LLM::Inference::ContextAccounting.estimate_message_tokens(messages),
              after_tokens:  Legion::LLM::Inference::ContextAccounting.estimate_message_tokens(retained),
              before_count:  messages.size,
              after_count:   retained.size,
              tokens_freed:  estimated - Legion::LLM::Context::Compressor.estimate_tokens(retained)
            }
          }
        end

        # Only persistence acknowledgment belongs here; the owner publishes its receipt next.
        def persist_archive(payload:, backend:, **)
          content = payload[:content]
          tags = payload[:tags]
          metadata = payload[:metadata]
          arguments = case backend
                      when :local
                        { content: content, tags: tags, source_channel: 'llm_context_curator', confidence: 0.75, metadata: metadata }
                      when :facade
                        { content: content, content_type: 'conversation_turn', tags: tags, source_channel: 'llm_context_curator',
                          knowledge_domain: 'conversation_history', context: metadata }
                      when :runner
                        { content: content, content_type: 'conversation_turn', tags: tags, source_agent: 'legion-llm',
                          source_channel: 'llm_context_curator', knowledge_domain: 'conversation_history', context: metadata }
                      else
                        raise ArgumentError, "Unknown archive backend: #{backend}"
                      end

          begin
            available = archive_backend_available?(backend: backend)
            result = if available
                       case backend
                       when :local then ::Legion::Apollo::Local.ingest(**arguments)
                       when :facade then ::Legion::Apollo.ingest(**arguments)
                       when :runner then ::Legion::Extensions::Apollo::Runners::Knowledge.handle_ingest(**arguments)
                       end
                     end
          rescue Legion::LLM::Inference::Conversation::InvariantError, Legion::LLM::Inference::Conversation::PendingArchiveError
            raise
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.context_curator.persist_archive', backend: backend)
            return false
          end
          unless available
            log.warn "[llm][context_curator] action=archive_unconfirmed backend=#{backend} reason=apollo_unavailable policy=retain_history"
            return false
          end
          return true if archive_persisted?(result)

          log.warn("[llm][context_curator] action=archive_unconfirmed conversation_id=#{metadata[:conversation_id]} " \
                   "result_type=#{result.class} policy=retain_history")
          false
        end

        # Heuristic: distill a single tool-result message to a compact summary.
        def distill_tool_result(msg, _assistant_context = nil)
          return msg unless msg[:role].to_s == 'tool'

          content = msg[:content].to_s
          max_chars = Legion::Settings[:llm][:context_curation][:tool_result_max_chars]
          return msg if content.length <= max_chars

          summary = heuristic_tool_summary(content, tool_name_from(msg))
          log.info do
            counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: [msg], after_messages: [summary])
            "[llm][curator] action=distill_tool_result stripped #{counts[:chars_removed]} characters " \
              "conversation_id=#{@conversation_id} original_chars=#{counts[:original_chars]} summary_chars=#{counts[:result_chars]} chars_removed=#{counts[:chars_removed]}"
          end
          msg.merge(content: summary, curated: true, original_content: content)
        end

        # Heuristic: remove extended thinking blocks, keep conclusions.
        def strip_thinking(msg)
          return msg unless Legion::Settings[:llm][:context_curation][:thinking_eviction]
          return msg unless msg[:role].to_s == 'assistant'

          content = msg[:content].to_s
          stripped = strip_thinking_tags(content)
          # Only strip lines that start with a heading containing "Thinking".
          # Avoid catastrophic backtracking by anchoring to the start of line
          # and using a non-greedy, bounded inner pattern.
          stripped = stripped.gsub(/^#+\s*[Tt]hinking[^\n]*\n(?!#+\s*[Tt]hinking[^\n]*\n)[^\n]*(?:\n(?![#\n])[^\n]*)*\n?/m, '').strip

          return msg if stripped == content || stripped.empty?

          log.info do
            counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: [msg], after_messages: [stripped])
            "[llm][curator] action=strip_thinking stripped #{counts[:chars_removed]} characters conversation_id=#{@conversation_id} " \
              "chars_removed=#{counts[:chars_removed]} original_chars=#{counts[:original_chars]} stripped_chars=#{counts[:result_chars]}"
          end
          if content.length < Legion::Settings[:llm][:context_curation][:debug_content_max_chars]
            log.debug "[llm][curator] action=strip_thinking_debug conversation_id=#{@conversation_id} " \
                      "original=#{content.inspect} stripped=#{stripped.inspect} role=#{msg[:role]}"
          end
          msg.merge(content: stripped, curated: true, original_content: content)
        end

        # Heuristic: detect multi-turn clarification that reached agreement; fold to single system note.
        def fold_resolved_exchanges(messages)
          return messages unless Legion::Settings[:llm][:context_curation][:exchange_folding]

          result = []
          folded_count = 0
          i = 0
          while i < messages.length
            window = messages[i, Legion::Settings[:llm][:context_curation][:exchange_window]]
            if resolved_exchange?(window)
              conclusion = window.last[:content].to_s[0, Legion::Settings[:llm][:context_curation][:conclusion_max_chars]]
              note = {
                role:             :system,
                content:          "[Exchange resolved: #{conclusion}]",
                curated:          true,
                original_content: window.map { |m| m[:content] }.join("\n")
              }
              result << note
              folded_count += window.length
              i += window.length
            else
              result << messages[i]
              i += 1
            end
          end
          if folded_count.positive?
            log.info do
              counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: messages, after_messages: result)
              "[llm][curator] action=fold_resolved_exchanges stripped #{counts[:chars_removed]} characters " \
                "conversation_id=#{@conversation_id} messages_folded=#{folded_count} result_size=#{result.size} chars_removed=#{counts[:chars_removed]}"
            end
          end
          result
        end

        # Heuristic: if same file was read multiple times, keep only the latest read.
        def evict_superseded(messages)
          return messages unless Legion::Settings[:llm][:context_curation][:superseded_eviction]

          state = nil
          seen = Set.new
          result = messages.reverse_each.select do |msg|
            path = extract_file_path(msg[:content].to_s)
            next true unless path

            state ||= Legion::LLM::Inference::Conversation.replay_state(conversation_id: @conversation_id) if @conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)
            submitted_message?(message: msg, state: state, include_tools: false) || seen.add?(path)
          end.reverse

          evicted_count = messages.size - result.size
          if evicted_count.positive?
            log.info do
              counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: messages, after_messages: result)
              "[llm][curator] action=evict_superseded stripped #{counts[:chars_removed]} characters conversation_id=#{@conversation_id} " \
                "files_evicted=#{evicted_count} messages_before=#{messages.size} messages_after=#{result.size} chars_removed=#{counts[:chars_removed]}"
            end
          end
          result
        end

        # Strip client-harness noise from the mid-conversation system role
        # (GH#168). Claude Code and similar harnesses inject unbounded
        # system-role messages — task nags (identical text, repeated), linter
        # file dumps — that the rest of the curator never touched, letting them
        # consume ~25% of a dispatch window.
        #
        # System-role only, and fail-safe: a system message is dropped ONLY when
        # it (a) matches a known harness pattern, or (b) is a verbatim duplicate
        # of an earlier system message. Unrecognized, non-duplicate system
        # messages and every non-system message pass through untouched.
        def strip_harness_noise(messages)
          return messages unless Legion::Settings[:llm][:context_curation][:harness_noise_strip]

          patterns = Array(Legion::Settings[:llm][:context_curation][:harness_noise_patterns])
          seen_system = {}
          result = messages.reject do |msg|
            next false unless (msg[:role] || msg['role']).to_s == 'system'

            content = (msg[:content] || msg['content']).to_s
            next true if patterns.any? { |p| content.include?(p.to_s) }

            if seen_system.key?(content)
              true
            else
              seen_system[content] = true
              false
            end
          end

          stripped = messages.size - result.size
          if stripped.positive?
            log.info do
              counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: messages, after_messages: result)
              "[llm][curator] action=strip_harness_noise stripped #{counts[:chars_removed]} characters conversation_id=#{@conversation_id} " \
                "stripped=#{stripped} messages_before=#{messages.size} messages_after=#{result.size} chars_removed=#{counts[:chars_removed]}"
            end
          end
          result
        end

        # Heuristic: deduplicate near-identical messages using Jaccard similarity.
        def dedup_similar(messages, threshold: nil)
          return messages unless Legion::Settings[:llm][:context_curation][:dedup_enabled]

          threshold ||= Legion::Settings[:llm][:context_curation][:dedup_threshold]
          result = Legion::LLM::Context::Compressor.deduplicate_messages(messages, threshold: threshold)
          retained = result[:messages]
          return retained if result[:removed].zero?

          state = Legion::LLM::Inference::Conversation.replay_state(conversation_id: @conversation_id) if @conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)
          if state
            kept = retained.each_with_object({}.compare_by_identity) { |row, index| index[row] = true }
            retained = messages.select { |row| kept.key?(row) || submitted_message?(message: row, state: state, include_tools: true) }
          end

          removed = messages.size - retained.size
          if removed.positive?
            log.info do
              counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: messages, after_messages: retained)
              "[llm][curator] action=dedup_similar stripped #{counts[:chars_removed]} characters conversation_id=#{@conversation_id} " \
                "removed=#{removed} original_count=#{messages.size} chars_removed=#{counts[:chars_removed]}"
            end
          end
          retained
        end

        # LLM-assisted distillation: uses small/fast model to summarize tool results.
        # Falls back to heuristic on any error.
        def llm_distill_tool_result(msg, assistant_response = nil)
          return msg unless msg[:role].to_s == 'tool'

          return distill_tool_result(msg, assistant_response) unless llm_assisted?

          content = msg[:content].to_s
          max_chars = Legion::Settings[:llm][:context_curation][:tool_result_max_chars]
          return msg if content.length <= max_chars

          summary = llm_summarize_tool_result(content, tool_name_from(msg))
          if summary
            msg.merge(content: summary, curated: true, original_content: content)
          else
            distill_tool_result(msg, assistant_response)
          end
        rescue StandardError => e
          handle_exception(e, level: :warn)
          distill_tool_result(msg, assistant_response)
        end

        private

        # The executor resolves submissions by ID. A question and its
        # answer can refer to the same file or repeat an earlier exchange.
        # File replacement still applies to tool output.
        def submitted_message?(message:, state:, include_tools:, **)
          binding = state&.binding_for(message_id: message[:id])
          return false unless binding&.dig(:submission)
          return include_tools if message[:role] == :tool || Array(message[:tool_calls]).any?
          return false unless %i[user assistant].include?(message[:role]) && binding[:signature]
          return false unless message[:conversation_id] == @conversation_id.public_id || (!message[:conversation_id] && binding[:origin] == :generated)

          binding[:signature] == Legion::LLM::Inference::Conversation::ReplayState.legacy_signature(attributes: message)
        end

        def llm_assisted?
          Legion::Settings[:llm][:context_curation][:enabled] &&
            Legion::Settings[:llm][:context_curation][:llm_assisted] &&
            Legion::Settings[:llm][:context_curation][:mode] == 'llm_assisted'
        end

        def strip_thinking_tags(text)
          result = text
          stripped = true
          while stripped
            stripped = false
            THINKING_TAG_PAIRS.each do |open_tag, close_tag|
              next unless result.start_with?(open_tag)

              close_idx = result.index(close_tag, open_tag.length)
              result = close_idx ? result[(close_idx + close_tag.length)..].lstrip : ''
              stripped = true
              break
            end
          end
          result
        end

        def curate_message(msg, assistant_response)
          return msg if msg[:role] == :system

          msg = strip_thinking(msg)
          if llm_assisted?
            llm_distill_tool_result(msg, assistant_response)
          else
            distill_tool_result(msg, assistant_response)
          end
        end

        def store_curated(curated_messages:, generation:)
          rows = curated_messages.each_with_index.filter_map do |msg, index|
            next unless msg[:curated]

            {
              role:        CURATED_KEY,
              content:     Legion::JSON.dump(curated_message_payload(msg, index)),
              source_id:   msg[:id],
              source_seq:  msg[:seq],
              source_role: msg[:role]
            }
          end
          rows << {
            role:            CURATED_KEY,
            content:         Legion::JSON.dump(type: 'curation_marker', curated_count: rows.size),
            curation_marker: true,
            curated_count:   rows.size
          }
          stored = Legion::LLM::Inference::Conversation.append_internal_batch(
            conversation_id: @conversation_id, generation: generation, messages: rows
          )
          log.debug "[llm][curator] action=discard conversation_id=#{@conversation_id} reason=stale_generation" unless stored
          stored
        end

        def load_curated(raw_messages:)
          curated_entries = raw_messages.select { |m| m[:role] == CURATED_KEY }
          return nil if curated_entries.empty?

          regular = raw_messages.reject { |m| [CURATED_KEY, Legion::LLM::Inference::Conversation::METADATA_ROLE].include?(m[:role]) }
          summaries = normalized_curated_summaries(curated_entries)
          if summaries.empty?
            apply_curation_pipeline(regular)
          else
            apply_structural_curation_pipeline(substitute_curated_summaries(regular, summaries))
          end
        rescue StandardError => e
          handle_exception(e, level: :warn)
          nil
        end

        # Apply heuristic curation pipeline to a set of messages.
        # Preserves messages from the most recent N user turns from tool distillation
        # so the model retains full context of recent work.
        def apply_curation_pipeline(messages)
          return messages if messages.nil? || messages.empty?

          preserve_turns = Legion::Settings[:llm][:context_curation][:preserve_recent_turns].to_i
          preserve_turns = 1 unless preserve_turns.positive?

          split_idx = find_preserve_split(messages, preserve_turns)

          if split_idx.positive?
            older = messages[0...split_idx]
            recent = messages[split_idx..]
            curated_older = older.map { |msg| strip_thinking(msg) }
            curated_older = curated_older.map { |msg| distill_tool_result(msg) }
            result = curated_older + recent.map { |msg| strip_thinking(msg) }
          else
            result = messages.map { |msg| strip_thinking(msg) }
          end

          result = strip_harness_noise(result)
          result = fold_resolved_exchanges(result)
          result = evict_superseded(result)
          dedup_similar(result)
        rescue StandardError => e
          handle_exception(e, level: :warn)
          messages
        end

        def find_preserve_split(messages, preserve_turns)
          user_indices = messages.each_with_index.filter_map { |msg, i| i if msg[:role].to_s == 'user' }
          return 0 if user_indices.size <= preserve_turns

          user_indices[-preserve_turns]
        end

        def apply_structural_curation_pipeline(messages)
          result = strip_harness_noise(messages)
          result = fold_resolved_exchanges(result)
          result = evict_superseded(result)
          dedup_similar(result)
        rescue StandardError => e
          handle_exception(e, level: :warn)
          messages
        end

        def archive_backend
          %i[local facade runner].find { |backend| archive_backend_available?(backend: backend) }
        end

        def archive_backend_available?(backend:)
          case backend
          when :local
            defined?(::Legion::Apollo::Local) && ::Legion::Apollo::Local.started?
          when :facade
            defined?(::Legion::Apollo) && ::Legion::Apollo.respond_to?(:ingest)
          when :runner
            defined?(::Legion::Extensions::Apollo::Runners::Knowledge) &&
              ::Legion::Extensions::Apollo::Runners::Knowledge.respond_to?(:handle_ingest)
          else
            raise ArgumentError, "unknown archive backend: #{backend.inspect}"
          end
        end

        def archive_persisted?(result)
          return false unless result.is_a?(Hash) && result[:success] == true && result[:error].nil?
          return persisted_archive_entry?(result) unless [:all, 'all'].include?(result[:mode])

          # Facade success can mean only that an async publication succeeded.
          # Its documented children are individual local/direct/async outcomes.
          results = result[:results]
          results.is_a?(Array) && results.any? { |entry| persisted_archive_entry?(entry) }
        end

        def persisted_archive_entry?(result)
          return false unless result.is_a?(Hash) && result[:success] == true && result[:error].nil?

          case result[:mode]
          when :local, 'local'
            archive_entry_id?(result[:id])
          when :deduplicated, 'deduplicated'
            true # Local dedup confirms existing persistence without returning an ID.
          when nil
            archive_entry_id?(result[:entry_id]) # Knowledge.handle_ingest, including facade direct ingestion.
          else
            false
          end
        end

        def archive_entry_id?(id)
          (id.is_a?(Integer) && id.positive?) || (id.is_a?(String) && !id.strip.empty?)
        end

        def archived_history_payload(messages, conversation_id:)
          seqs = messages.filter_map { |msg| msg[:seq] }
          {
            content:  messages.map { |msg| archived_message_line(msg) }.join("\n"),
            tags:     ['llm_conversation_history', "conversation:#{conversation_id}"],
            metadata: {
              conversation_id: conversation_id,
              seq_start:       seqs.min,
              seq_end:         seqs.max,
              message_count:   messages.size,
              source:          'conversation_history'
            }.compact
          }
        end

        def archived_message_line(msg)
          role = msg[:role] || 'unknown'
          content = msg[:content]
          content = content.filter_map { |part| part.is_a?(Hash) ? part[:text] || part['text'] : part.to_s }.join if content.is_a?(Array)
          "[#{role}] #{content}"
        end

        def curated_message_payload(msg, index)
          {
            type:          'curated_message',
            content:       msg[:content],
            original_hash: content_digest(msg[:original_content] || msg[:content]),
            source_id:     msg[:id],
            source_seq:    msg[:seq] || (index + 1),
            source_role:   msg[:role]
          }.compact
        end

        def normalized_curated_summaries(entries)
          entries.filter_map do |entry|
            payload = curated_payload(entry)
            next if payload_value(payload, :type) == 'curation_marker' || entry[:curation_marker]

            {
              content:          payload_value(payload, :content) || entry[:content],
              original_content: payload_value(payload, :original_content) || entry[:original_content],
              original_hash:    payload_value(payload, :original_hash) || content_digest(entry[:original_content]),
              source_id:        payload_value(payload, :source_id) || entry[:source_id],
              source_seq:       payload_value(payload, :source_seq) || entry[:source_seq],
              source_role:      payload_value(payload, :source_role) || entry[:source_role]
            }.compact
          end
        end

        def substitute_curated_summaries(messages, summaries)
          by_id = summaries.each_with_object({}) do |summary, index|
            index[summary[:source_id]] = summary if summary[:source_id]
          end

          messages.map do |msg|
            summary = by_id[msg[:id]]
            next msg unless summary

            msg.merge(
              content:          summary[:content],
              curated:          true,
              original_content: summary[:original_content] || msg[:content]
            )
          end
        end

        def content_digest(content)
          return nil if content.nil?

          Digest::SHA256.hexdigest(content.to_s)
        end

        def curated_payload(entry)
          parsed = Legion::JSON.parse(entry[:content].to_s)
          parsed.is_a?(Hash) ? parsed : {}
        rescue Legion::JSON::ParseError => e
          log.debug "[llm][curator] action=curated_payload conversation_id=#{@conversation_id} error=#{e.class} — #{e.message}"
          {}
        end

        def payload_value(payload, key)
          payload[key] || payload[key.to_s]
        end

        # Build a heuristic summary for a tool result based on detected tool type.
        def heuristic_tool_summary(content, tool_name)
          lines = content.lines
          line_count = lines.length
          char_count = content.length

          case tool_name&.to_s
          when /read_file|read/
            first_line = lines.first.to_s.chomp
            last_line  = lines.last.to_s.chomp
            "Read file (#{line_count} lines). First: #{first_line[0, Legion::Settings[:llm][:context_curation][:file_preview_chars]]}... Last: #{last_line[0, Legion::Settings[:llm][:context_curation][:file_preview_chars]]}"
          when /search|grep|glob/
            file_count = content.lines.count { |l| l.include?('/') }
            "Search returned #{line_count} matches across #{file_count} files"
          when /bash|run_command|execute/
            exit_match = content[0, Legion::Settings[:llm][:context_curation][:exit_status_scan_chars]].match(/exit(?: code)?:? *(\d+)/i)
            exit_code  = exit_match ? exit_match[1] : '0'
            last_lines = lines.last(Legion::Settings[:llm][:context_curation][:command_tail_lines]).map(&:chomp).join(' | ')
            "Command output (#{line_count} lines), exit #{exit_code}: #{last_lines[0, Legion::Settings[:llm][:context_curation][:command_preview_chars]]}"
          else
            preview = content[0, Legion::Settings[:llm][:context_curation][:tool_preview_chars]]
            "Tool result (#{line_count} lines, #{char_count} chars): #{preview}"
          end
        end

        # Detect tool name from message metadata or content.
        def tool_name_from(msg)
          msg[:tool_name] || msg[:name] || infer_tool_name(msg[:content].to_s)
        end

        def infer_tool_name(content)
          first_line = content[0, Legion::Settings[:llm][:context_curation][:tool_preview_chars]]
          return :read_file   if first_line.match?(/\AFile:|\ARead:|\A#\s+\S+\.rb|\A\d+\t/)
          return :bash        if first_line.match?(/exit code|STDOUT|STDERR/i)
          return :search      if first_line.match?(/\d match/)

          nil
        end

        # Keep uncertain or unfinished exchanges in their original roles.
        def resolved_exchange?(window)
          return false if window.length < 2 || window.length.odd?
          return false unless window.each_slice(2).all? { |user, reply| user[:role].to_s == 'user' && reply[:role].to_s == 'assistant' }
          return false unless window.all? do |row|
            next false if row[:tool_call_id] || Array(row[:tool_calls]).any? || row[:agent_id] || row[:sidechain] || row[:__deleted__]
            next false if row[:status] && row[:status].to_s != 'completed'

            text = row[:content]
            text.is_a?(String) && [Encoding::UTF_8, Encoding::US_ASCII].include?(text.encoding) && text.valid_encoding? && text.match?(/[^[:space:]]/)
          end

          # Require a complete acknowledgment from the closing human turn.
          # Ambiguous wording keeps the original dialogue and its associations.
          return false unless window[-2][:content].strip.match?(/
            \A(?:
              (?:yes,[ ]*)?(?:(?:i[ ])?agree|agreed|i[ ]see|got[ ]it|understood|correct|exactly|right)|
              yes(?:,[ ]*i[ ]understand(?:[ ](?:the|this|your)[ ][\p{L}\p{M}-]+(?:[ ][\p{L}\p{M}-]+)?)?)?
            )[.!。！．]?\z
          /ix)

          conclusion = window.last[:content].strip.downcase
          return false if conclusion.match?(/[?？؟]/)
          # A reply can be plain text while a tool result or grant is still outstanding.
          return false if conclusion.match?(/\b(?:awaiting|waiting for)\b|\Apending\b|\b(?:approval|permission|grant|tool (?:call|result)) (?:is )?(?:still )?pending\b/)

          signals = ['in summary', 'to summarize', 'in conclusion', 'therefore', 'so to answer', 'the answer is']
          conclusion.length < Legion::Settings[:llm][:context_curation][:short_conclusion_chars] || signals.any? { |signal| conclusion.include?(signal) }
        end

        # Extract a file path from content heuristically.
        def extract_file_path(content)
          prefix = content[0, Legion::Settings[:llm][:context_curation][:file_path_scan_chars]]
          match = prefix.match(%r{(?:reading|read|loaded?|opened?|file:)\s+[`'"]?(/\S+)[`'"]?}i) ||
                  prefix.match(%r{^(/[\w./-]+\.\w+)})
          match ? match[1] : nil
        end

        # Use a small/fast LLM model to distill a tool result.
        def llm_summarize_tool_result(content, tool_name)
          return nil unless defined?(Legion::LLM) && Legion::LLM.respond_to?(:chat_direct)

          # SSOT v3: no provider-order/default small-model detection. Forward the
          # explicitly configured curation model when set, otherwise skip LLM
          # distillation (fall back to the heuristic path). When a model is set the
          # turn flows through the canonical chat_direct -> Executor (RoutingSession)
          # path; the router picks the eligible lane.
          model = Legion::Settings[:llm][:context_curation][:llm_model]
          return nil unless model

          prompt = build_distillation_prompt(content, tool_name)
          response = Legion::LLM.chat_direct(model: model, message: prompt)
          response.respond_to?(:content) ? response.content : nil
        rescue StandardError => e
          handle_exception(e, level: :warn)
          nil
        end

        def build_distillation_prompt(content, tool_name)
          tool_hint = tool_name ? " (from #{tool_name})" : ''
          <<~PROMPT.strip
            Summarize this tool result#{tool_hint} in 1-3 sentences, preserving key facts, file paths, line numbers, and error messages. Omit irrelevant details.

            Tool result:
            #{content[0, Legion::Settings[:llm][:context_curation][:distillation_input_chars]]}
          PROMPT
        end
      end
    end
  end
end
