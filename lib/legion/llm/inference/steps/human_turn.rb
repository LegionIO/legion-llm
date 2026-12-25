# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module LLM
    module Inference
      module Steps
        # Preserve the boundary of a user submission before a dialect translator
        # can discard media, tool results or a trailing non-message item.
        module HumanTurn
          include Legion::Logging::Helper

          Origin = ::Data.define(:digest, :submission, :reply, :conversation, :screened, :plain_text, :history, :client_request, :server_blocks)
          ToolResults = ::Data.define(:conversation, :ids, :screened, :prompt, :client_request)
          private_constant :Origin, :ToolResults

          NON_HUMAN_HEADERS = %w[HTTP_X_OPENAI_SUBAGENT HTTP_X_CLAUDE_CODE_AGENT_ID HTTP_X_CLAUDE_CODE_PARENT_AGENT_ID
                                 HTTP_X_LEGION_AGENT_ID HTTP_X_LEGION_PARENT_AGENT_ID].freeze
          EXCLUSIONS = %i[quoted forwarded document attachment attachments generated regenerated system_generated replay replayed sensitive
                          tool_call_id tool_result tool_calls function_call background sidechain internal agent agent_id subagent parent_agent_id
                          task_id test contains_phi contains_pii human_turn].freeze
          NESTED_FIELDS = %i[caller classification metadata client_metadata context extra].freeze
          private_constant :NON_HUMAN_HEADERS, :EXCLUSIONS, :NESTED_FIELDS

          class << self
            include Legion::Logging::Helper

            # Only the native adapters can identify DaemonChat's envelope.
            # A supplied request ID, when present, spans its tool rounds.
            def native_origin(body:, env:, **)
              return {} unless body.is_a?(Hash) && body[:messages].is_a?(Array)

              current = body[:messages].last
              return {} unless current.is_a?(Hash) && %w[user tool].include?(current[:role].to_s)

              screen_origin(body: body, env: env, current: current, conversation: body[:conversation_id], block_separator: '', client_request: chat_request(body: body))
            end

            # Only a trusted adapter can build an Origin. It holds a digest
            # of the new text and a request-only lazy view of prior messages.
            # The executor removes it from metadata and consumes it once.
            def origin(body:, env:, current:, conversation: body.is_a?(Hash) ? body[:conversation_id] : nil, block_separator: '', **)
              screen_origin(body: body, env: env, current: current, conversation: conversation, block_separator: block_separator)
            end

            private

            def screen_origin(body:, env:, current:, conversation:, block_separator:, client_request: nil, **)
              return {} unless current && body.is_a?(Hash)
              return {} if NON_HUMAN_HEADERS.any? { |key| env[key] } || env['HTTP_X_APP'] == 'cli-bg'

              # DaemonChat marks its tool round internal. This exact caller
              # can only return results for a previously admitted CLI turn.
              if client_request && body[:caller][:source] == 'internal'
                return {} unless current.is_a?(Hash) && current[:role].to_s == 'tool'
                return {} if excluded?(fields: body.except(:caller))

                return tool_results(body: body, env: env, current: current, conversation: conversation, block_separator: block_separator, client_request: client_request)
              end
              return {} if excluded?(fields: body)

              text = original_text(current: current, block_separator: block_separator)
              unless text.is_a?(String) && text.valid_encoding? && !text.strip.empty?
                return tool_results(body: body, env: env, current: current, conversation: conversation, block_separator: block_separator)
              end

              occurrence = codex_occurrence(body: body, env: env, conversation: conversation)
              return {} if occurrence == false

              reply = body[:in_reply_to] || body[:previous_response_id]
              sessions = [conversation, env['HTTP_THREAD_ID'], env['HTTP_SESSION_ID'], env['HTTP_X_CLAUDE_CODE_SESSION_ID'],
                          body[:conversation_id], body[:conversation]]
              references = [env['HTTP_IDEMPOTENCY_KEY'], body[:idempotency_key], occurrence, (current[:id] if current.is_a?(Hash)),
                            body[:request_id], env['HTTP_X_CLIENT_REQUEST_ID']]
              submission = references.compact.find { |id| !sessions.include?(id) }
              return {} unless [conversation, submission, reply].compact.all? { |id| id.is_a?(String) && !id.strip.empty? }

              items = body.values_at(:messages, :input).find { |rows| rows.is_a?(Array) && rows.last.equal?(current) }
              { human_turn: Origin.new(digest: Digest::SHA256.hexdigest(text).freeze, submission: submission&.dup&.freeze,
                                       reply: reply&.dup&.freeze, conversation: conversation&.dup&.freeze,
                                       server_blocks: server_blocks?(message: items&.at(-2)),
                                       history: prior_messages(items: items, block_separator: block_separator), client_request: client_request,
                                       screened: !defined?(Legion::Gaia.excluded_turn?).nil?, plain_text: plain_text_reply?(body: body)) }
            end

            # An incomplete Messages exchange must not look like a plain
            # assistant answer after a translator omits unmatched blocks.
            def server_blocks?(message:, **)
              return false unless message.is_a?(Hash) && message[:role].to_s == 'assistant' && message[:content].is_a?(Array)

              message[:content].any? { |block| block.is_a?(Hash) && %w[server_tool_use server_tool_result].include?(block[:type].to_s) }
            end

            def chat_request(body:, **)
              caller = body[:caller]
              return unless caller.is_a?(Hash) && caller.size == 2 && caller[:client] == 'legion-chat' && %w[cli internal].include?(caller[:source])

              id = body[:request_id]
              return unless id.nil? || (id.is_a?(String) && !id.strip.empty?)

              [caller[:client].dup.freeze, id&.dup&.freeze].freeze
            end

            # A pure set of client results is never a human submission. Keep
            # only the raw IDs so translation cannot hide a mixed user item.
            def tool_results(body:, env:, current:, conversation:, block_separator:, client_request: nil, **)
              return {} unless current.is_a?(Hash) && conversation.is_a?(String) && !conversation.strip.empty?
              return {} unless defined?(Legion::Gaia.excluded_turn?) && plain_text_reply?(body: body)

              items = body.values_at(:messages, :input).find { |rows| rows.is_a?(Array) && rows.last.equal?(current) }
              return {} unless items

              ids = []
              items.reverse_each do |item|
                break unless item.is_a?(Hash)

                parts = item[:content]
                if item[:role].to_s == 'tool'
                  ids << item[:tool_call_id]
                elsif item[:type].to_s == 'function_call_output' && !item[:role]
                  ids << item[:call_id]
                elsif item[:role].to_s == 'user' && parts.is_a?(Array) && parts.any? && parts.all? { |part| part.is_a?(Hash) && part[:type].to_s == 'tool_result' }
                  return {} if parts.any? { |part| excluded?(fields: part) }

                  ids.concat(parts.reverse_each.map { |part| part[:tool_use_id] })
                else
                  break
                end
                return {} if excluded?(fields: item.except(:role, :tool_call_id))
              end
              return {} if ids.empty? || ids.uniq.size != ids.size || ids.any? { |id| !id.is_a?(String) || id.strip.empty? }
              return {} if codex_occurrence(body: body, env: env, conversation: conversation) == false

              prompt = tool_prompt(items: items, block_separator: block_separator)
              { tool_return: ToolResults.new(conversation: conversation.dup.freeze, ids: ids.reverse.map { |id| id.dup.freeze }.freeze,
                                             screened: true, prompt: prompt, client_request: client_request) }
            end

            def tool_prompt(items:, block_separator:, **)
              lambda do
                items.reverse_each do |row|
                  return nil unless row.is_a?(Hash) && !excluded?(fields: row.except(:role, :tool_call_id, :tool_calls))

                  parts = row[:content]
                  return nil if parts.is_a?(Array) && parts.any? { |part| excluded?(fields: part) }
                  next unless row[:role].to_s == 'user'
                  next if parts.is_a?(Array) && parts.all? { |part| part.is_a?(Hash) && part[:type].to_s == 'tool_result' }

                  return original_text(current: row, block_separator: block_separator)
                end
                nil
              end.freeze
            end

            # Some dialects retain the output constraint only on the wire.
            # Keep this as a veto even if translation omits the format.
            def plain_text_reply?(body:)
              return false if body[:schema] || body[:json_schema]

              choice = body[:tool_choice]
              choice = choice[:type] || choice[:mode] if choice.is_a?(Hash)
              return false if choice && !%w[auto none].include?(choice.to_s)

              formats = body.values_at(:response_format, :output_format)
              %i[text output_config].each do |key|
                next unless body[key]
                return false unless body[key].is_a?(Hash)

                formats << body[key][:format]
              end
              formats.compact.all? { |format| (format.is_a?(Hash) ? format[:type] : format).to_s == 'text' }
            end

            # Codex repeats the thread ID as its client request ID. Its turn
            # ID can distinguish submissions within the same thread. It never
            # identifies a person, a parent request or a delivery.
            def codex_occurrence(body:, env:, conversation:)
              client = body[:client_metadata]
              copies = [env['HTTP_X_CODEX_TURN_METADATA'], (client[:'x-codex-turn-metadata'] if client.is_a?(Hash))].compact.uniq
              return if copies.empty?
              return false unless body.key?(:input) && !body.key?(:messages) && conversation == env['HTTP_THREAD_ID']

              session = env['HTTP_SESSION_ID']
              return false unless [conversation, session].all? { |value| value.is_a?(String) && !value.strip.empty? }

              turns = copies.map do |raw|
                return false unless raw.is_a?(String)

                data = Legion::JSON.load(raw)
                return false unless data.is_a?(Hash) && data[:thread_id] == conversation && data[:session_id] == session
                return false if data.values_at(:subagent_kind, :parent_thread_id, :parent_turn_id, :subagent_header, :agent_name).any?
                return false if data[:request_kind] && data[:request_kind] != 'turn'
                return false if data[:turn_trigger] && !%w[user user_input].include?(data[:turn_trigger])
                return false if excluded?(fields: data)

                data[:turn_id]
              end
              turn = turns.first
              return false unless turns.uniq.one? && turn.is_a?(String) && !turn.strip.empty? && ![conversation, session].include?(turn)

              Digest::SHA256.hexdigest(Legion::JSON.dump(['turn', session, conversation, turn]))
            rescue Legion::JSON::ParseError => e
              # ParseError retains the payload in data and the parser error in
              # cause. Async logging must never queue either of those values.
              failure = e.class.new('Invalid turn metadata')
              failure.set_backtrace(e.backtrace)
              handle_exception(failure, level: :warn, operation: :read_turn_metadata)
              false
            end

            # Recheck the original flags only if the host requests context.
            # A translator can otherwise turn a mixed tool result into a user
            # message or discard a private flag. Never capture the Rack env.
            def prior_messages(items:, block_separator:, **)
              return unless items && items.size > 1
              # Chat and Responses lift inline instructions into the system
              # prompt. A single question still uses the verified local dialogue.
              return if items[...-1].all? { |item| instruction_message?(item: item) }

              lambda do |cold_human: false, verified_progress: nil, **|
                # A cold request must never search through tool or hidden
                # rows for a plausible earlier question.
                rows = cold_human ? items.last(3) : items
                rows.reverse_each.lazy.drop(1).with_index.filter_map do |item, index|
                  next unless item.is_a?(Hash) && %w[user assistant].include?(item[:role].to_s)
                  next if Array(item[:tool_calls]).any?

                  if item[:role].to_s == 'assistant' && %w[reasoning commentary].include?(item[:phase].to_s) && item[:type].to_s == 'message'
                    next if item[:phase].to_s == 'commentary' && verified_progress&.include?(item[:id])

                    next :non_answer
                  end
                  next if item[:role].to_s == 'assistant' && items.values_at(-1 - index, -3 - index).any? { |part| part.is_a?(Hash) && part[:type].to_s == 'function_call' }

                  parts = item[:content]
                  if parts.is_a?(Array)
                    next if parts.any? { |part| part.is_a?(Hash) && part[:type].to_s == 'tool_use' }
                    next if parts.any? && parts.all? { |part| part.is_a?(Hash) && part[:type].to_s == 'tool_result' }
                  end

                  role = item[:role].to_sym
                  [role, original_text(current: item, block_separator: block_separator, role: role)]
                end
              end.freeze
            end

            def instruction_message?(item:, **)
              return false unless item.is_a?(Hash) && %w[system developer].include?(item[:role].to_s)
              return false if item[:phase] || (item[:type] && item[:type].to_s != 'message')

              !excluded?(fields: item.except(:role))
            end

            def original_text(current:, block_separator:, role: :user, **)
              return current if current.is_a?(String)
              return unless current.is_a?(Hash) && current[:role].to_s == role.to_s
              return if non_dialogue?(fields: current, role: role)
              return if excluded?(fields: role == :assistant ? current.except(:role) : current)
              return if current[:type] && current[:type].to_s != 'message'

              content = current[:content]
              return content if content.is_a?(String)
              return unless content.is_a?(Array)

              types = role == :assistant ? %w[text output_text] : %w[text input_text]
              content.filter_map do |part|
                next if role == :assistant && part.is_a?(Hash) && %w[thinking redacted_thinking server_tool_use server_tool_result].include?(part[:type].to_s)

                return nil unless part.is_a?(Hash) && types.include?(part[:type].to_s)
                return nil if non_dialogue?(fields: part, role: role)
                return nil unless part[:text].is_a?(String) && !excluded?(fields: part)

                part[:text]
              end.join(block_separator)
            end

            # A translated user role alone cannot make a worker, reasoning
            # fragment or commentary human. Use the same rule on replay.
            def non_dialogue?(fields:, role:, **)
              return true if fields.values_at(:name, :refusal).any?
              return true if fields[:phase] && fields[:phase].to_s != 'final_answer'
              return true if role == :assistant && fields[:status] && fields[:status].to_s != 'completed'

              role == :user && fields.values_at(:reasoning, :reasoning_content, :thinking, :redacted_thinking).any?
            end

            def excluded?(fields:, envelope: false)
              return false if fields.nil?
              return true unless fields.is_a?(Hash)

              return true if fields.values_at(*EXCLUSIONS).any?
              return true if fields[:source] && !%w[user human human_direct api cli].include?(fields[:source].to_s)
              return true if fields[:source_type] && fields[:source_type].to_s != 'human_direct'
              return true if fields[:role] && !%w[user human].include?(fields[:role].to_s)
              return true if fields[:content_type] && !%w[text text/plain input_text].include?(fields[:content_type].to_s)
              return true if fields[:privacy] && fields[:privacy].to_s != 'normal'
              return true if fields[:access_scope] && !%w[public global].include?(fields[:access_scope].to_s)
              return true if fields.values_at(:level, :effective_level).compact.any? { |level| !%w[public internal].include?(level.to_s) }

              # Apply the host's own restrictions to the original flags, never
              # to the text, conversation, credentials, or identity supplied here.
              if defined?(Legion::Gaia.excluded_turn?)
                flags = fields.except(*NESTED_FIELDS, :source, :source_type, :role, :content_type, :access_scope).transform_values { |value| ![false, nil].include?(value) }
                flags[:tags] = fields[:tags] if fields.key?(:tags)
                return true if Legion::Gaia.excluded_turn?(metadata: flags)
              end

              fields.any? do |key, value|
                if NESTED_FIELDS.include?(key) || (envelope && value.is_a?(Hash))
                  excluded?(fields: value, envelope: true)
                elsif envelope && value.is_a?(Array)
                  value.any? { |item| item.is_a?(Array) || (item.is_a?(Hash) && excluded?(fields: item, envelope: true)) }
                end
              end
            end
          end

          # Response IDs belong to admitted interactions, independently of
          # whether GAIA offers advice. A tool leg grants no attribution.
          def human_reply_reference?(client_id: nil, **)
            return true if @client_results
            return false unless @human_identity && @human_exchange_id

            client_id.nil? || client_id == @request.conversation_id || Legion::Settings[:llm][:gaia][:advisory_enabled] == true
          end

          def step_human_turn(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            previous = 0
            origin = @turn_origin
            @turn_origin = nil # preflight, provider retries and tool rounds cannot re-admit it
            reason = origin ? :ineligible_origin : :no_human_input
            return unless origin&.screened && @profile == :human && !@request.agent && !@request.test

            # Optional host integration. Both admission and the public
            # exclusion contract are required before any text can be shared.
            reason = :gaia_unavailable
            return unless defined?(Legion::Gaia.excluded_turn?) && defined?(Legion::Gaia.observe_turn)
            return unless defined?(Legion::Gaia.started?) && Legion::Gaia.started?

            reason = :ineligible_owner
            owner = turn_owner
            return unless owner

            @client_request = origin.client_request
            if origin.is_a?(ToolResults)
              match_tool_results(origin: origin)
              reason = @client_results ? :tool_continuation : :unlinked_tool_results
              return
            end

            reason = :input_mismatch
            identity = owner[:principal_id]
            message = submitted_message(origin: origin)
            return unless message

            reason = :client_reminder
            content = dialogue_text(text: message.text)
            return unless content

            stripped = content != message.text
            origin = origin.with(digest: Digest::SHA256.hexdigest(content).freeze) if stripped
            reason = :unverified_occurrence
            project = owner[:project]
            occurrence = turn_occurrence(origin: origin)
            return unless occurrence

            reason = :unverified_parent
            parent = submission_parent(origin: origin, identity: identity, project: project)
            return unless parent

            conversation, reply, linked = parent
            key = Digest::SHA256.hexdigest(Legion::JSON.dump(['human-turn', identity, project, conversation, occurrence]))
            exchange = project ? key : origin.submission || key
            conversation ||= origin.submission ? key : @request.conversation_id
            # A service inference during interpretation can clear the outer
            # executor's context, including when it raises.
            keys = %i[legion_llm_in_pipeline legion_log_request_id legion_log_conv_id legion_log_exchange_id legion_log_chain_id]
            outer = keys.to_h { |field| [field, Thread.current[field]] }
            reason = :observation_failed
            log.unknown do
              "[llm][human_turn] action=observe_turn status=start request_id=#{@request.id} conversation_id=#{conversation} " \
                "exchange_id=#{exchange} occurrence=#{occurrence.first} input_bytes=#{content.bytesize} reminder_removed=#{stripped}"
            end
            @human_observation = Legion::Gaia.observe_turn(identity: identity, conversation_id: conversation, exchange_id: exchange,
                                                           event_key: key, content: content, project: project, in_reply_to: reply,
                                                           cold_human: true) do |max_messages:, max_bytes:, cold_human: false, **|
              dialogue = recent_turns(origin: origin, conversation: conversation, linked: linked, max_messages: max_messages,
                                      max_bytes: max_bytes, cold_human: cold_human)
              previous = dialogue.length
              dialogue
            end
            return unless @human_observation.is_a?(Hash)

            reason = @human_observation[:reason] || (@human_observation[:observed] == true ? :accepted : :declined)
            return unless @human_observation[:observed] == true || (@human_observation[:reason] == :duplicate && @human_observation[:same_turn] == true)

            @human_conversation_id = conversation
            @human_exchange_id = exchange
            @human_identity = identity
            @human_message = message
            @human_advisory_message = message.with(content: content) if stripped
            @human_project = project
            @verified_dialogue = verified_delta_dialogue(origin:, conversation:, linked:) if @request.history_mode == :delta
            @human_plain_text = origin.plain_text && @request.response_format.is_a?(Hash) && @request.response_format[:type].to_s == 'text'
          rescue IOError, SystemCallError => e
            reason = :io_error
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.human_turn')
          ensure
            outer&.each { |field, value| Thread.current[field] = value }
            if @profile == :human
              log.unknown do
                elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000
                observation = @human_observation.is_a?(Hash) ? @human_observation : {}
                source = case origin
                         when Origin then :human
                         when ToolResults then :tool
                         else :none
                         end
                "[llm][human_turn] action=admission role=#{@request.messages.last&.role} origin=#{source} outcome=#{turn_outcome} " \
                  "request_id=#{@request.id} conversation_id=#{conversation || @request.conversation_id} exchange_id=#{exchange || @exchange_id} " \
                  "reason=#{reason} input_rows=#{@request.messages.length} prior_messages=#{previous} interpretation=#{observation[:interpretation_status]} " \
                  "learned=#{observation[:learned]} evidence_changes=#{observation[:evidence_changes]} duration_ms=#{elapsed.round(2)}"
              end
            end
          end

          private

          def submitted_message(origin:, **)
            message = @request.messages.last
            return unless message&.role == :user && !message.tool_call_id && Array(message.tool_calls).empty?

            content = message.text
            message if content.is_a?(String) && Digest::SHA256.hexdigest(content) == origin.digest
          end

          def submission_parent(origin:, identity:, project:, **)
            conversation = origin.conversation
            reply = origin.reply
            return [conversation, nil, nil] unless reply
            return unless defined?(Legion::Gaia.response_conversation)

            linked = Legion::Gaia.response_conversation(identity: identity, response_id: reply, project: project)
            return [linked, reply, linked] if linked.is_a?(String) && !linked.strip.empty? && (!conversation || linked == conversation)

            # A plain delivery can establish an occurrence in the same
            # thread. Only GAIA can authorize an attribution reference.
            return unless conversation && (origin.submission || (linked.nil? && delivered_parent?(origin: origin)))

            [conversation, nil, linked]
          end

          # An explicit client submission is stable across transport retries.
          # Pair it with the original canonical content in this conversation
          # only. No token, transcript or principal enters the replay index.
          def submission_fingerprint(conversation_id:, **)
            return unless conversation_id.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)

            origin = @turn_origin
            return unless origin.is_a?(Origin) && origin.submission && origin.conversation == conversation_id.public_id

            message = submitted_message(origin: origin)
            return unless message

            signature = Legion::LLM::Inference::Conversation::ReplayState.signature(message: message)
            Digest::SHA256.hexdigest(Legion::JSON.dump([conversation_id.scope, origin.conversation, origin.submission, signature])).freeze
          end

          # A client can prepend housekeeping to a text block. Verify the
          # complete original at the wire boundary first. Never infer a new
          # submission from a reminder, or splice ambiguous text together.
          def dialogue_text(text:, **)
            return text unless text.include?('<system-reminder>') || text.include?('</system-reminder>')

            prefix, _, rest = text.partition('<system-reminder>')
            return unless prefix.strip.empty?

            notice, closing, submitted = rest.partition('</system-reminder>')
            return if closing.empty? || notice.include?('<system-reminder>')
            return if submitted.include?('<system-reminder>') || submitted.include?('</system-reminder>')

            submitted.lstrip unless submitted.strip.empty?
          end

          def turn_outcome
            return :continued if @client_results
            return :skipped unless @human_observation.is_a?(Hash)
            return :observed if @human_observation[:observed] == true

            @human_observation[:reason] == :duplicate ? :duplicate : :skipped
          end

          def extract_turn_origin(request:)
            return request unless request.is_a?(Legion::LLM::Inference::Request) && request.metadata.is_a?(Hash)

            if request.metadata[:tool_return].is_a?(ToolResults)
              @turn_origin = request.metadata[:tool_return]
              return request.with(metadata: request.metadata.except(:tool_return, :human_turn))
            end
            return request unless request.metadata.key?(:human_turn)

            marker = request.metadata[:human_turn]
            if marker.is_a?(Origin)
              @incomplete_server_history = marker.server_blocks && request.messages[-3]&.role != :tool
              if @incomplete_server_history
                @turn_origin = marker.with(history: nil) if marker.submission || marker.reply
              else
                @turn_origin = marker
              end
            end
            request.with(metadata: request.metadata.except(:human_turn))
          end

          def turn_owner
            owner = @request.caller[:requested_by]
            return unless owner.is_a?(Hash) && owner[:type].to_s == 'human'

            identity = owner[:principal_id]
            return unless identity.is_a?(String) && identity.valid_encoding? && !identity.strip.empty?
            return if %w[anonymous unknown default system].include?(identity.strip.downcase)
            return if @request.caller[:agent] || @request.caller[:agent_activity] || sensitive_turn? || metering_capture_privacy_blocked?

            owner
          end

          # The assistant call and result IDs are matched to a request that
          # this executor actually issued, never to the echoed roles alone.
          def match_tool_results(origin:, **)
            return unless origin.conversation == @request.conversation_id

            key = Legion::LLM::Inference::Conversation.history_key(request: @request)
            state = Legion::LLM::Inference::Conversation.replay_state(conversation_id: key)
            prior = state&.client_handoff
            return unless prior

            count = origin.ids.size
            results = @request.messages.last(count)
            return unless results.all? { |item| item.role == :tool } && results.map(&:tool_call_id) == origin.ids

            action = @request.messages[-count - 1]
            return unless action&.role == :assistant && Array(action.tool_calls).map(&:id).tally == origin.ids.tally
            return unless prior[:calls] == client_call_signature(calls: action.tool_calls)

            prompt_index = @request.messages.rindex { |message| message.role == :user }
            return unless prompt_index && @request.messages[prompt_index].text == origin.prompt.call
            return if Legion::LLM::Inference::Conversation.tombstoned?(conversation_id: key, item_ids: [prior[:prompt_id]], snapshot: state)

            @client_results = { prior: prior, count: count, prompt_index: prompt_index, action: action }.freeze
            nil
          end

          def pending_client_calls
            return unless @client_results || (@human_plain_text && @human_message.equal?(@request.messages.last) && @human_conversation_id == @request.conversation_id)
            return unless successful_provider_response? && @raw_response.stop_reason == :tool_use && @pending_tool_history.empty?

            calls = response_tool_calls
            return if calls.empty? || calls.map(&:id).uniq.size != calls.size || calls.any? { |call| call.source != :client || call.id.to_s.strip.empty? }

            client_call_signature(calls: calls)
          end

          def client_call_signature(calls:, **)
            digest = Legion::LLM::Inference::Conversation::ReplayState.legacy_signature(attributes: { role: :assistant, content: '', tool_calls: calls })
            return digest unless digest && @client_request

            Digest::SHA256.hexdigest(Legion::JSON.dump([@client_request, digest])).freeze
          end

          def sensitive_turn?
            classification = @request.classification
            return true if classification.is_a?(Hash) && %w[confidential restricted].include?(classification[:level].to_s)

            scan = @enrichments['classification:scan']
            scan && (scan[:contains_pii] || scan[:contains_phi] || %w[confidential restricted].include?(scan[:effective_level].to_s))
          end

          def delivered_parent?(origin:, **)
            return false unless origin.conversation == @request.conversation_id

            key = Legion::LLM::Inference::Conversation.history_key(request: @request)
            state = Legion::LLM::Inference::Conversation.replay_state(conversation_id: key)
            return false unless state&.delivered_reply?(response_id: origin.reply)

            ids = state.delivered_answer.values_at(:delivered_prompt_id, :message_id)
            !Legion::LLM::Inference::Conversation.tombstoned?(conversation_id: key, item_ids: ids, snapshot: state)
          end

          # A rendered answer can clarify a reference only alongside its
          # exact admitted user prompt. Neither becomes a new observation.
          def recent_turns(origin:, conversation:, linked:, max_messages:, max_bytes:, cold_human: false, **)
            return [] unless max_messages.is_a?(Integer) && max_bytes.is_a?(Integer) && max_bytes.positive?
            return [] unless max_messages >= 2 || (cold_human == true && max_messages == 1)
            return [] if !linked.nil? && linked != conversation
            return [] unless conversation && conversation == origin.conversation && conversation == @request.conversation_id

            key = Legion::LLM::Inference::Conversation.history_key(request: @request)
            return [] unless key.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)

            state = Legion::LLM::Inference::Conversation.replay_state(conversation_id: key)
            if cold_human == true
              return [] if max_messages != 1 || state || Legion::LLM::Inference::Conversation.tombstoned?(conversation_id: key)

              # A linked cold response may carry one comparison candidate.
              # The host must check it against its own whole-answer receipt.
              return replayed_answer(origin:, max_bytes:) if origin.reply && linked == conversation

              return cold_human_candidate(origin: origin, max_bytes: max_bytes)
            end
            return [] unless state&.delivered_answer
            return [] if origin.reply && !state.delivered_reply?(response_id: origin.reply)

            turns = []
            ids = []
            prompt_id = nil
            recent_messages(origin: origin, state: state).each do |role, content, entry, copy_id|
              break unless entry && content.is_a?(String) && content.valid_encoding? && !content.strip.empty?

              if role == :assistant
                break unless !prompt_id && entry[:origin] == :generated && entry[:delivered_prompt_id]

                prompt_id = entry[:delivered_prompt_id]
              else
                break unless entry[:origin] == :input && entry[:message_id] == prompt_id

                prompt_id = nil
              end

              original = { role: role, content: content }
              break unless Legion::LLM::Inference::Conversation::ReplayState.legacy_signature(attributes: original) == entry[:signature]

              content = dialogue_text(text: content)
              break unless content && content.bytesize <= max_bytes

              ids << entry[:message_id]
              ids << copy_id if copy_id
              turns << { role: role, content: content.dup.freeze }.freeze
              max_bytes -= content.bytesize
              break if turns.size + 1 >= max_messages && !prompt_id
              break if max_bytes.zero?
            end
            return [] if turns.empty? || Legion::LLM::Inference::Conversation.tombstoned?(conversation_id: key, item_ids: ids, snapshot: state)

            turns.reverse.drop_while { |row| row[:role] == :assistant }.freeze
          end

          def replayed_answer(origin:, max_bytes:, **)
            return [] unless origin.history && @request.messages.size >= 2

            prior = @request.messages[-2]
            return [] unless prior.role == :assistant && !prior.name && !prior.tool_call_id && Array(prior.tool_calls).empty?

            pair = origin.history.call(cold_human: true).first
            return [] unless pair.is_a?(Array) && pair.first == :assistant

            text = pair.last
            return [] unless text.is_a?(String) && text.bytesize.between?(1, max_bytes) && text.valid_encoding?
            return [] unless text == prior.text

            [{ role: :assistant, content: text.dup.freeze }.freeze].freeze
          end

          # GAIA must independently match this single candidate against its
          # scoped prior input. No assistant text becomes dialogue after restart.
          def cold_human_candidate(origin:, max_bytes:, **)
            return [] unless @request.history_mode == :replay && origin.submission && !origin.reply && origin.history
            return [] unless @request.messages.size >= 3

            user, answer = @request.messages[-3, 2]
            return [] unless user.role == :user && answer.role == :assistant
            return [] if [user, answer].any? { |row| row.name || row.tool_call_id || Array(row.tool_calls).any? }

            reply, input = origin.history.call(cold_human: true).first(2)
            return [] unless reply.is_a?(Array) && reply.first == :assistant && reply.last.is_a?(String) && !reply.last.strip.empty?
            return [] unless input.is_a?(Array) && input.first == :user && input.last.is_a?(String) && input.last == user.text

            content = dialogue_text(text: input.last)
            return [] unless content&.valid_encoding? && content.bytesize.between?(1, max_bytes) && !content.strip.empty?

            [{ role: :user, content: content.dup.freeze }.freeze].freeze
          end

          # A delta can restore the local transcript or include an exact
          # copy of it. Only the display projection can use this evidence.
          # The journal still ingests deltas according to the caller's mode.
          def verified_delta_dialogue(origin:, conversation:, linked:, **)
            return unless conversation && conversation == origin.conversation && conversation == @request.conversation_id
            return if linked && linked != conversation

            return unless @delta_snapshot

            stored = @request.messages.one?
            rows = stored ? @stored_dialogue : @request.messages[...-1]
            return unless rows&.any? && rows.size.even? && rows.each_with_index.all? do |row, index|
              row.role == (index.even? ? :user : :assistant) && !row.name && !row.tool_call_id && Array(row.tool_calls).empty?
            end
            return unless stored == origin.history.nil?

            # Preserve the raw provenance check even if translation removed
            # a commentary phase, a worker tag or a non-message item.
            unless stored
              submitted = origin.history.call.take(rows.length + 1).to_a
              return unless submitted.length == rows.length && rows.reverse_each.zip(submitted).all? do |row, raw|
                raw.is_a?(Array) && raw.first == row.role && raw.last.is_a?(String) && raw.last == row.text
              end
            end

            retry_id = @history_submission if @human_observation[:same_turn] == true
            parent = Digest::SHA256.hexdigest(origin.reply).freeze if origin.reply
            { state: @delta_snapshot, stored: stored, retry_submission: retry_id, parent_digest: parent }.freeze
          end

          def recent_messages(origin:, state:, **)
            # A replayed prompt inserts its new answer before the generated
            # alternatives. Anchor at that exact answer, never an older one.
            answer = state.delivered_answer
            tail = state.position_for(message_id: answer[:message_id])
            return [] unless tail && state.active_answer(entry: answer).equal?(answer)

            parent = nil
            if origin.history
              # A rendered server call can follow its message on the wire
              # even though the journal stores generated tool rounds first.
              server_answer = tail if !state.latest_pair || answer[:displayed_signature]
              messages = @request.messages.reverse_each.lazy.drop(1).with_index.take_while { |_, index| parent || server_answer || index <= tail }.select do |message, _|
                %i[user assistant].include?(message.role) && !message.tool_call_id && Array(message.tool_calls).empty?
              end
              history = @replayed_progress_ids ? origin.history.call(verified_progress: @replayed_progress_ids) : origin.history.call
              return messages.zip(history).filter_map do |(message, index), original|
                # Responses reasoning and tool progress have their own
                # assistant slots. Neither contributes text to the dialogue.
                if original == :non_answer && message.role == :assistant
                  tail += 1
                  next
                end
                next [] unless original.is_a?(Array) && original.last.is_a?(String) && original.first == message.role && !message.name

                tail = server_answer + index if server_answer
                server_answer = nil
                # The client and the journal can represent the same tool
                # round with different row counts. Use the exact prompt ID.
                if parent && message.role == :user
                  position = state.position_for(message_id: parent)
                  next [] unless position

                  tail = position + index
                  # A preceding answer can follow more tool slots in a
                  # restored full transcript than the delta had stored.
                  server_answer = position - 1 if position.positive? && state.entries[position - 1][:delivered_prompt_id]
                end
                next [] if tail < index

                if adjacent_answer?(entries: state.entries, position: tail - index, message: message, text: original.last)
                  copy_id = state.entries[tail - index][:message_id]
                  tail -= 1
                end
                entry = state.entries[tail - index]
                entry = state.active_answer(entry: entry) if message.role == :assistant
                next [] unless entry

                if message.role == :assistant
                  reply_index = @request.messages.size - index - 2
                  next [] unless state.matching_server_turn?(messages: @request.messages, answer: entry, reply_index: reply_index)
                end

                parent = entry[:delivered_prompt_id]
                text = replayed_text(entry: entry, submitted: original.last, canonical: message.text)
                [message.role, text, entry, copy_id]
              end
            end

            # Delta requests already have visible history loaded. Do not
            # re-read the transcript, infer text from summaries or fill gaps.
            return [] unless @request.messages.one?

            loaded_dialogue(state: state)
          end

          def loaded_dialogue(state:, **)
            rows = Array(@enrichments['context:conversation_history'])
            parent = boundary = copy_id = nil
            rows.reverse_each.lazy.take(state.entries.size).with_index.filter_map do |row, index|
              next [] unless row.is_a?(Hash) && !row[:sidechain] && !row[:agent_id] && !row[:__deleted__]

              position = state.position_for(message_id: row[:id])
              next [] unless position

              entry = state.entries[position]
              next [] if entry[:origin] == :opaque
              next if row[:role] == :tool || row[:tool_call_id] || Array(row[:tool_calls]).any?

              next [] if row[:name]

              if parent
                # Rows appear in completion order here. Skip superseded
                # sibling generations until the exact bound prompt.
                next if entry[:origin] == :generated && (!entry[:delivered_prompt_id] || entry[:delivered_prompt_id] == parent)
                next [] unless row[:role] == :user && row[:id] == parent

                parent = nil
                boundary = position
              else
                next [] unless row[:role] == :assistant && (boundary ? position < boundary : entry.equal?(state.delivered_answer))

                if entry[:origin] == :input
                  next [] unless loaded_copy?(rows: rows, index: index, entries: state.entries, position: position)

                  copy_id = row[:id]
                  next
                end
                next [] unless state.active_answer(entry: entry).equal?(entry)

                parent = entry[:delivered_prompt_id]
                # The visible projection already filters deleted echoes.
                # Keep an adjacent copy in the final tombstone check.
                copy_id ||= state.entries[position + 1][:message_id] if boundary && position + 1 < boundary && state.entries[position + 1][:origin] == :input
              end
              matched = [row[:role], row[:content], entry, copy_id]
              copy_id = nil
              matched
            end
          end

          # Skip only an adjacent echo. The generated row itself must still
          # be visible and pass the ordinary signature and prompt checks.
          def loaded_copy?(rows:, index:, entries:, position:, **)
            return false unless position.positive?

            expected = entries[position - 1]
            previous = rows[-index - 2]
            return false unless expected[:delivered_prompt_id] && previous.is_a?(Hash) && previous[:id] == expected[:message_id]

            text = rows[-index - 1][:content]
            answer = previous[:content]
            return false unless text.is_a?(String) && answer.is_a?(String)
            return entries[position][:signature] != expected[:signature] if text == answer

            wire = expected[:displayed_signature]
            return false unless wire && text.end_with?(answer)
            return true if wire == "wire:#{Digest::SHA256.hexdigest(text)}"

            # Remove only the stored block separator at the exact answer
            # boundary. Every displayed byte still has to match the receipt.
            boundary = "\n\n#{answer}"
            return false unless text.end_with?(boundary)

            wire == "wire:#{Digest::SHA256.hexdigest(text.delete_suffix(boundary) + answer)}"
          end

          # A client can echo narration or annotated text as a distinct
          # input. Only the immediately preceding delivered answer can
          # establish its provenance. Both IDs remain subject to deletion.
          def adjacent_answer?(entries:, position:, message:, text:, **)
            return false unless position.positive? && message.role == :assistant

            copy = entries[position]
            answer = entries[position - 1]
            return false unless copy[:origin] == :input && answer[:origin] == :generated && answer[:delivered_prompt_id]
            return false unless copy[:signature] == Legion::LLM::Inference::Conversation::ReplayState.signature(message: message)

            return answer[:answer_bytes] && answer[:displayed_signature] == "wire:#{Digest::SHA256.hexdigest(text)}" if answer[:displayed_signature]

            return false unless message.content.is_a?(Array) && message.content.all?(&:text?) && message.text == text

            answer[:signature] == Legion::LLM::Inference::Conversation::ReplayState.legacy_signature(attributes: { role: :assistant, content: text })
          end

          def replayed_text(entry:, submitted:, canonical:, **)
            return unless canonical.is_a?(String)

            size = entry[:answer_bytes]
            return submitted if submitted == canonical && (!size || size == submitted.bytesize)
            return unless size && submitted.bytesize > size

            # Only the exact recorded wire transcript supplies a candidate.
            # Its canonical terminal answer must independently match too.
            wire = "wire:#{Digest::SHA256.hexdigest(submitted)}"
            return unless wire == (entry[:rendered_signature] || entry[:displayed_signature])

            text = submitted.byteslice(-size, size)
            text if canonical == submitted || canonical == text || (entry[:displayed_signature] && canonical.end_with?(text))
          end

          # No text or conversation ID is a submission ID. A replay without a
          # producer ID must end in a single new item after an output that
          # matches the scoped replay journal. This is not a delivery receipt.
          def turn_occurrence(origin:)
            return [:submission, origin.submission] if origin.submission
            return [:reply, origin.reply, origin.digest] if origin.reply

            first = @request.messages.drop_while { |message| message.role == :system }.one?
            return [:request, @request.id] if !origin.conversation && first
            return unless origin.conversation

            key = Legion::LLM::Inference::Conversation.history_key(request: @request)
            state = Legion::LLM::Inference::Conversation.replay_state(conversation_id: key)
            # A new thread's single input is unambiguous in either mode.
            # Subsequent deltas still need an occurrence ID or verified reply.
            return unless @request.history_mode == :replay || (first && !state&.entries&.any?)

            if first
              # A single repeated terminal item may be a truncated retry.
              signature = Legion::LLM::Inference::Conversation::ReplayState.signature(message: @request.messages.last)
              return if state&.entries&.any? { |entry| entry[:signature] == signature }

              return [:initial, origin.digest]
            end
            return unless state && state.entries.last&.fetch(:origin) == :generated

            signatures = @request.messages.map { |message| Legion::LLM::Inference::Conversation::ReplayState.signature(message: message) }
            matches = state.align(signatures: signatures, messages: @request.messages)
            # A repeated answer alone cannot establish which turn preceded it.
            reply_index = signatures.size - 2
            return unless matches.last&.first == reply_index && matches[-2]&.first == reply_index - 1
            return if %i[system assistant].include?(@request.messages[-3].role)

            answer = paired_answer(state: state, matches: matches, signatures: signatures)
            return unless answer

            # Reconciliation retains deleted entries. Neither a matched pair
            # nor an equivalent regenerated pair may supply deleted evidence.
            matched = matches.last(2).map { |_, position| state.entries.fetch(position) }
            if !state.latest_pair && answer[:delivered_prompt_id]
              start = state.position_for(message_id: answer[:delivered_prompt_id])
              matched = state.entries[start..] if start
            end
            item_ids = (matched | Array(state.latest_pair)).map { |entry| entry.fetch(:message_id) }
            return if Legion::LLM::Inference::Conversation.tombstoned?(conversation_id: key, item_ids: item_ids)

            [:after, answer.fetch(:message_id), origin.digest]
          end

          # The newest regenerated answer can precede its alternatives in
          # replay order. Require the latest pair, including the prompt, and
          # use the generated ID that actually belongs to that exchange.
          def paired_answer(state:, matches:, signatures:, **)
            index = matches.last.last
            reply = state.entries[index]
            return unless reply[:origin] == :generated

            unless state.latest_pair
              return unless index == state.entries.size - 1 && reply[:delivered_prompt_id]
              return unless state.matching_server_turn?(messages: @request.messages, answer: reply, reply_index: signatures.size - 2, signatures: signatures)

              return reply
            end

            prompt, latest = state.latest_pair
            return unless prompt[:signature] == signatures[-3] && latest[:signature] == reply[:signature]
            return if signatures[-2] != reply[:signature] && latest[:rendered_signature] != reply[:rendered_signature]
            return latest if index == state.entries.size - 1 && latest.equal?(reply)

            prompt_index = matches[-2].last
            if state.entries[prompt_index].equal?(prompt)
              alternatives = ((prompt_index + 1)...state.entries.size)
              return latest if alternatives.all? { |position| state.entries[position][:origin] == :generated }
            end
            return unless latest.equal?(state.entries.last)
            return unless repeated_answer?(entries: state.entries, matches: matches, signatures: signatures)

            latest
          end

          # Align the entire repeated prefix. Later entries can only be
          # generated alternatives or a retry of the very same question.
          def repeated_answer?(entries:, matches:, signatures:, **)
            return false unless matches.size == signatures.size - 1 && matches.first.last.zero?

            prompt, answer = @request.messages[-3, 2]
            return false unless prompt.role == :user && answer.role == :assistant
            return false if prompt.tool_call_id || answer.tool_call_id || Array(answer.tool_calls).any?

            index = matches.last.last
            return false unless matches[-2].last == index - 1 && entries[index - 1][:origin] == :input
            return false unless entries[index][:origin] == :generated

            ((index + 1)...entries.size).all? do |position|
              entry = entries[position]
              case entry[:origin]
              when :generated then true
              when :input then entry[:signature] == signatures[-3] && entries[position + 1]&.dig(:origin) == :generated
              else false
              end
            end
          end
        end
      end
    end
  end
end
