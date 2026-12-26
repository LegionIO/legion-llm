# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/json'

module Legion
  module LLM
    module Inference
      module NativeToolLoop
        include Legion::Logging::Helper

        # Tag-based markup some Qwen variants emit when a tool is selected via
        # the chat template instead of being returned through the tool_calls
        # field. Captures one block per tool call:
        #   <tool_use_name>NAME</tool_use_name>
        #   (<tool_use_parameter>KEY</tool_use_parameter>
        #    <tool_use_value>VALUE</tool_use_value>)+
        QWEN_TOOL_USE_RE = %r{
          <tool_use_name>(?<name>[^<]+)</tool_use_name>
          (?<body>(?:\s*<tool_use_parameter>[^<]+</tool_use_parameter>
                       \s*<tool_use_value>[^<]*</tool_use_value>)*)
        }mx
        QWEN_PARAM_RE = %r{
          <tool_use_parameter>(?<param>[^<]+)</tool_use_parameter>
          \s*<tool_use_value>(?<value>[^<]*)</tool_use_value>
        }mx

        # Leaked chat-template tool-call token some models (e.g. gemma via vLLM)
        # emit as literal text instead of the structured tool_calls field. One
        # block per tool call; captured live from the ledger (2026-07):
        #   <|tool_call>call:NAME{key:<|"|>value<|"|>,key2:<|"|>value2<|"|>}<tool_call|>
        # LEAKED_TOKEN_RE captures NAME + the raw {..} body; LEAKED_TOKEN_ARG_RE
        # walks the body as key:<|"|>value<|"|> pairs. The value capture is
        # non-greedy and terminated only by the <|"|> delimiter, so embedded
        # regular quotes and newlines (common in browser `code:` args) survive —
        # a gsub-to-quotes + parse-as-object approach would break on those.
        LEAKED_TOKEN_RE     = /<\|tool_call>call:(?<name>[^{]+?)(?<body>\{.*?\})<tool_call\|>/m
        LEAKED_TOKEN_ARG_RE = /(?<key>\w+):<\|"\|>(?<value>.*?)<\|"\|>/m

        private

        # A new lane continues this request after the last completed server
        # round. Only the assistant/tool suffix belongs in the checkpoint.
        def start_native_tool_loop
          progress = @native_tool_progress ||= { provider: @resolved_provider, generated: [], executed: {}, calls: 0, round: 0, failures: 0 }
          input = native_dispatch_messages.filter_map do |message|
            author = message.provider || progress[:provider]
            author.to_s == @resolved_provider.to_s ? message : transferable_message(message: message)
          end
          generated = progress[:generated].filter_map do |provider, message|
            provider == @resolved_provider ? message : transferable_message(message: message)
          end
          # Retain completed rounds only. A partially assembled batch must
          # never supply an assistant call without its results to history.
          @generated_tool_messages = generated
          @active_json_results = {}.compare_by_identity
          [input + native_result_previews(messages: generated), progress[:round], progress[:executed]]
        end

        # Only previews from the current execution can expand. Identical
        # results in a caller transcript or a previous turn stay bounded.
        def native_result_previews(messages:, **)
          trim_oversized_tool_results(messages) do |preview, original|
            @active_json_results[preview] = original if Legion::Settings[:llm][:tools][:preserve_active_json]
          end
        end

        def complete_native_tool_round!(messages:, results:, round:, **)
          progress = @native_tool_progress
          results.each do |entry|
            call = entry[:tool_call]
            key = tool_call_key(call.name, call.arguments)
            progress[:executed][key] = progress[:executed].fetch(key, 0) + 1
          end

          # Each round appends one canonical assistant followed by one result
          # per server call. Preserve IDs, failures and per-turn limits.
          completed = messages.last(results.size + 1)
          completed.each { |message| progress[:generated] << [@resolved_provider, message] }
          @generated_tool_messages.concat(completed)
          # The client, journal and retry checkpoint retain complete results.
          # The routing floor uses the smallest transferable continuation.
          # Check full results after folding the actual lane's instructions.
          projected = native_result_previews(messages: completed)
          messages[-completed.length, completed.length] = projected
          @router&.record_tool_round!(messages: projected.filter_map { |message| transferable_message(message: message) })
          progress[:round] = round
          failed = results.all? { |entry| entry[:result][:status] == :error }
          progress[:failures] = failed ? progress[:failures] + 1 : 0
        end

        # A new lane must see each completed public call and result. Remove
        # provider-bound reasoning without changing the original messages.
        def transferable_message(message:, **)
          return message unless message.role == :assistant

          content = message.content
          if content.is_a?(Array) || content.is_a?(Legion::Extensions::Llm::Canonical::ContentBlock)
            blocks = (content.is_a?(Array) ? content : [content]).filter_map do |block|
              block.with(metadata: transferable_metadata(metadata: block.metadata)) unless block.thinking?
            end
            content = content.is_a?(Array) ? blocks : blocks.first
          end
          calls = message.tool_calls&.map { |call| call.with(metadata: transferable_metadata(metadata: call.metadata)) }
          projected = message.with(content: strip_leading_thinking_content(content: content),
                                   tool_calls: calls, metadata: transferable_metadata(metadata: message.metadata))
          projected unless empty_assistant_message?(projected)
        end

        def transferable_metadata(metadata:, **)
          metadata.reject do |key, _value|
            %w[signature thinking reasoning reasoning_content redacted_thinking thinking_signature
               thought_signature reasoning_signature encrypted_content].include?(key.to_s)
          end
        end

        def execute_native_tool_loop
          messages, round, executed_calls = start_native_tool_loop
          max_rounds = Legion::Settings[:llm][:tools][:max_rounds]

          log.debug "[llm][executor] action=native_tool_loop.enter max_rounds=#{max_rounds} messages=#{messages.size}"

          while round <= max_rounds
            ensure_client_connected!
            @native_tool_loop_round = round
            result = dispatch_provider_request(capability: :chat, operation: :chat, messages: messages)
            return result.with(tool_calls: []) if incomplete_tool_stop?(result.stop_reason)

            tool_calls = extract_tool_calls(result)
            if tool_calls.empty?
              # Provider may have emitted tool arguments as plain text JSON
              # (common with vLLM/qwen when a tool choice is forced).
              # Try to synthesize a structured tool call from the text.
              tool_calls = maybe_synthesize_tool_call_from_content(result, round)
              if tool_calls.any?
                result = apply_synthesized_tool_calls(result, tool_calls)
                # apply_synthesized_tool_calls canonicalizes into result; re-read
                # the loop-local from the canonical result so the strict-accessor
                # loop never sees the synthesizers' plain Hashes.
                tool_calls = extract_tool_calls(result)
              end
            end
            if tool_calls.empty?
              log_native_tool_loop_result(result, round, action: :exit_no_tool_calls)
              log.debug "[llm][executor] action=native_tool_loop.complete rounds=#{round} reason=no_tool_calls"
              return result
            end
            # Split tool calls into LegionIO-executable and client-passthrough.
            # Execute LegionIO tools first; return only client tools to
            # the client at the end. This prevents sending LegionIO tool calls to
            # clients (Claude terminal, Codex) that can't execute them.
            legion_calls, client_calls = tool_calls.partition { |tc| !client_passthrough_tool_call?(tc) }

            if client_calls.any?
              passthrough_names = client_calls.map(&:name).join(',')
              log.info "[llm][native_tool_loop] action=client_passthrough_detected round=#{round} " \
                       "client_tools=#{passthrough_names} legion_executed_tools=#{legion_calls.map(&:name).join(',')}"
            end

            # Execute all LegionIO tools.
            unless legion_calls.empty?
              round += 1
              tool_names = legion_calls.map(&:name).join(',')
              log.debug "[llm][executor] action=native_tool_loop.round round=#{round} tool_count=#{legion_calls.size} tools=#{tool_names}"
              if round > max_rounds
                log.warn "[llm][native_tool_loop] action=max_rounds_exceeded max_rounds=#{max_rounds} last_tools=#{tool_names}"
                raise Legion::LLM::PipelineError, "tool loop exceeded #{max_rounds} rounds"
              end

              # Detect repeated tool calls before executing again.
              repeated = detect_repeated_tool_calls(legion_calls, executed_calls)
              if repeated.any?
                log.warn "[llm][native_tool_loop] action=repeated_tool_calls detected round=#{round} " \
                         "repeated=#{repeated.map(&:name).join(',')} total_calls=#{executed_calls.size}"
                # Preserve client handoffs without crediting skipped calls.
                return client_passthrough_tool_loop_result(result, client_calls, round)
              end

              execute, deferred = split_tool_calls_by_cap(legion_calls, round)
              return client_passthrough_tool_loop_result(result, client_calls, round) if execute.empty?

              messages << native_assistant_tool_message(result, legion_calls)
              round_results = []

              batch = execute.size > 1 ? {} : nil
              execute.each do |tool_call|
                ensure_client_connected!
                @native_tool_progress[:calls] += 1
                call_result = dispatch_native_tool_call(tool_call, round, batch: batch)
                round_results << { tool_call: tool_call, result: call_result }
                messages << native_tool_result_message(tool_call, call_result)
              end
              deferred.each do |tool_call|
                deferred_result = deferred_tool_call_result(tool_call)
                round_results << { tool_call: tool_call, result: deferred_result }
                messages << native_tool_result_message(tool_call, deferred_result)
              end

              consecutive_failures = complete_native_tool_round!(messages: messages, results: round_results, round: round)
              if consecutive_failures.positive?
                failed_names = round_results.map { |e| e[:tool_call].name }.join(',')
                log.warn "[llm][native_tool_loop] action=all_legion_executed_tools_failed round=#{round} " \
                         "consecutive_failures=#{consecutive_failures} tools=#{failed_names}"
                if consecutive_failures >= Legion::Settings[:llm][:tools][:consecutive_failure_limit]
                  log.warn "[llm][native_tool_loop] action=legion_tool_failure_loop_broken consecutive_failures=#{consecutive_failures}"
                  return client_passthrough_tool_loop_result(result, client_calls, round)
                end
              end
            end

            # The terminal provider result carries only client handoffs.
            # Dispatcher receipts supply completed server calls at response exit.
            return client_passthrough_tool_loop_result(result, client_calls, round) if client_calls.any?
          end
        ensure
          @native_tool_loop_round = nil
        end

        def execute_native_streaming_tool_loop(&)
          messages, round, executed_calls = start_native_tool_loop
          max_rounds = Legion::Settings[:llm][:tools][:max_rounds]

          log.debug "[llm][executor] action=native_streaming_tool_loop.enter max_rounds=#{max_rounds} messages=#{messages.size}"

          while round <= max_rounds
            ensure_client_connected!
            @native_tool_loop_round = round
            result = dispatch_tool_stream(messages: messages, &)
            return result.with(tool_calls: []) if incomplete_tool_stop?(result.stop_reason)

            tool_calls = extract_tool_calls(result)
            if tool_calls.empty?
              tool_calls = maybe_synthesize_tool_call_from_content(result, round)
              if tool_calls.any?
                result = apply_synthesized_tool_calls(result, tool_calls)
                # apply_synthesized_tool_calls canonicalizes into result; re-read
                # the loop-local from the canonical result so the strict-accessor
                # loop never sees the synthesizers' plain Hashes.
                tool_calls = extract_tool_calls(result)
              end
            end
            if tool_calls.empty?
              log_native_tool_loop_result(result, round, action: :stream_exit_no_tool_calls)
              log.debug "[llm][executor] action=native_streaming_tool_loop.complete rounds=#{round} reason=no_tool_calls"
              return result
            end
            legion_calls, client_calls = tool_calls.partition { |tc| !client_passthrough_tool_call?(tc) }

            if client_calls.any?
              passthrough_names = client_calls.map(&:name).join(',')
              log.info "[llm][native_tool_loop] action=client_passthrough_detected round=#{round} " \
                       "client_tools=#{passthrough_names} legion_executed_tools=#{legion_calls.map(&:name).join(',')}"
            end

            unless legion_calls.empty?
              round += 1
              tool_names = legion_calls.map(&:name).join(',')
              log.debug "[llm][native_tool_loop] action=native_streaming_tool_loop.round round=#{round} tool_count=#{legion_calls.size} tools=#{tool_names}"
              if round > max_rounds
                log.warn "[llm][native_tool_loop] action=max_rounds_exceeded max_rounds=#{max_rounds} last_tools=#{tool_names}"
                raise Legion::LLM::PipelineError, "tool loop exceeded #{max_rounds} rounds"
              end

              repeated = detect_repeated_tool_calls(legion_calls, executed_calls)
              if repeated.any?
                log.warn "[llm][native_tool_loop] action=repeated_tool_calls detected round=#{round} " \
                         "repeated=#{repeated.map(&:name).join(',')} total_calls=#{executed_calls.size}"
                return client_passthrough_tool_loop_result(result, client_calls, round)
              end

              execute, deferred = split_tool_calls_by_cap(legion_calls, round)
              return client_passthrough_tool_loop_result(result, client_calls, round) if execute.empty?

              messages << native_assistant_tool_message(result, legion_calls)
              round_results = []

              batch = execute.size > 1 ? {} : nil
              execute.each do |tool_call|
                ensure_client_connected!
                @native_tool_progress[:calls] += 1
                call_result = dispatch_native_tool_call(tool_call, round, batch: batch, &)
                round_results << { tool_call: tool_call, result: call_result }
                messages << native_tool_result_message(tool_call, call_result)
              end
              deferred.each do |tool_call|
                deferred_result = deferred_tool_call_result(tool_call)
                round_results << { tool_call: tool_call, result: deferred_result }
                messages << native_tool_result_message(tool_call, deferred_result)
              end

              consecutive_failures = complete_native_tool_round!(messages: messages, results: round_results, round: round)
              if consecutive_failures.positive?
                failed_names = round_results.map { |e| e[:tool_call].name }.join(',')
                log.warn "[llm][native_tool_loop] action=all_legion_executed_tools_failed round=#{round} " \
                         "consecutive_failures=#{consecutive_failures} tools=#{failed_names}"
                if consecutive_failures >= Legion::Settings[:llm][:tools][:consecutive_failure_limit]
                  log.warn "[llm][native_tool_loop] action=legion_tool_failure_loop_broken consecutive_failures=#{consecutive_failures}"
                  return client_passthrough_tool_loop_result(result, client_calls, round)
                end
              end
            end

            return client_passthrough_tool_loop_result(result, client_calls, round) if client_calls.any?
          end
        ensure
          @native_tool_loop_round = nil
        end

        # REMOVED: execute_native_responses_tool_loop and responses_tool_loop_body
        # N×N LAW: only one canonical tool loop (execute_native_tool_loop and
        # execute_native_streaming_tool_loop) that dispatches via
        # dispatch_provider_request(capability: :chat/:stream).
        # The API namespace translator converts Responses API format to canonical;
        # the provider adapter handles the wire format internally.

        # The host owns the request lifetime. Never infer a disconnect from
        # model latency or use a probe supplied in client data.
        def ensure_client_connected!
          return unless @client_closed&.call == true

          log.info("[llm][native_tool_loop] action=client_disconnected round=#{@native_tool_progress[:round]} calls=#{@native_tool_progress[:calls]}")
          raise Legion::LLM::PipelineError.new('Client disconnected before dispatch', step: :tool_calls)
        end

        # The checkpoint survives a lane retry. Count attempted server calls,
        # including errors, but never deferred work or client-owned actions.
        def split_tool_calls_by_cap(tool_calls, round)
          max_per_turn = Legion::Settings[:llm][:tools][:max_calls_per_turn]
          return [tool_calls, []] unless max_per_turn.positive?

          used = @native_tool_progress[:calls]
          remaining = [max_per_turn - used, 0].max
          return [tool_calls, []] if tool_calls.size <= remaining

          log.warn "[llm][native_tool_loop] action=cap_per_turn round=#{round} " \
                   "requested=#{tool_calls.size} attempted=#{used} limit=#{max_per_turn} deferred=#{tool_calls.size - remaining}"
          [tool_calls.first(remaining), tool_calls.drop(remaining)]
        end

        def log_native_tool_loop_result(result, round, action:)
          log.debug do
            result_text = result.text.to_s
            result_thinking = result.thinking&.content.to_s
            "[llm][native_tool_loop] action=#{action} round=#{round} " \
              "result_text_length=#{result_text.length} result_text=#{result_text.inspect} " \
              "thinking_length=#{result_thinking.length} " \
              "thinking_preview=#{result_thinking[0, Legion::Settings[:llm][:tools][:thinking_log_chars]].inspect} " \
              "stop_reason=#{result.stop_reason}"
          end
        end

        def deferred_tool_call_result(tool_call)
          {
            status:      :error,
            result:      "Tool call deferred: the server call limit for this turn has been reached. Please retry #{tool_call.name} on your next turn.",
            duration_ms: 0
          }
        end

        def native_tool_prefs
          choice = @request.tool_choice
          calls = nil

          if choice.is_a?(Hash)
            normalized = choice.transform_keys { |key| key.respond_to?(:to_sym) ? key.to_sym : key }
            mode = normalized[:choice] || normalized[:mode] || normalized[:type]
            mode_sym = mode.respond_to?(:to_sym) ? mode.to_sym : nil
            choice = if %i[tool function named].include?(mode_sym) && normalized[:name]
                       normalized[:name]
                     else
                       mode
                     end
            calls = normalized[:calls]
          end

          prefs = {}
          normalized_choice = choice ? normalize_native_tool_choice(choice) : nil
          normalized_choice = :required if @request.tool_choice_mode.to_s == 'any'
          if normalized_choice.to_s == 'auto'
            explicit_choice = explicit_native_tool_choice
            if explicit_choice && @native_tool_loop_round.to_i.zero?
              log.info "[llm][native_tool_loop] action=tool_choice_forced forced_tool=#{explicit_choice} provider=#{@resolved_provider}"
              normalized_choice = explicit_choice
            end
          elsif native_named_tool_choice_completed?(choice: normalized_choice)
            normalized_choice = :auto
          end
          prefs[:choice] = normalized_choice if normalized_choice
          prefs[:calls] = calls if calls
          log.debug "[llm][native_tool_loop] action=tool_prefs_resolved choice=#{prefs[:choice] || 'none'} calls=#{prefs[:calls] || 'none'}" unless prefs.empty?
          prefs.empty? ? nil : prefs
        end

        def native_named_tool_choice_completed?(choice:)
          return false if choice.nil? || %w[auto none].include?(choice.to_s)

          name = choice.to_s
          any_tool = %w[required any].include?(@request.tool_choice_mode.to_s)
          @pending_tool_history_mutex.synchronize do
            @pending_tool_history.any? do |entry|
              call = entry[:typed_call]
              call && (any_tool || call.name == name) && call.source && call.source != :client &&
                !call.result.nil? && (call.success? || call.error?)
            end
          end
        end

        def normalize_native_tool_choice(choice)
          if choice.is_a?(String) && !@request.tools_disabled?
            assigned = registry_tool_snapshot.fetch(:names)[choice]
            return assigned if assigned
          end
          if choice.to_s.length > Legion::LLM::Types::TOOL_NAME_MAX_LENGTH
            name = Legion::LLM::Types::ToolDefinition.sanitize_tool_name(choice)
            return name if native_dispatch_tools.key?(name.to_sym)
          end
          return choice if choice.is_a?(Symbol)

          choice.to_s
        end

        # L8 behavior contract: for providers that declare the
        # forced_tool_choice capability, a word-boundary mention of a known
        # tool name in the latest user text (within
        # explicit_choice_max_chars) deterministically forces tool_choice to
        # that tool on round 0 — mentioning the word "bash" in prose forces
        # the bash tool. This is a request-shaping workaround for providers
        # that only emit structured tool calls when a tool choice is forced;
        # it is not a routing decision. Gated by llm.tools.explicit_tool_choice.
        def explicit_native_tool_choice
          # Pre-routing state (directly-constructed executor) has no resolved
          # provider — with no provider there is no capability to check, so
          # explicit choice is unavailable. Registry.for requires a provider
          # name; nil is a caller defect, not a lookup miss.
          return if @resolved_provider.nil?

          return unless Legion::Settings[:llm][:tools][:explicit_tool_choice] == true

          ext = Call::Registry.for(@resolved_provider, instance: @resolved_instance)
          return unless ext.respond_to?(:translator) && ext.translator.respond_to?(:capabilities) &&
                        ext.translator.capabilities[:forced_tool_choice]

          text = latest_user_text.to_s.downcase
          return if text.empty? || text.length > Legion::Settings[:llm][:tools][:explicit_choice_max_chars]

          match = native_dispatch_tools.keys.map(&:to_s).sort_by { |tool_name| -tool_name.length }.find do |tool_name|
            explicit_tool_name_mentioned?(text, tool_name)
          end
          log.info "[llm][native_tool_loop] action=explicit_tool_choice_matched tool=#{match} text_length=#{text.length}" if match
          match
        end

        def explicit_tool_name_mentioned?(text, tool_name)
          explicit_tool_name_candidates(tool_name).any? do |candidate|
            text.match?(/(?<![[:alnum:]_-])#{Regexp.escape(candidate)}(?![[:alnum:]_-])/)
          end
        end

        def explicit_tool_name_candidates(tool_name)
          normalized_name = tool_name.to_s.downcase
          [
            normalized_name,
            normalized_name.tr('_-', ' '),
            normalized_name.tr('_', '-'),
            normalized_name.tr('-', '_')
          ].reject(&:empty?).uniq
        end

        # G3: pipeline messages are Canonical::Message — the last user
        # message's text is the canonical .text member (no dual-shape read).
        def latest_user_text
          message = Array(@request.messages).reverse.find { |msg| msg.role.to_s == 'user' }
          message&.text.to_s
        end

        # When the provider's response carries tool-call intent in plain text
        # rather than the structured tool_calls field, synthesize a structured
        # tool call so downstream translators emit the correct client-native
        # shape. Four formats are recognized (in order):
        #   1. forced-choice JSON args (vLLM with tool_choice forcing a tool):
        #      result text starts with `{"` and parses to a Hash.
        #   2. Qwen tag markup (no forced choice required):
        #      <tool_use_name>NAME</tool_use_name>...<tool_use_value>VAL</tool_use_value>
        #      The named tool must be in native_dispatch_tools.
        #   3. Qwen single-tag form (live capture from qwen3.6-27b 2026-06):
        #      <TOOL>arg-string</TOOL> — only synthesizable when the named
        #      tool's schema declares a single required string param.
        #   4. Leaked chat-template token (gemma via vLLM, live capture 2026-07):
        #      <|tool_call>call:NAME{key:<|"|>value<|"|>,...}<tool_call|>
        #      The named tool must be in native_dispatch_tools.
        #
        # NONDETERMINISM NOTE: qwen3.6-27b also frequently emits plain
        # narrative text (e.g. "Running `ls -la`...") with NO recoverable
        # markup. Those runs return [] and the cell fails — the synthesizer
        # cannot invent structure that isn't there.
        #
        # Returns an array of synthesized tool call hashes. Does NOT mutate the
        # result — the caller rebuilds the canonical response if synthesis occurs.
        def maybe_synthesize_tool_call_from_content(result, round)
          return [] if native_dispatch_tools.empty?

          text = result_text_for_synthesis(result)
          return [] if text.empty?

          forced = synthesize_forced_choice_tool_call(text, round)
          return forced if forced.any?

          markup = synthesize_qwen_markup_tool_call(text, round)
          return markup if markup.any?

          single_tag = synthesize_qwen_single_tag_tool_call(text, round)
          return single_tag if single_tag.any?

          synthesize_leaked_token_tool_call(text, round)
        end

        # Pattern 4. Parse leaked chat-template tokens
        # (<|tool_call>call:NAME{key:<|"|>value<|"|>,...}<tool_call|>) into
        # structured tool calls. Supports multiple tokens in one blob. Only
        # synthesizes calls whose NAME is a known native tool; unknown names are
        # skipped (the response surfaces as text). Arguments are always strings —
        # that is all the token encodes.
        def synthesize_leaked_token_tool_call(text, round)
          synthesized = text.scan(LEAKED_TOKEN_RE).filter_map do |name, body|
            name = name.to_s.strip
            next if name.empty? || lookup_native_tool_definition(name).nil?

            arguments = body.to_s.scan(LEAKED_TOKEN_ARG_RE).each_with_object({}) do |(key, value), acc|
              acc[key.to_s.strip] = value.to_s
            end
            { id: "call_#{SecureRandom.hex(10)}", name: name, arguments: arguments }
          end
          return [] if synthesized.empty?

          log.info "[llm][native_tool_loop] action=synthesized_tool_call source=leaked_token round=#{round} " \
                   "count=#{synthesized.size} tools=#{synthesized.map { |s| s[:name] }.join(',')}"
          synthesized
        end

        def synthesize_forced_choice_tool_call(text, round)
          tool_prefs = native_tool_prefs
          return [] unless tool_prefs

          forced_name = tool_prefs[:choice]
          return [] unless forced_name && native_dispatch_tools.key?(forced_name)
          return [] unless text.start_with?('{"')

          parsed = nil
          begin
            parsed = Legion::JSON.parse(text, symbolize_names: false)
          rescue Legion::JSON::ParseError, StandardError => e
            log.warn "[llm][native_tool_loop] action=synthesize_tool_call failed parse round=#{round} error=#{e.message}"
            return []
          end
          return [] unless parsed.is_a?(Hash) && !parsed.empty?

          synthesized = [{
            id:        "call_#{SecureRandom.hex(10)}",
            name:      forced_name.to_s,
            arguments: parsed
          }]
          log.info "[llm][native_tool_loop] action=synthesized_tool_call source=forced_choice round=#{round} " \
                   "tool=#{forced_name} arg_keys=#{parsed.keys.join(',')}"
          synthesized
        end

        def synthesize_qwen_markup_tool_call(text, round)
          match = text.match(QWEN_TOOL_USE_RE)
          return [] unless match

          name = match[:name].to_s.strip
          return [] if name.empty?
          return [] unless native_dispatch_tools.key?(name) || native_dispatch_tools.key?(name.to_sym)

          arguments = match[:body].to_s.scan(QWEN_PARAM_RE).each_with_object({}) do |(key, value), acc|
            acc[key.to_s.strip] = value.to_s
          end

          synthesized = [{
            id:        "call_#{SecureRandom.hex(10)}",
            name:      name,
            arguments: arguments
          }]
          log.info "[llm][native_tool_loop] action=synthesized_tool_call source=qwen_markup round=#{round} " \
                   "tool=#{name} arg_keys=#{arguments.keys.join(',')}"
          synthesized
        end

        # Single-tag qwen form: <TOOL>arg-string</TOOL> with no parameter
        # markup. Only synthesizes when the named tool is in
        # native_dispatch_tools AND its parameter schema declares exactly one
        # required string param — that's the only case where the wrapped
        # text has an unambiguous home. Otherwise returns []; the caller
        # surfaces the response as plain text.
        def synthesize_qwen_single_tag_tool_call(text, round)
          stripped = text.strip
          # Tag-name body matches a tool name; trailing punctuation
          # ([:.,!?]*) is tolerated — qwen has emitted both
          # `<bash>...</bash>` and `<bash:>...</bash:>` variants in live
          # runs (codex/vllm tool_call multi-turn captures, 2026-06-12).
          # The closing punctuation must match the opening.
          single_tag_re = %r{\A<([A-Za-z_][A-Za-z0-9_]*)([[:punct:]]*)>(.*)</\1\2>\z}m
          match = stripped.match(single_tag_re)
          return [] unless match

          name = match[1].to_s
          inner = match[3].to_s
          tool_def = lookup_native_tool_definition(name)
          return [] if tool_def.nil?

          single_required = single_required_string_param(tool_def)
          return [] if single_required.nil?

          synthesized = [{
            id:        "call_#{SecureRandom.hex(10)}",
            name:      name,
            arguments: { single_required => inner }
          }]
          log.info "[llm][native_tool_loop] action=synthesized_tool_call source=qwen_single_tag round=#{round} " \
                   "tool=#{name} param=#{single_required}"
          synthesized
        end

        # Look up a tool definition in native_dispatch_tools by name; tries
        # both string and symbol keys since the executor stores symbols but
        # the synthesizer may receive either.
        def lookup_native_tool_definition(name)
          native_dispatch_tools[name] || native_dispatch_tools[name.to_sym]
        end

        # Returns the param name if the tool schema declares exactly ONE
        # required parameter that is a string. Otherwise nil.
        def single_required_string_param(tool_def)
          parameters = tool_def_parameters(tool_def)
          return nil unless parameters.is_a?(Hash)

          required = parameters[:required] || parameters['required']
          return nil unless required.is_a?(Array) && required.size == 1

          name = required.first.to_s
          properties = parameters[:properties] || parameters['properties']
          return nil unless properties.is_a?(Hash)

          prop = properties[name.to_sym] || properties[name]
          return nil unless prop.is_a?(Hash)

          type = prop[:type] || prop['type']
          type.to_s == 'string' ? name : nil
        end

        def tool_def_parameters(tool_def)
          if tool_def.respond_to?(:parameters)
            tool_def.parameters
          elsif tool_def.is_a?(Hash)
            tool_def[:parameters] || tool_def['parameters']
          end
        end

        # G3: the loop's result is the canonical provider response — the
        # synthesis text is the .text member (the Hash-index fallback was the
        # split-world seam).
        def result_text_for_synthesis(result)
          result.text.to_s.strip
        end

        # Apply synthesized tool calls to the canonical response (immutably,
        # via .with). Synthesized calls arrive as Hashes from the text
        # synthesizers and canonicalize to Canonical::ToolCall here (Data#with
        # does not normalize).
        def apply_synthesized_tool_calls(result, tool_calls)
          canonical_calls = Array(tool_calls).map do |tc|
            if tc.is_a?(Legion::Extensions::Llm::Canonical::ToolCall)
              tc
            else
              Legion::Extensions::Llm::Canonical::ToolCall.build(
                id:        tc[:id],
                name:      tc[:name].to_s,
                arguments: tc[:arguments] || {}
              )
            end
          end

          result.with(
            text:        '',
            tool_calls:  canonical_calls,
            stop_reason: :tool_use
          )
        end

        # Detect tool calls that have already been executed in a previous round
        # of this loop. Returns the subset of tool_calls that are repeats.
        def detect_repeated_tool_calls(tool_calls, executed_calls)
          tool_calls.select do |tc|
            call_key = tool_call_key(tc.name, tc.arguments)
            executed_calls.key?(call_key)
          end
        end

        # Different providers may serialize the same object in a different
        # order or use string instead of symbol keys. Compare detached values
        # with normal Hash equality, preserving array order and scalar types.
        def tool_call_key(name, args)
          [name, Legion::JSON.load(Legion::JSON.dump(args))].freeze
        end

        # A failed or truncated provider round cannot authorize actions,
        # including those synthesized from its text. Keep earlier receipts.
        def incomplete_tool_stop?(reason)
          %i[error max_tokens content_filter].include?(reason)
        end

        # The provider accumulator can collapse two declarations under one
        # ID. Inspect their wire indices before dispatch, while continuing
        # to forward valid argument fragments immediately.
        def dispatch_tool_stream(messages:, &block)
          declarations = {}
          ambiguous = false
          interrupted = nil
          closed = false
          consumer = lambda do |chunk|
            next if ambiguous || closed
            next block.call(chunk) unless chunk.is_a?(Legion::Extensions::Llm::Canonical::Chunk)
            raise Legion::LLM::PipelineError.new('Only server tool execution can report progress', step: :tool_calls) if chunk.tool_progress?

            if interrupted
              # Some providers attach the stop to a delta before the final
              # usage and done chunks. Only the original stop is authoritative.
              if chunk.done?
                closed = true
                block.call(chunk.with(stop_reason: interrupted))
              elsif chunk.usage?
                block.call(chunk)
              end
            elsif chunk.error? || incomplete_tool_stop?(chunk.stop_reason)
              interrupted = chunk.error? ? :error : chunk.stop_reason
              closed = chunk.done? || chunk.error?
              block.call(chunk) unless chunk.tool_call_delta?
            elsif chunk.tool_call_delta? && @request.tools_disabled?
              # Withhold unrequested fragments. A later truncation marker
              # still owns the terminal reason and any measured usage.
              @native_tool_progress[:unexpected_tool] = true
            elsif @native_tool_progress[:unexpected_tool]
              block.call(chunk) if chunk.usage?
            elsif conflicting_tool_fragment?(chunk, declarations)
              ambiguous = true
            else
              block.call(chunk)
            end
          end
          result = dispatch_provider_request(capability: :stream, operation: :chat, messages: messages, stream_block: consumer)
          return result.with(stop_reason: interrupted) if interrupted
          return result if incomplete_tool_stop?(result.stop_reason)

          ensure_tools_enabled! if @native_tool_progress[:unexpected_tool]
          raise Legion::LLM::PipelineError.new('Ambiguous tool call ID in stream', step: :tool_calls) if ambiguous

          result
        end

        def conflicting_tool_fragment?(chunk, declarations)
          return false unless chunk.tool_call_delta? && chunk.tool_call

          fragment = chunk.tool_call.to_h
          id = fragment[:id] || fragment['id']
          return false if id.nil?
          return true unless id.is_a?(String) && !id.strip.empty?

          name = fragment[:name] || fragment['name']
          index = fragment[:index] || fragment['index'] || chunk.block_index
          previous = declarations[id] ||= {}
          return true if index && previous[:index] && index != previous[:index]
          return true if name && previous[:name] && name != previous[:name]

          previous[:name] ||= name
          previous[:index] ||= index
          false
        end

        def ensure_tools_enabled!(**)
          return unless @request.tools_disabled?

          raise Legion::LLM::PipelineError.new('Provider returned a tool call while tools were disabled', step: :tool_calls)
        end

        # IDs belong to one provider round. Reuse in a later exchange is
        # legal, but a duplicate in this batch has no unambiguous owner.
        def extract_tool_calls(result)
          calls = result.tool_calls.to_a
          ensure_tools_enabled! unless calls.empty?
          ids = {}
          calls.each do |call|
            raise Legion::LLM::PipelineError.new('Invalid or duplicate tool call ID', step: :tool_calls) unless call.id.is_a?(String) && !call.id.strip.empty? && !ids.key?(call.id)

            ids[call.id] = true
          end
          calls
        end

        def normalize_native_tool_calls(tool_calls)
          Array(tool_calls).filter_map do |tool_call|
            normalized = normalize_native_tool_call(tool_call)
            next if normalized[:name].to_s.empty?

            normalized
          end
        end
      end
    end
  end
end
