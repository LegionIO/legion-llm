# frozen_string_literal: true

module Legion
  module LLM
    module Inference
      class Executor
        # ContextWindow methods extracted from Executor verbatim (P4b §1.5, refactor-under-green).
        # Functional message-list transformations: empty/thinking/tool-result trimming and
        # context-window-aware compaction. Operates on the messages argument; reads
        # @request.id for log lines and @resolved_offering_metadata via resolved_context_window.
        module ContextWindow
          # Shared dedupe state for the expected structured-tool-result probe
          # failure so a probe storm across requests logs once per interval
          # instead of once per request.
          TOOL_RESULT_PROBE_LOG_INTERVAL_SECONDS = 60
          TOOL_RESULT_PROBE_LOG_STATE = { mutex: ::Mutex.new, last_logged_at: 0 } # rubocop:disable Style/MutableConstant

          def native_dispatch_messages
            input = @stored_dialogue&.any? ? @stored_dialogue + @request.messages : @request.messages
            messages = apply_conversation_breakpoint(input)
            rejected = messages.count { |m| empty_assistant_message?(m) }
            if rejected.positive?
              log.warn "[llm][executor] action=strip_empty_assistants request_id=#{@request.id} removed=#{rejected}"
              messages = messages.reject { |m| empty_assistant_message?(m) }
            end
            messages = strip_thinking_from_history(messages)
            post_thinking_rejected = messages.count { |m| empty_assistant_message?(m) }
            if post_thinking_rejected.positive?
              log.warn "[llm][executor] action=strip_empty_assistants_post_thinking request_id=#{@request.id} removed=#{post_thinking_rejected}"
              messages = messages.reject { |m| empty_assistant_message?(m) }
            end
            messages = trim_oversized_tool_results(messages)
            enforce_context_window(messages)
          end

          def enforce_context_window(messages)
            context_window = resolved_context_window
            @context_accounting[:component_status][:context_window] = :observed
            return messages unless context_window&.positive?

            threshold = (context_window * Legion::Settings[:llm][:context_curation][:context_window_threshold]).to_i
            tool_budget = estimate_tool_token_budget
            available_for_messages = threshold - tool_budget
            estimated = estimate_message_tokens(messages)
            return messages if estimated <= available_for_messages

            log.warn "[llm][executor] action=context_compaction request_id=#{@request.id} " \
                     "estimated_tokens=#{estimated} context_window=#{context_window} " \
                     "threshold=#{threshold} tool_budget=#{tool_budget} available=#{available_for_messages}"

            preserve_after = last_user_message_index(messages)
            recent = messages[preserve_after..]
            older = messages[0...preserve_after]

            target_tokens = available_for_messages - estimate_message_tokens(recent)
            compacted = compact_to_fit(older, target_tokens)

            result = compacted + recent
            after_tokens = estimate_message_tokens(result)
            saved = [estimated - after_tokens, 0].max

            @context_accounting[:tokens][:context_window_saved_estimated_tokens] += saved
            @context_accounting[:counts][:context_window_message_count_before] = messages.size
            @context_accounting[:counts][:context_window_message_count_after] = result.size
            @context_accounting[:events] << ContextAccounting.event(
              event_type:    :context_window_enforcement,
              component:     :context_window,
              before_tokens: estimated,
              after_tokens:  after_tokens,
              before_count:  messages.size,
              after_count:   result.size,
              metadata:      { context_window: context_window, threshold: threshold }
            )

            log.info do
              counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: messages, after_messages: result)
              "[llm][executor] action=context_compaction_complete stripped #{counts[:chars_removed]} characters request_id=#{@request.id} " \
                "before=#{messages.size} after=#{result.size} tokens_before=#{estimated} tokens_after=#{after_tokens} chars_removed=#{counts[:chars_removed]}"
            end
            result
          end

          def compact_to_fit(messages, target_tokens)
            return messages if estimate_message_tokens(messages) <= target_tokens

            filtered = messages.reject do |msg|
              cw_role(msg) == 'tool' && cw_text(msg).length >
                Legion::Settings[:llm][:tools][:context_compaction][:threshold_chars]
            end
            messages = filtered.map do |msg|
              next msg unless cw_role(msg) == 'tool'

              content = cw_text(msg)
              result_chars = Legion::Settings[:llm][:tools][:context_compaction][:result_chars]
              content.length > result_chars ? cw_with_content(msg, "#{content[0, result_chars]}\n[compacted]") : msg
            end

            return messages if estimate_message_tokens(messages) <= target_tokens

            messages = messages.last(messages.size / 2) while messages.size > 2 && estimate_message_tokens(messages) > target_tokens
            messages
          end

          def resolved_context_window
            @resolved_offering_metadata&.dig(:limits, :context_window) ||
              @resolved_offering_metadata&.dig(:context_window) ||
              @resolved_offering_metadata&.dig('limits', 'context_window')
          end

          def estimate_message_tokens(messages)
            messages.sum { |m| (cw_text(m).length / 4.0).ceil }
          end

          def estimate_tool_token_budget
            tools = @request.tools
            return 0 if tools.nil? || tools.empty?

            tool_list = tools.is_a?(Hash) ? tools.values : Array(tools)
            tool_list.sum do |tool|
              json_repr = tool.respond_to?(:to_h) ? Legion::JSON.dump(tool.to_h) : tool.to_s
              (json_repr.length / 3.5).ceil
            end
          end

          # Lane-INDEPENDENT reduction applied before dispatch: empty-assistant
          # prune + leading-thinking strip + oversized-tool-result trim. PURE — no
          # @context_accounting writes, no logging — so the routing estimate can
          # call it to measure exactly what native_dispatch_messages will send
          # (minus the lane-dependent enforce_context_window compaction, which is
          # correctly excluded from routing since it depends on the chosen lane).
          def reduce_messages_for_dispatch(messages)
            msgs = Array(messages).reject { |m| empty_assistant_message?(m) }
            msgs = strip_thinking_pure(msgs)
            trim_oversized_tool_results_pure(msgs)
          end

          # Pure leading-thinking strip. Shared by strip_thinking_from_history
          # (which adds accounting) and reduce_messages_for_dispatch.
          def strip_thinking_pure(messages)
            preserve_after = last_user_message_index(messages)
            messages.each_with_index.map do |msg, idx|
              next msg if idx >= preserve_after
              next msg unless cw_role(msg) == 'assistant'

              content = cw_content(msg)
              cleaned = strip_leading_thinking_content(content: content)
              next msg if cleaned == content

              cw_with_content(msg, cleaned)
            end
          end

          def strip_thinking_from_history(messages)
            before_tokens = ContextAccounting.estimate_message_tokens(messages)
            result = strip_thinking_pure(messages)
            stripped_count = messages.zip(result).count { |before, after| before != after }

            after_tokens = ContextAccounting.estimate_message_tokens(result)
            saved = [before_tokens - after_tokens, 0].max
            @context_accounting[:component_status][:thinking_strip] = :observed
            if saved.positive?
              @context_accounting[:tokens][:stripped_thinking_estimated_tokens] += saved
              @context_accounting[:counts][:stripped_thinking_message_count] += stripped_count
              @context_accounting[:events] << ContextAccounting.event(
                event_type:    :thinking_stripped,
                component:     :stripped_thinking,
                before_tokens: before_tokens,
                after_tokens:  after_tokens,
                before_count:  messages.size,
                after_count:   result.size,
                metadata:      { stripped_count: stripped_count }
              )
            end

            if stripped_count.positive?
              log.info do
                counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: messages, after_messages: result)
                "[llm][executor] action=strip_thinking_history stripped #{counts[:chars_removed]} characters " \
                  "request_id=#{@request.id} stripped=#{stripped_count} chars_removed=#{counts[:chars_removed]}"
              end
            end
            result
          end

          def strip_leading_thinking_block(text)
            result = text.lstrip
            THINKING_TAG_PAIRS.each do |open_tag, close_tag|
              next unless result.start_with?(open_tag)

              close_idx = result.index(close_tag, open_tag.length)
              return close_idx ? result[(close_idx + close_tag.length)..].lstrip : ''
            end
            text
          end

          def strip_leading_thinking_content(content:)
            return content if content.nil?
            return strip_leading_thinking_block(content) if content.is_a?(String)

            blocks = content.is_a?(Array) ? content : [content]
            prefix = blocks.take_while(&:text?).map { |block| block.text.to_s }.join
            cleaned = strip_leading_thinking_block(prefix)
            remaining = prefix.length - cleaned.length
            return content if remaining.zero?

            stripped = blocks.filter_map do |block|
              next block if remaining.zero? || !block.text?

              text = block.text.to_s
              if remaining >= text.length
                remaining -= text.length
                next
              end

              replacement = block.with(text: text[remaining..])
              remaining = 0
              replacement
            end
            content.is_a?(Array) ? stripped : stripped.first
          end

          # Replayed MCP receipts carry a result on both the assistant call
          # and the tool message. After transcript matching, route and dispatch
          # one copy. An ID can identify a different action in the next batch.
          def projected_tool_action(messages:, index:, **)
            action = messages.fetch(index)
            return action unless action.tool_calls&.any? { |call| call.source == :mcp && !call.result.nil? }

            batch = messages[index, action.tool_calls.size + 1]
            return action if messages[index + batch.size]&.role == :tool || !complete_tool_rounds?(messages: batch)

            results = batch.drop(1).to_h { |row| [row.tool_call_id, row] }
            calls = action.tool_calls.map do |call|
              row = results.fetch(call.id)
              next call unless call.source == :mcp && (call.success? || call.error?) && call.result.is_a?(String)
              next call unless row.name == call.name && row.content == call.result && (row.status == :created || row.status.to_s == 'completed')

              call.with(result: nil, error: projected_call_error(call: call))
            end
            calls == action.tool_calls ? action : action.with(tool_calls: calls)
          end
          private :projected_tool_action

          # Responses repeats a failed tool's output inside its error. Keep
          # the status and any independent diagnostic fields on the call.
          def projected_call_error(call:, **)
            error = call.error
            return if error.nil? || error == call.result

            if error.is_a?(Hash)
              key = error.key?(:content) ? :content : 'content'
              return error.except(key) if error[key] == call.result
            end

            error unless Legion::JSON.dump(error) == call.result
          end
          private :projected_call_error

          # Pure oversized-tool-result trim. Shared by trim_oversized_tool_results
          # (which adds logging) and reduce_messages_for_dispatch.
          def trim_oversized_tool_results_pure(messages)
            max_chars = Legion::Settings[:llm][:tools][:result_max_dispatch_chars]
            preserve_after = last_user_message_index(messages)
            messages.each_with_index.map do |msg, idx|
              next projected_tool_action(messages: messages, index: idx) if msg.role == :assistant && !msg.tool_call_id
              next msg if !max_chars.positive? || idx >= preserve_after
              next msg unless tool_result_message?(msg)

              content = cw_content(msg)
              text_length = cw_text(msg).length
              next msg unless text_length > max_chars

              structured = structured_tool_result?(content: content)
              # With no room even for a quoted ellipsis, an active JSON
              # result needs a lane that can take the entire tool response.
              next msg if structured && max_chars < 3 && block_given? && Legion::Settings[:llm][:tools][:preserve_active_json]

              text = trim_tool_result_content(content: content, max_chars: max_chars, original_length: text_length, structured: structured)
              preview = cw_with_content(msg, text)
              yield preview, msg if structured && block_given?
              preview
            end
          end

          # This projection is for dispatch only. Intake, attribution and
          # storage continue to use the unmodified request.
          def stored_dialogue(history:, state:, **)
            return [] unless dialogue_input?

            tool_answer = nil
            history.slice_after { |row| row[:role].to_s == 'assistant' && Array(row[:tool_calls]).empty? }.flat_map do |rows|
              previous = tool_answer
              tool_answer = nil
              start = rows.rindex { |row| row[:role].to_s == 'user' }
              unless start
                next [] unless previous && rows.one? && imported_answer_part?(previous:, row: rows.first, state:)

                tool_answer = rows.first
                next [Legion::Extensions::Llm::Canonical::Message.build(role: :assistant, content: tool_answer[:content])]
              end

              complete = rows.last[:role].to_s == 'assistant'
              notes = stored_notes(rows: complete ? rows.take(start) : rows, state: state, complete: complete)
              next notes unless complete

              exchange = stored_exchange(rows: rows.drop(start), state: state)
              tool_answer = rows.last if completed_mcp_round?(exchange:)
              notes + exchange
            end
          end
          private :stored_dialogue

          # A round can return several results, in any order. Only the last
          # complete batch can precede additional assistant text.
          def completed_mcp_round?(exchange:, **)
            return false unless exchange.size > 2

            action = exchange.rindex { |message| Array(message.tool_calls).any? }
            return false unless action

            results = exchange[(action + 1)...-1].to_h { |message| [message.tool_call_id, message] }
            exchange[action].tool_calls.all? do |call|
              result = results[call.id]
              call.source == :mcp && %i[success error].include?(call.status) &&
                result && result.name == call.name && result.text == call.result
            end
          end
          private :completed_mcp_round?

          # A replayed tool result can have several assistant items. An
          # unmarked note must not displace the answer that follows it.
          # Preserve their separate text without reviving generated retries.
          def imported_answer_part?(previous:, row:, state:, **)
            return false unless previous[:seq].is_a?(Integer) && row[:seq] == previous[:seq] + 1
            return false unless row[:conversation_id] && row[:conversation_id] == previous[:conversation_id] && row[:task_id] == previous[:task_id]

            # Only scoped requests load replay state before projection. An
            # unscoped request still needs its own existing input bindings.
            unless state
              key = Legion::LLM::Inference::Conversation.history_key(request: @request)
              return false unless key == row[:conversation_id]

              state = Legion::LLM::Inference::Conversation.replay_state(conversation_id: key)
            end
            position = state&.position_for(message_id: previous[:id])
            return false unless position && state.position_for(message_id: row[:id]) == position + 1

            [previous, row].all? do |item|
              next false unless item[:role] == :assistant && item[:content].is_a?(String)
              next false if item[:name] || item[:agent_id] || item[:sidechain] || item[:tool_call_id] || item[:curated] || Array(item[:tool_calls]).any?

              binding = state.binding_for(message_id: item[:id])
              binding[:origin] == :input && binding[:signature] == Legion::LLM::Inference::Conversation::ReplayState.legacy_signature(attributes: item)
            end
          end
          private :imported_answer_part?

          # Result-only deltas may continue a conversation without echoing
          # the caller's action. Retain independent prior speech, never
          # manufacture the missing action or qualify a GAIA handoff here.
          def dialogue_input?
            first = @request.messages.index { |message| message.role != :system }
            return false unless first
            return true if @request.messages[first].role == :user
            return false unless @request.history_mode == :delta

            rows = @request.messages.drop(first)
            # The verified submission identifies only the final human
            # message. It cannot authorize the preceding tool returns.
            if rows.first.role == :tool && rows.last.role == :user && @history_submission
              rows = rows[...-1]
              return false unless rows.all? { |row| (row.status == :created || row.status.to_s == 'completed') && !row.text.to_s.strip.empty? }
            end
            return false unless rows.last.role == :tool
            return complete_tool_rounds?(messages: rows) if rows.first.role == :assistant
            return false unless rows.all? { |row| row.role == :tool && !row.tool_call_id.to_s.strip.empty? && Array(row.tool_calls).empty? }

            rows.map(&:tool_call_id).uniq.size == rows.size
          end
          private :dialogue_input?

          # An attached item has its own explicit main-chain flag even
          # without an assistant answer. Ordinary consecutive user rows
          # also stay in order before the exchange that answered them.
          def stored_notes(rows:, state:, complete:, **)
            rows.reverse_each.take_while { |row| row[:role].to_s == 'user' }.reverse.filter_map do |row|
              next unless complete || row[:sidechain] == false
              next if row[:sidechain] || row[:agent_id] || row[:tool_call_id] || Array(row[:tool_calls]).any? || row[:content].nil?

              binding = state&.binding_for(message_id: row[:id])
              next if binding && (binding[:delivered_answer_id] || binding[:submission])

              Legion::Extensions::Llm::Canonical::Message.build(**row.slice(:role, :content, :name))
            end
          end
          private :stored_notes

          def stored_exchange(rows:, state:, **)
            return [] unless rows.all? { |row| %w[user assistant tool].include?(row[:role].to_s) && !row[:sidechain] && !row[:agent_id] }

            # Deletion and dedup can make unrelated rows adjacent.
            prompt = state&.binding_for(message_id: rows.first[:id])
            answer = state&.binding_for(message_id: rows.last[:id])
            return [] if prompt&.dig(:delivered_answer_id) && prompt[:delivered_answer_id] != rows.last[:id]
            return [] if answer&.dig(:delivered_prompt_id) && answer[:delivered_prompt_id] != rows.first[:id]

            messages = rows.map do |row|
              Legion::Extensions::Llm::Canonical::Message.build(**row.slice(:role, :content, :name, :tool_call_id, :tool_calls))
            end
            complete_dialogue?(messages: messages) ? messages : []
          end
          private :stored_exchange

          def complete_dialogue?(messages:, **)
            return false if [messages.first, messages.last].any? { |row| row.tool_call_id || Array(row.tool_calls).any? || row.content.nil? }

            complete_tool_rounds?(messages: messages[1...-1])
          end
          private :complete_dialogue?

          def complete_tool_rounds?(messages:, **)
            pending = {}
            messages.each do |message|
              if message.role == :tool
                call = pending.delete(message.tool_call_id)
                return false unless call && (!message.name || message.name == call.name) && Array(message.tool_calls).empty?

                next
              end
              return false unless message.role == :assistant && pending.empty? && !message.tool_call_id

              calls = Array(message.tool_calls)
              return false if calls.empty?

              calls.each do |call|
                return false if call.id.to_s.strip.empty? || pending.key?(call.id)

                pending[call.id] = call
              end
            end
            pending.empty?
          end
          private :complete_tool_rounds?

          def system_enrichments
            return @enrichments unless @stored_dialogue && @enrichments.key?('context:conversation_history')

            notes = @enrichments['context:conversation_history'].select { |row| row[:role].to_s == 'system' }
            @enrichments.merge('context:conversation_history' => notes)
          end
          private :system_enrichments

          def restore_delivered_tools(state:, history:, **)
            return unless state && !@incomplete_server_history && @request.messages.size >= 3

            refs = @request.metadata[:external_refs]
            previous = refs.is_a?(Hash) ? refs[:previous_response] : nil
            continuing = @request.history_mode == :delta && previous.is_a?(String) && !previous.strip.empty?
            linked = continuing && state.delivered_reply?(response_id: previous)
            repeated = continuing && @history_submission && state.delivered_answer&.dig(:submission) == @history_submission
            restore_confirmed_tools(state: state, history: history) if (@request.history_mode == :replay && @turn_origin) || linked || repeated
            @replayed_continuation = echoed_continuation?(state: state, linked: linked) if continuing
          end
          private :restore_delivered_tools

          def restore_confirmed_tools(state:, history:, **)
            progress = Set.new
            restored = state.restored_tool_messages(messages: @request.messages, history: history, accepted_progress: progress) do |signature, id|
              @replayed_tool_results ||= Hash.new(0)
              @replayed_tool_results[signature] += 1
              (@replayed_result_ids ||= Set.new) << id
            end
            @replayed_progress_ids = progress if progress.any?
            @request = @request.with(messages: restored) if restored && !restored.equal?(@request.messages)
          end
          private :restore_confirmed_tools

          # An incremental request sometimes echoes the exact reply it follows.
          # Do not mistake a real new delta for a replay based on one repeated line.
          def echoed_continuation?(state:, linked:, **)
            prior = journal_input[...-1]
            return false unless prior.size >= 2 && prior.first.role == :user && prior.last.role == :assistant && @request.messages.last.role == :user

            signatures = prior.map { |message| Legion::LLM::Inference::Conversation::ReplayState.signature(message: message) }
            matches = state.align(signatures: signatures, messages: prior)
            return false unless matches.size == prior.length

            answer = state.entries.fetch(matches.last.last)
            return false unless answer[:origin] == :generated
            return false if linked && !state.delivered_answer.equal?(answer)

            question = prior.rindex { |message| message.role == :user }
            prompt_position = matches.fetch(question).last
            if answer[:delivered_prompt_id]
              return state.active_answer(entry: answer).equal?(answer) &&
                     state.entries.fetch(prompt_position)[:message_id] == answer[:delivered_prompt_id]
            end

            # After a restart there may be no delivery proof. Exact copies of
            # the latest locally generated exchange can still be deduplicated
            # without giving that exchange any admission or delivery credit.
            state.entries.last.equal?(answer) && prompt_position + prior.length - question == state.entries.size
          end
          private :echoed_continuation?

          # Progress items remain on the submitted turn. The text-only history
          # must never turn one into an assistant answer on the next request.
          def journal_input
            @request.messages.reject { |message| message.role == :assistant && message.metadata.key?(:progress_item_id) }
          end
          private :journal_input

          def history_dedup_key(msg, pending:, **)
            role = msg.is_a?(Hash) ? (msg[:role] || msg['role']) : msg.role
            # Distinct actions can both have empty assistant text. Compare their
            # IDs, names and arguments, and keep results with their own calls.
            pending.clear unless role.to_s == 'tool'
            calls = msg.is_a?(Hash) ? (msg[:tool_calls] || msg['tool_calls']) : msg.tool_calls
            if role.to_s == 'tool' || (role.to_s == 'assistant' && Array(calls).any?)
              attributes = msg.to_h
              # Assistant rows can contain serialized tool calls. Compare
              # their canonical IDs and arguments without changing the journal.
              if calls.is_a?(Array) && calls.any?(Hash)
                calls = calls.map do |call|
                  next call unless call.is_a?(Hash) && (call[:id] || call['id']).is_a?(String)

                  Legion::Extensions::Llm::Canonical::ToolCall.from_hash(call)
                rescue ArgumentError => e
                  handle_exception(e, level: :warn, operation: :history_dedup_key)
                  call
                end
                attributes = attributes.merge(tool_calls: calls)
              end
              signature = Legion::LLM::Inference::Conversation::ReplayState.legacy_signature(attributes: attributes)
              if signature
                # A later round can reuse both a call ID and its displayed
                # result with different arguments. Match each result once.
                return [:tool, signature, pending.delete(attributes[:tool_call_id])] if role.to_s == 'tool'

                calls.each { |call| pending[call.id] = client_call_signature(calls: [call]) }
                return [:assistant, signature]
              end
            end

            content = msg.is_a?(Hash) ? (msg[:content] || msg['content']) : msg.content
            [role.to_s, Legion::LLM::Inference::ContextAccounting.content_text(content).to_s.strip]
          end
          private :history_dedup_key

          # Retain the original result for clients and tool replay checks.
          # Limit the projection after ID matching, leaving source rows and
          # the completed MCP transcript intact for clients and curation.
          def projected_history_results(history:, **)
            max_chars = Legion::Settings[:llm][:tools][:result_max_dispatch_chars]
            return history unless max_chars.positive?

            history.map do |row|
              next row unless row.is_a?(Hash) && row[:role].to_s == 'tool'

              content = Legion::LLM::Inference::ContextAccounting.content_text(row[:content])
              next row unless content.length > max_chars

              row.merge(content: trim_tool_result_content(content: content, max_chars: max_chars, original_length: content.length))
            end
          end
          private :projected_history_results

          def structured_tool_result?(content:, **)
            return false unless content.is_a?(String) && content.match?(/\A\s*[\[{]/)

            value = Legion::JSON.parse(content, symbolize_names: false)
            value.is_a?(Hash) || value.is_a?(Array)
          rescue Legion::JSON::ParseError => e
            log_tool_result_probe_failure(error: e, content: content)
            false
          end

          # A tool result that starts with [ or { is not guaranteed to be JSON, so a
          # failed probe is an expected outcome. Report once per interval through
          # the exception handler. The parser error retains the input and its
          # cause, so publish a fresh diagnostic without either.
          def log_tool_result_probe_failure(error:, content:, **)
            now = Time.now.to_i
            state = TOOL_RESULT_PROBE_LOG_STATE
            due = state[:mutex].synchronize do
              interval_elapsed = now - state[:last_logged_at] >= TOOL_RESULT_PROBE_LOG_INTERVAL_SECONDS
              state[:last_logged_at] = now if interval_elapsed
              interval_elapsed
            end
            return unless due

            diagnostic = Legion::JSON::ParseError.new('Tool result is not valid JSON')
            handle_exception(diagnostic, level: :warn, operation: :parse_tool_result_probe,
                                         error_class: error.class.name, content_length: content.length)
          end
          private :log_tool_result_probe_failure

          # A partial object could look authoritative after fields are dropped.
          # Send labelled excerpts as a JSON string instead. Measure the encoded
          # value so that escaped quotes, controls and Unicode fit the limit.
          def json_tool_preview(content:, max_chars:, original_length:, **)
            raise Legion::LLM::PipelineError.new('tools.result_max_dispatch_chars must allow at least three characters for a JSON preview', step: :tool_calls) if max_chars < 3

            notice = "[TRUNCATED: excerpts of #{original_length} chars]"
            head = content[0, max_chars]
            tail = content[-max_chars, max_chars]
            encode = lambda do |width|
              ending = width / 2
              Legion::JSON.dump("#{notice}\n#{head[0, width - ending]} … #{tail[-ending, ending]}")
            end
            return Legion::JSON.dump('…') if encode.call(0).length > max_chars

            overflow = (0..max_chars).bsearch { |width| encode.call(width).length > max_chars }
            encode.call(overflow - 1)
          end

          def trim_tool_result_content(content:, max_chars:, original_length:, structured: structured_tool_result?(content: content), **)
            return json_tool_preview(content: content, max_chars: max_chars, original_length: original_length) if structured

            suffix = "\n\n[TRUNCATED: showing first #{max_chars} of #{original_length} chars. " \
                     'If you need more content, make multiple smaller targeted requests ' \
                     '(e.g. read specific line ranges, grep for specific patterns, or request smaller sections).]'
            return "#{content[0, max_chars]}#{suffix}" if content.is_a?(String)

            blocks = content.is_a?(Array) ? content : [content]
            remaining = max_chars
            trimmed = blocks.filter_map do |block|
              next block unless block.text?
              next if remaining.zero?

              text = block.text.to_s
              kept = text[0, remaining]
              remaining -= kept.length
              next block if remaining.positive?

              block.with(text: "#{kept}#{suffix}")
            end
            content.is_a?(Array) ? trimmed : trimmed.first
          end

          def trim_oversized_tool_results(messages, &)
            result = trim_oversized_tool_results_pure(messages, &)
            trimmed_count = messages.zip(result).count { |before, after| before.content != after.content }
            if trimmed_count.positive?
              log.info do
                counts = Legion::LLM::Inference::ContextAccounting.text_reduction_counts(before_messages: messages, after_messages: result)
                "[llm][executor] action=trim_tool_results stripped #{counts[:chars_removed]} characters request_id=#{@request.id} " \
                  "trimmed=#{trimmed_count} max_chars=#{Legion::Settings[:llm][:tools][:result_max_dispatch_chars]} chars_removed=#{counts[:chars_removed]}"
              end
            end
            result
          end

          def last_user_message_index(messages)
            messages.rindex { |m| cw_role(m) == 'user' } || messages.size
          end

          def tool_result_message?(msg)
            cw_role(msg) == 'tool' || !cw_tool_call_id(msg).nil?
          end

          def empty_assistant_message?(msg)
            return false unless cw_role(msg) == 'assistant'

            content = cw_content(msg)
            has_content = if content.nil? || content.is_a?(String)
                            !content.to_s.strip.empty?
                          else
                            blocks = content.is_a?(Array) ? content : [content]
                            blocks.any? { |block| !block.text? || !block.text.to_s.strip.empty? }
                          end
            return false if has_content

            tool_calls = cw_tool_calls(msg)
            return false if tool_calls.is_a?(Array) && tool_calls.any?

            true
          end

          # G3: the pipeline message world is Canonical::Message — these are
          # plain member reads (the former Canonical-OR-Hash dual shape was
          # the split-world seam).
          def cw_role(msg)
            msg.role.to_s
          end

          def cw_content(msg)
            msg.content
          end

          def cw_text(msg)
            msg.text.to_s
          end

          def cw_tool_call_id(msg)
            msg.tool_call_id
          end

          def cw_tool_calls(msg)
            msg.tool_calls
          end

          def cw_with_content(msg, content)
            msg.with(content: content)
          end
        end
      end
    end
  end
end
