# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/llm/inference/profile'
require 'legion/llm/content_hash'
require_relative 'logging'

module Legion
  module LLM
    module Inference
      module Steps
        module RagContext
          include Legion::Logging::Helper
          include Steps::Logging

          def step_rag_context
            unless rag_enabled?
              log_step_debug(:rag_context, :skipped, reason: :disabled)
              return
            end
            unless substantive_query?
              log_step_debug(:rag_context, :skipped, reason: :non_substantive_query)
              return
            end
            unless apollo_available_or_warn?
              log_step_debug(:rag_context, :skipped, reason: :apollo_unavailable)
              return
            end

            utilization = estimate_utilization
            strategy = select_context_strategy(utilization: utilization)
            if strategy == :none
              log_step_debug(:rag_context, :skipped, reason: :context_window_high, utilization: utilization.round(3))
              return
            end

            query = extract_query
            start_time = Time.now
            log_step_debug(:rag_context, :retrieve, strategy: strategy, query_chars: query.to_s.length)
            result = apollo_retrieve(query: query, strategy: strategy)
            record_rag_enrichment(result, strategy)
            record_rag_timeline(result, strategy, start_time)
            @applied_signals[:envelope_keys] << "rag_context:#{strategy}" if @applied_signals.is_a?(Hash)
          rescue StandardError => e
            @warnings << "RAG context error: #{e.message}"
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.rag_context')
          end

          private

          def rag_enabled?
            Legion::Settings[:llm][:rag][:enabled] == true
          end

          def substantive_query?
            query = extract_query
            return false if query.nil? || query.empty?

            auto_strategy = @request.context_strategy.nil? || @request.context_strategy == :auto
            log_step_debug(:rag_context, :query_strategy, auto_strategy: auto_strategy)
            return true unless auto_strategy

            !trivial_query?(query)
          end

          def apollo_available_or_warn?
            return true if apollo_available?

            @warnings << 'Apollo unavailable for RAG context retrieval'
            log_step_debug(:rag_context, :apollo_unavailable)
            false
          end

          def record_rag_enrichment(result, strategy)
            entries = result[:entries] || []
            unless result && result[:success] && entries.any?
              log_step_debug(:rag_context, :no_context_added, strategy: strategy)
              @context_accounting&.dig(:component_status)&.[]=(:rag, :observed)
              return
            end
            total_chars = entries.sum { |e| (e[:content] || e['content']).to_s.length }
            log_step_info(:rag_context, :context_injected, strategy: strategy, entry_count: entries.size, total_chars: total_chars)
            log_rag_entry_metadata(entries, strategy)

            if @context_accounting
              rag_text = entries.map { |e| "[#{e[:content_type] || e['content_type']}] #{e[:content] || e['content']}" }.join("\n")
              rag_tokens = ContextAccounting.estimate_text_tokens(rag_text)
              @context_accounting[:tokens][:rag_injected_estimated_tokens] = rag_tokens
              @context_accounting[:counts][:rag_entry_count] = entries.size
              @context_accounting[:component_status][:rag] = :observed
              @context_accounting[:events] << ContextAccounting.event(
                event_type:    :rag_injected,
                component:     :rag,
                before_tokens: 0,
                after_tokens:  rag_tokens,
                before_count:  0,
                after_count:   entries.size,
                metadata:      { strategy: strategy }
              )
            end

            @enrichments['rag:context_retrieval'] = {
              content:   "#{result[:count]} entries retrieved via #{strategy}",
              data:      { entries: entries, strategy: strategy, count: result[:count] },
              timestamp: Time.now
            }
            log_step_info(:rag_context, :context_added, strategy: strategy, entry_count: entries.size)
          end

          def log_rag_entry_metadata(entries, strategy)
            entries.each do |entry|
              log.debug do
                # Keep this allowlist explicit: content, tags and arbitrary metadata can contain private knowledge.
                step_log_message(:rag_context, :retrieved_entry,
                                 strategy:      strategy,
                                 entry_id:      entry[:id] || entry['id'],
                                 content_type:  entry[:content_type] || entry['content_type'],
                                 confidence:    rag_log_score(entry[:confidence] || entry['confidence']),
                                 distance:      rag_log_score(entry[:distance] || entry['distance']),
                                 content_chars: (entry[:content] || entry['content']).to_s.length)
              end
            end
          end

          def rag_log_score(value)
            value.round(3) if value.is_a?(Numeric) && value.real? && value.finite?
          end

          def record_rag_timeline(result, strategy, start_time)
            count = result[:count] || 0
            @timeline.record(
              category: :enrichment, key: 'rag:context_retrieval',
              direction: :inbound,
              detail: "#{count} entries via #{strategy}",
              from: 'apollo', to: 'pipeline',
              duration_ms: ((Time.now - start_time) * 1000).to_i
            )
          end

          def select_context_strategy(utilization:)
            explicit = @request.context_strategy
            if explicit && explicit != :auto
              log_step_info(:rag_context, :strategy_explicit, strategy: explicit)
              return explicit
            end

            skip_threshold    = Legion::Settings[:llm][:rag][:utilization_skip_threshold]
            compact_threshold = Legion::Settings[:llm][:rag][:utilization_compact_threshold]

            strategy = if utilization >= skip_threshold
                         :none
                       elsif utilization >= compact_threshold
                         :rag_compact
                       else
                         :rag
                       end
            log_step_info(:rag_context, :strategy_selected, strategy: strategy, utilization: utilization.round(3),
                                                            skip_threshold: skip_threshold, compact_threshold: compact_threshold)
            strategy
          end

          def estimate_utilization
            return 0.0 if @request.tokens[:max].nil? || @request.tokens[:max].zero?

            # G3: canonical messages — .text is the content projection.
            message_tokens = @request.messages.sum { |m| m.text.to_s.length / 4 }
            message_tokens.to_f / @request.tokens[:max]
          end

          def trivial_query?(query)
            max_chars = Legion::Settings[:llm][:rag][:trivial_max_chars]
            patterns = Legion::Settings[:llm][:rag][:trivial_patterns]

            normalized = query.strip.downcase.gsub(/[^a-z0-9\s]/, '')
            return true if patterns.any? { |p| normalized == p }
            return true if query.length <= max_chars && normalized.split.length <= 1

            false
          end

          def apollo_available?
            return true if defined?(::Legion::Extensions::Apollo::Runners::Knowledge)

            defined?(::Legion::Apollo) && ::Legion::Apollo.started?
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.rag_context.apollo_available')
            false
          end

          def apollo_retrieve(query:, strategy:)
            full_limit    = Legion::Settings[:llm][:rag][:full_limit]
            compact_limit = Legion::Settings[:llm][:rag][:compact_limit]
            confidence    = Legion::Settings[:llm][:rag][:min_confidence]
            limit = apply_gaia_context_limit(strategy == :rag_compact ? compact_limit : full_limit,
                                             strategy: strategy)
            log_step_debug(:rag_context, :apollo_query, strategy: strategy, limit: limit, min_confidence: confidence)

            public_only = public_knowledge_only?
            general = apollo_retrieve_general(query: query, limit: limit, confidence: confidence, public_only: public_only)
            if public_only
              # A public thread tag cannot establish ownership. Even general
              # search can return an older conversation archive by similarity.
              log_step_debug(:rag_context, :history_skipped, reason: :owner_scope_unavailable)
              public_result = normalize_apollo_result(general)
              entries = public_result[:entries].select { |entry| public_knowledge_entry?(entry: entry) }
              return merge_apollo_results(public_result.merge(entries: entries), limit: limit)
            end

            history = apollo_retrieve_conversation_history(query: query, limit: limit, confidence: confidence)
            merge_apollo_results(general, history, limit: limit)
          end

          # The host supplies an opaque login ID. It does not bind the caller
          # to an Apollo database principal. A real HTTP request always carries
          # its server-built path, even when identity falls back to the daemon.
          def public_knowledge_only?
            caller = @request.caller
            return false if caller.nil?
            return true if caller.is_a?(Hash) && (caller.key?(:path) || caller.key?('path'))

            %i[human external].include?(Legion::LLM::Inference::Profile.derive(caller))
          end

          def public_knowledge_entry?(entry:)
            # Apollo normally enforces visibility before ranking and omits the
            # scope in formatted results. Respect any stricter label retained.
            scope = entry[:access_scope] || entry['access_scope']
            return false unless scope.nil? || scope.to_s == 'global'

            !conversation_archive?(entry: entry)
          end

          def conversation_archive?(entry:)
            fields = entry.transform_keys(&:to_sym)
            fields[:source_channel].to_s == 'llm_context_curator' || fields[:content_type].to_s == 'conversation_turn' ||
              fields[:knowledge_domain].to_s == 'conversation_history' || fields[:domain].to_s == 'conversation_history' ||
              fields[:tags].to_s.include?('llm_conversation_history')
          end

          def filter_excluded_source_agents(result)
            excluded = Array(Legion::Settings[:llm][:rag][:exclude_source_agents])
            return result if excluded.empty?

            entries = Array(result[:entries])
            filtered = entries.reject { |e| excluded.include?((e[:source_agent] || e['source_agent']).to_s) }
            if filtered.size < entries.size
              log.debug(
                "[llm][steps][rag_context] action=source_agent_filter excluded=#{entries.size - filtered.size} " \
                "remaining=#{filtered.size} agents=#{excluded.inspect}"
              )
            end
            result.merge(entries: filtered, count: filtered.size)
          end

          def apollo_retrieve_general(query:, limit:, confidence:, public_only:, **)
            # Zero is Apollo's explicit global-only principal. Omitting it
            # would adopt the process's private identity.
            visibility = public_only ? { requesting_principal_id: 0 } : {}
            if defined?(::Legion::Extensions::Apollo::Runners::Knowledge)
              ::Legion::Extensions::Apollo::Runners::Knowledge.retrieve_relevant(
                query: query, limit: limit, min_confidence: confidence, **visibility
              )
            elsif defined?(::Legion::Apollo)
              begin
                if ::Legion::Apollo.started?
                  ::Legion::Apollo.retrieve(text: query, limit: limit, scope: public_only ? :global : :all, **visibility)
                else
                  log_step_debug(:rag_context, :apollo_query_skipped, reason: :not_started)
                  []
                end
              rescue StandardError => e
                handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.rag_context.apollo_retrieve')
                []
              end
            else
              []
            end
          end

          def apollo_retrieve_conversation_history(query:, limit:, confidence:)
            return nil unless conversation_history_retrieval_enabled?

            conversation_id = @request.conversation_id
            return nil if conversation_id.to_s.empty?

            tags = ['llm_conversation_history', "conversation:#{conversation_id}"]
            log_step_debug(:rag_context, :apollo_history_query, limit: limit, tag_count: tags.size)
            if defined?(::Legion::Extensions::Apollo::Runners::Knowledge)
              ::Legion::Extensions::Apollo::Runners::Knowledge.retrieve_relevant(
                query:          query,
                limit:          limit,
                min_confidence: confidence,
                tags:           tags,
                domain:         'conversation_history'
              )
            elsif defined?(::Legion::Apollo) && ::Legion::Apollo.started?
              ::Legion::Apollo.retrieve(
                text:   query,
                limit:  limit,
                scope:  :all,
                tags:   tags,
                domain: 'conversation_history'
              )
            end
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'llm.pipeline.steps.rag_context.apollo_history_retrieve',
                                conversation_id: conversation_id)
            nil
          end

          def conversation_history_retrieval_enabled?
            Legion::Settings[:llm][:rag][:conversation_history_enabled] == true
          end

          def merge_apollo_results(*results, limit:)
            normalized = results.map { |result| normalize_apollo_result(result) }
            entries = normalized.flat_map { |result| result[:entries] }
            result = filter_excluded_source_agents({
                                                     success: normalized.any? { |retrieval| retrieval[:success] },
                                                     entries: entries,
                                                     count:   entries.size
                                                   })

            # Preserve retrieval order. Excluded sources cannot consume the
            # shared budget or hide an allowed copy of the same fact.
            seen = Set.new
            entries = result[:entries].reject do |entry|
              identity = apollo_entry_identity(entry)
              identity && !seen.add?(identity)
            end.first(limit)
            result.merge(entries: entries, count: entries.size)
          end

          def normalize_apollo_result(result)
            case result
            when Hash
              entries = result[:success] == false ? [] : (result[:entries] || [])
              success = result[:success] == true
            when Array
              entries = result
              success = false
            when nil
              entries = []
              success = false
            else
              raise ArgumentError, 'Apollo retrieval must return a Hash, Array or nil'
            end
            raise ArgumentError, 'Apollo retrieval entries must be an Array of Hashes' unless entries.is_a?(Array) && entries.all?(Hash)

            # Empty arrays/nil are fallback results, not evidence of a successful
            # retrieval. An explicit success envelope can represent zero hits.
            { success: success || entries.any?, entries: entries }
          end

          def apollo_entry_identity(entry)
            fields = entry.transform_keys(&:to_sym)
            content_hash = fields[:content_hash]
            return [:content_hash, content_hash] unless content_hash.to_s.empty?

            id = fields[:id]
            return [:source_id, fields[:source].to_s, id] unless id.to_s.empty?

            digest = Legion::LLM::ContentHash.call(fields[:content])
            [:content, fields[:content_type].to_s, digest] if digest
          end

          # G3: pipeline messages are Canonical::Message — the query is the
          # last user message's canonical .text (a String).
          def extract_query
            @request.messages.select { |m| m.role.to_s == 'user' }
                    .then { |messages| messages.last&.text.to_s }
          end

          def apply_gaia_context_limit(limit, strategy:)
            gaia_limit = gaia_context_limit(strategy: strategy)
            return limit unless gaia_limit&.positive?

            [limit, gaia_limit].min
          end

          def gaia_context_limit(strategy:)
            window = gaia_advisory_value(:context_window)
            case window
            when Hash
              value = window[strategy] || window[strategy.to_s] ||
                      window[:limit] || window['limit'] ||
                      window[:max_entries] || window['max_entries'] ||
                      window[:context_limit] || window['context_limit']
              positive_integer(value)
            when Array
              window.size.positive? ? window.size : nil
            else
              positive_integer(window)
            end
          end

          def gaia_advisory_value(key)
            enrichment = @enrichments['gaia:advisory']
            return nil unless enrichment.respond_to?(:key?)

            data = enrichment[:data] || enrichment['data'] || {}
            return nil unless data.respond_to?(:key?)

            data[key] || data[key.to_s]
          end

          def positive_integer(value)
            return nil if value.nil?
            return nil if value.respond_to?(:empty?) && value.empty?

            integer = Integer(value)
            integer.positive? ? integer : nil
          rescue ArgumentError, TypeError => e
            handle_exception(e, level: :warn, handled: true, operation: 'llm.pipeline.steps.rag_context.positive_integer')
            nil
          end
        end
      end
    end
  end
end
