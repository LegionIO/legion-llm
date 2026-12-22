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

          Origin = ::Data.define(:digest, :submission, :reply, :conversation, :screened, :plain_text)
          private_constant :Origin

          NON_HUMAN_HEADERS = %w[HTTP_X_OPENAI_SUBAGENT HTTP_X_CLAUDE_CODE_AGENT_ID HTTP_X_CLAUDE_CODE_PARENT_AGENT_ID
                                 HTTP_X_LEGION_AGENT_ID HTTP_X_LEGION_PARENT_AGENT_ID].freeze
          EXCLUSIONS = %i[quoted forwarded document attachment attachments generated regenerated system_generated replay replayed sensitive
                          tool_call_id tool_result tool_calls function_call background internal agent agent_id subagent parent_agent_id
                          task_id test contains_phi contains_pii human_turn].freeze
          NESTED_FIELDS = %i[caller classification metadata client_metadata context extra].freeze
          private_constant :NON_HUMAN_HEADERS, :EXCLUSIONS, :NESTED_FIELDS

          class << self
            include Legion::Logging::Helper

            # A JSON client cannot supply an Origin. It does not contain the
            # original text or grant identity, project access or permission.
            def origin(body:, env:, current:, conversation: body.is_a?(Hash) ? body[:conversation_id] : nil, block_separator: '', **)
              return {} unless current && body.is_a?(Hash)
              return {} if NON_HUMAN_HEADERS.any? { |key| env[key] } || env['HTTP_X_APP'] == 'cli-bg'
              return {} if excluded?(fields: body)

              text = original_text(current: current, block_separator: block_separator)
              return {} unless text.is_a?(String) && text.valid_encoding? && !text.strip.empty?

              occurrence = codex_occurrence(body: body, env: env, conversation: conversation)
              return {} if occurrence == false

              reply = body[:in_reply_to] || body[:previous_response_id]
              sessions = [conversation, env['HTTP_THREAD_ID'], env['HTTP_SESSION_ID'], env['HTTP_X_CLAUDE_CODE_SESSION_ID'],
                          body[:conversation_id], body[:conversation]]
              references = [env['HTTP_IDEMPOTENCY_KEY'], body[:idempotency_key], occurrence, (current[:id] if current.is_a?(Hash)),
                            body[:request_id], env['HTTP_X_CLIENT_REQUEST_ID']]
              submission = references.compact.find { |id| !sessions.include?(id) }
              return {} unless [conversation, submission, reply].compact.all? { |id| id.is_a?(String) && !id.strip.empty? }

              { human_turn: Origin.new(digest: Digest::SHA256.hexdigest(text).freeze, submission: submission&.dup&.freeze,
                                       reply: reply&.dup&.freeze, conversation: conversation&.dup&.freeze,
                                       screened: !defined?(Legion::Gaia.excluded_turn?).nil?, plain_text: plain_text_reply?(body: body)) }
            end

            private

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

            def original_text(current:, block_separator:)
              return current if current.is_a?(String)
              return unless current.is_a?(Hash) && current[:role].to_s == 'user' && !excluded?(fields: current)
              return if current[:type] && current[:type].to_s != 'message'

              content = current[:content]
              return content if content.is_a?(String)
              return unless content.is_a?(Array)

              content.map do |part|
                return nil unless part.is_a?(Hash) && %w[text input_text].include?(part[:type].to_s)
                return nil unless part[:text].is_a?(String) && !excluded?(fields: part)

                part[:text]
              end.join(block_separator)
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

          # Resolve wire correlation after admission. A verified caller alone
          # does not establish that an optional host accepted the turn.
          def human_reply_reference?(**)
            !@human_identity.nil? && !@human_exchange_id.nil? && Legion::Settings[:llm][:gaia][:advisory_enabled] == true
          end

          def step_human_turn(**)
            origin = @turn_origin
            @turn_origin = nil # preflight, provider retries and tool rounds cannot re-admit it
            return unless origin&.screened && @profile == :human && !@request.agent && !@request.test
            # Optional host integration. Both admission and the public
            # exclusion contract are required before any text can be shared.
            return unless defined?(Legion::Gaia.excluded_turn?) && defined?(Legion::Gaia.observe_turn)
            return unless defined?(Legion::Gaia.started?) && Legion::Gaia.started?

            owner = @request.caller[:requested_by]
            return unless owner.is_a?(Hash) && owner[:type].to_s == 'human'

            identity = owner[:principal_id]
            return unless identity.is_a?(String) && identity.valid_encoding? && !identity.strip.empty?
            return if %w[anonymous unknown default system].include?(identity.strip.downcase)
            return if @request.caller[:agent] || @request.caller[:agent_activity] || sensitive_turn? || metering_capture_privacy_blocked?

            message = @request.messages.last
            return unless message && message.role == :user && !message.tool_call_id && Array(message.tool_calls).empty?
            return unless message.text.is_a?(String) && Digest::SHA256.hexdigest(message.text) == origin.digest

            project = owner[:project]
            occurrence = turn_occurrence(origin: origin)
            return unless occurrence

            conversation = origin.conversation
            reply = origin.reply
            if reply
              return unless defined?(Legion::Gaia.response_conversation)

              linked = Legion::Gaia.response_conversation(identity: identity, response_id: reply, project: project)
              if linked.is_a?(String) && !linked.strip.empty? && (!conversation || linked == conversation)
                conversation = linked
              else
                # A foreign reply cannot establish a conversation, prove an
                # action, or earn credit for an independently submitted turn.
                return unless conversation && origin.submission

                reply = nil
              end
            end
            key = Digest::SHA256.hexdigest(Legion::JSON.dump(['human-turn', identity, project, conversation, occurrence]))
            exchange = project ? key : origin.submission || key
            conversation ||= origin.submission ? key : @request.conversation_id
            # A service inference during interpretation can clear the outer
            # executor's context, including when it raises.
            keys = %i[legion_llm_in_pipeline legion_log_request_id legion_log_conv_id legion_log_exchange_id legion_log_chain_id]
            outer = keys.to_h { |field| [field, Thread.current[field]] }
            @human_observation = Legion::Gaia.observe_turn(identity: identity, conversation_id: conversation, exchange_id: exchange,
                                                           event_key: key, content: message.text, project: project, in_reply_to: reply)
            return unless @human_observation.is_a?(Hash)
            return unless @human_observation[:observed] == true || (@human_observation[:reason] == :duplicate && @human_observation[:same_turn] == true)

            @human_conversation_id = conversation
            @human_exchange_id = exchange
            @human_identity = identity
            @human_message = message
            @human_project = project
            @human_plain_text = origin.plain_text && @request.response_format.is_a?(Hash) && @request.response_format[:type].to_s == 'text'
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.human_turn')
          ensure
            outer&.each { |field, value| Thread.current[field] = value }
          end

          private

          def extract_turn_origin(request:)
            return request unless request.is_a?(Legion::LLM::Inference::Request) && request.metadata.is_a?(Hash)
            return request unless request.metadata.key?(:human_turn)

            marker = request.metadata[:human_turn]
            @turn_origin = marker if marker.is_a?(Origin)
            request.with(metadata: request.metadata.except(:human_turn))
          end

          def sensitive_turn?
            classification = @request.classification
            return true if classification.is_a?(Hash) && %w[confidential restricted].include?(classification[:level].to_s)

            scan = @enrichments['classification:scan']
            scan && (scan[:contains_pii] || scan[:contains_phi] || %w[confidential restricted].include?(scan[:effective_level].to_s))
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
            return reply if !state.latest_pair && index == state.entries.size - 1
            return unless state.latest_pair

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
