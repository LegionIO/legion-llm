# frozen_string_literal: true

require 'digest'

require 'legion/logging/helper'
require 'legion/llm/errors'
require 'legion/llm/cache'
require 'legion/llm/router'
require 'legion/llm/token_estimation'
require 'legion/llm/inference/request'
require 'legion/llm/call/selection_dispatch'

module Legion
  module LLM
    class EmbeddingUnavailableError < LLMError; end

    module Call
      # The Router is the sole embedding selector. Select before consulting the
      # function-identity cache, and retry malformed attempts through the same
      # typed routing policy as provider failures.
      module Embeddings
        extend Legion::Logging::Helper

        CACHE_NORMALIZATION = 'none'

        class << self
          # Optional consumers share embedding request construction and Router
          # eligibility without dispatching or reporting expected unavailability.
          def available?(**)
            router = build_router(model: nil, provider: nil, instance: nil, dimensions: nil, request: nil, routing_seed: nil)
            router.lane_available?
          end

          def generate(text:, model: nil, dimensions: nil, task: :document,
                       provider: nil, instance: nil, request: nil, router: nil, routing_seed: nil, **, &)
            return not_started_result(model: model) unless LLM.started?

            validate_dimensions!(dimensions: dimensions)
            task = embedding_task(task: task)
            rtr = router || build_router(model: model, provider: provider, instance: instance,
                                         dimensions: dimensions, request: request, routing_seed: routing_seed)
            run_single(router: rtr, text: coerce_text(value: text),
                       dimensions: rtr.requested_embedding_dimensions || dimensions, task: task, &)
          end

          def generate_batch(texts:, model: nil, dimensions: nil, task: :document,
                             provider: nil, instance: nil, request: nil, router: nil, routing_seed: nil, **, &)
            return texts.map { not_started_result(model: model) } unless LLM.started?

            validate_dimensions!(dimensions: dimensions)
            task = embedding_task(task: task)
            rtr = router || build_router(model: model, provider: provider, instance: instance,
                                         dimensions: dimensions, request: request, routing_seed: routing_seed)
            run_batch(router: rtr, texts: texts.map { |text| coerce_text(value: text) },
                      dimensions: rtr.requested_embedding_dimensions || dimensions, task: task, &)
          end

          private

          def validate_dimensions!(dimensions:, **)
            return if dimensions.nil? || (dimensions.is_a?(Integer) && dimensions.positive?)

            raise ArgumentError, 'embedding dimensions must be a positive integer'
          end

          def embedding_task(task:, **)
            return task.to_sym if %w[document query].include?(task.to_s)

            raise ArgumentError, 'embedding task must be document or query'
          end

          def build_router(model:, provider:, instance:, dimensions:, request:, routing_seed:, **)
            req = request || build_request(model: model, provider: provider, instance: instance,
                                           dimensions: dimensions, routing_seed: routing_seed)
            Legion::LLM::Router.new(request: req, operation: :embed, body_model: model)
          end

          def build_request(model:, provider:, instance:, dimensions:, routing_seed:, **)
            routing = { model: model, provider: provider, instance: instance }.compact
            extra = dimensions ? { embedding_dimensions: dimensions } : {}
            if routing_seed
              Legion::LLM::Inference::Request.build_for_test(routing_seed: routing_seed, messages: [],
                                                             routing: routing, extra: extra)
            else
              Legion::LLM::Inference::Request.build(messages: [], routing: routing, extra: extra)
            end
          end

          def run_single(router:, text:, dimensions:, task:, **, &)
            router.maximum_attempts.times do
              attempt = router.next_attempt!
              policy = input_policy(attempt: attempt, task: task)
              chunks = prepare_chunks(text: text, policy: policy)
              unless chunks
                reject_unfit_input(router: router, attempt: attempt)
                next
              end

              key = cache_key(attempt: attempt, dimensions: dimensions, policy: policy, digest_source: text, chunks: chunks)
              cached = cache_get(key: key, attempt: attempt, dimensions: dimensions, policy: policy, chunks: chunks.size)
              if cached
                reported = cached.delete(:usage_reported)
                yield(input_tokens: reported ? cached[:tokens] : nil, cache_hit: true) if block_given?
                return cached.merge(cache_hit: true)
              end

              result = submit(attempt: attempt, chunks: chunks, dimensions: dimensions, &)
              unless result.success?
                terminal = classify_failure(router: router, result: result, attempt: attempt)
                raise terminal if terminal

                next
              end

              vectors = provider_vectors(value: result.value)
              reason = vectors_error(vectors: vectors, expected: chunks.size, dimensions: dimensions, attempt: attempt)
              vector = aggregate(vectors: vectors, weights: chunks.map(&:length)) unless reason
              reason ||= 'aggregated embedding is not a finite nonzero vector' unless valid_vector?(vector: vector)
              if reason
                terminal = malformed_retry(router: router, attempt: attempt, reason: reason)
                raise terminal if terminal

                next
              end

              payload = build_result(attempt: attempt, vector: vector, policy: policy, chunks: chunks.size)
              tokens = extract_tokens(value: result.value)
              payload[:tokens] = tokens || 0
              cache_set(key: key, payload: payload.merge(usage_reported: !tokens.nil?))
              return payload.merge(cache_hit: false)
            end

            raise routing_rejected(rejection: exhausted_rejection(router: router))
          end

          def run_batch(router:, texts:, dimensions:, task:, **, &)
            router.maximum_attempts.times do
              attempt = router.next_attempt!
              policy = input_policy(attempt: attempt, task: task)
              per_item_chunks = texts.map { |text| prepare_chunks(text: text, policy: policy) }
              if per_item_chunks.any?(&:nil?)
                reject_unfit_input(router: router, attempt: attempt)
                next
              end

              flat = per_item_chunks.flatten(1)
              result = submit(attempt: attempt, chunks: flat, dimensions: dimensions, &)
              unless result.success?
                terminal = classify_failure(router: router, result: result, attempt: attempt)
                raise terminal if terminal

                next
              end

              vectors = provider_vectors(value: result.value)
              reason = vectors_error(vectors: vectors, expected: flat.size, dimensions: dimensions, attempt: attempt)
              entries = reassemble_batch(per_item_chunks: per_item_chunks, flat_vectors: vectors, attempt: attempt, policy: policy) unless reason
              reason = 'aggregated embedding is not a finite nonzero vector' if entries&.any? { |entry| !valid_vector?(vector: entry[:vector]) }
              if reason
                terminal = malformed_retry(router: router, attempt: attempt, reason: reason)
                raise terminal if terminal

                next
              end

              return entries
            end

            raise routing_rejected(rejection: exhausted_rejection(router: router))
          end

          def reassemble_batch(per_item_chunks:, flat_vectors:, attempt:, policy:, **)
            cursor = 0
            per_item_chunks.each_with_index.map do |chunks, index|
              slice = flat_vectors[cursor, chunks.size]
              cursor += chunks.size
              vector = aggregate(vectors: slice, weights: chunks.map(&:length))
              build_result(attempt: attempt, vector: vector, policy: policy, chunks: chunks.size).merge(index: index)
            end
          end

          def classify_failure(router:, result:, attempt:, **)
            action = router.classify(dispatch_result: result, attempt_context: attempt)
            return routing_rejected(rejection: action.rejection) if action.terminal?

            nil
          end

          # Classify a complete malformed attempt, never keep a subset of chunks.
          def malformed_retry(router:, attempt:, reason:, **)
            outcome = Legion::Extensions::Llm::Routing::ProviderOutcome.new(kind: :malformed_output, reason: reason)
            failure = Legion::LLM::Call::SelectionDispatch::Result.failure(outcome: outcome)
            classify_failure(router: router, result: failure, attempt: attempt)
          end

          # A provider can return one usage report for the entire flattened
          # request. Record it before checking vector completeness or retrying.
          def submit(attempt:, chunks:, dimensions:, **, &)
            started = block_given? ? -> { yield(attempt: attempt) } : nil
            result = Legion::LLM::Call::SelectionDispatch.call(
              attempt_context: attempt, arguments: embed_arguments(chunks: chunks, dimensions: dimensions), on_submit: started
            )
            yield(input_tokens: extract_tokens(value: result.value)) if block_given? && result.success?
            result
          end

          def embed_arguments(chunks:, dimensions:, **)
            args = { text: chunks.one? ? chunks.first : chunks }
            args[:dimensions] = dimensions unless dimensions.nil?
            args
          end

          def routing_rejected(rejection:, **)
            Legion::LLM::Errors::RoutingRejected.new(rejection: rejection)
          end

          def exhausted_rejection(router:, **)
            used = router.maximum_attempts - router.attempts_remaining
            Legion::Extensions::Llm::Routing::Rejection.new(
              kind: :attempts_exhausted,
              reason: "embedding attempts exhausted after #{used} attempts",
              inventory_generation: Legion::Extensions::Llm::Inventory::Registry.snapshot.generation,
              candidate_counts: {}, http_status: 503
            )
          end

          def build_result(attempt:, vector:, policy:, chunks:, **)
            selection = attempt.selection
            {
              vector: vector, model: selection.model, provider: selection.provider_family,
              instance: selection.instance_id, tier: attempt.lane.tier, dimensions: vector.size, chunks: chunks,
              embedding_provenance: embedding_provenance(attempt: attempt, dimensions: vector.size, policy: policy)
            }
          end

          # A model's document/query prefix PAIR defines one space; task itself
          # only scopes the input cache. Unknown revisions isolate exact instances.
          def embedding_identity(attempt:, dimensions:, policy:, **)
            selection = attempt.selection
            evidence = attempt.lane.model_revision_evidence
            revision = evidence.value.to_s if evidence&.known? && !evidence.value.to_s.empty?
            {
              provider: selection.provider_family.to_s, model: selection.model.to_s,
              model_revision: revision, identity_source: revision ? 'revision' : 'instance',
              instance: revision ? nil : selection.instance_id.to_s,
              dimensions: dimensions,
              prefixes: policy.fetch(:prefixes),
              normalization: CACHE_NORMALIZATION
            }
          end

          def embedding_provenance(attempt:, dimensions:, policy:, **)
            identity = embedding_identity(attempt: attempt, dimensions: dimensions, policy: policy)
            identity.merge(space_id: Digest::SHA256.hexdigest(Legion::JSON.dump(identity)),
                           instance: attempt.selection.instance_id.to_s, task: policy.fetch(:task).to_s)
          end

          def cache_key(attempt:, dimensions:, policy:, digest_source:, chunks:, **)
            selection = attempt.selection
            widths = published_dimensions(attempt: attempt)
            dims = dimensions || (widths.first if widths&.one?) || 0
            identity = embedding_identity(attempt: attempt, dimensions: dims, policy: policy)
            identity[:task] = policy.fetch(:task).to_s
            identity[:input_digest] = Digest::SHA256.hexdigest(digest_source.to_s)
            identity[:chunk_bytes] = chunks.map(&:bytesize) if chunks.size > 1
            "#{cache_prefix}:#{selection.provider_family}:#{selection.model}:#{dims}:" \
              "#{Digest::SHA256.hexdigest(Legion::JSON.dump(identity))}"
          end

          def cache_get(key:, attempt:, dimensions:, policy:, chunks:, **)
            return nil unless cache_enabled?

            value = Cache.get(key)
            return nil unless value.is_a?(Hash)

            cached = value.transform_keys { |field| field.is_a?(String) ? field.to_sym : field }
            return nil unless cached[:chunks] == chunks
            return nil unless valid_vector?(vector: cached[:vector], dimensions: dimensions)
            return nil unless supported_width?(attempt: attempt, size: cached[:vector].size)
            return nil if cached[:dimensions] && cached[:dimensions] != cached[:vector].size

            payload = build_result(attempt: attempt, vector: cached[:vector], policy: policy, chunks: chunks)
            previous = cached[:embedding_provenance]
            return nil unless previous.is_a?(Hash)

            previous = previous.transform_keys { |field| field.is_a?(String) ? field.to_sym : field }
            return nil unless previous[:instance].is_a?(String) && !previous[:instance].empty?
            return nil unless previous[:prefixes].is_a?(Hash)

            previous[:prefixes] = previous[:prefixes].transform_keys { |field| field.is_a?(String) ? field.to_sym : field }
            expected = payload[:embedding_provenance]
            compatible = expected.all? do |field, value|
              (field == :instance && expected[:identity_source] == 'revision') || previous[field] == value
            end
            return nil unless compatible

            count = cached[:tokens]
            return if !count.nil? && !(count.is_a?(Integer) && count >= 0)

            payload[:tokens] = count || 0
            payload[:usage_reported] = cached.fetch(:usage_reported) { payload[:tokens].positive? } == true
            payload
          end

          def cache_set(key:, payload:, **)
            return unless cache_enabled?

            Cache.set(key, payload.merge(provider: payload[:provider].to_s, tier: payload[:tier]&.to_s), ttl: cache_ttl)
          end

          def cache_enabled?
            cache_settings[:enabled] != false
          end

          def cache_settings
            Legion::Settings[:llm][:embedding][:cache] || {}
          end

          def cache_prefix
            (cache_settings[:key_prefix] || 'llm:embed').to_s
          end

          def cache_ttl
            ttl = Legion::Settings[:llm][:embedding][:cache][:ttl]
            raise ArgumentError, 'embedding.cache.ttl must be a positive number' unless ttl.is_a?(Numeric) && ttl.real? && ttl.finite? && ttl.positive?

            ttl.ceil
          end

          def coerce_text(value:, **)
            utf8(value: extract_text(value: value))
          end

          def extract_text(value:, **)
            case value
            when String then value
            when Array
              value.filter_map { |entry| entry.is_a?(Hash) ? (entry[:text] || entry[:content]) : entry.to_s }
                   .map(&:strip).reject(&:empty?).join("\n")
            when Hash then (value[:text] || value[:content] || value.values.first).to_s
            else value.to_s
            end
          end

          def utf8(value:, **)
            text = value.dup
            text.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
            raise ArgumentError, 'invalid embedding input encoding' unless text.valid_encoding?

            text.encode!(Encoding::UTF_8)
          end

          # Freeze one policy per selected attempt. An in-flight settings reload
          # cannot relabel the bytes already sent, including in batch results.
          def input_policy(attempt:, task:, **)
            settings = Legion::Settings[:llm]
            options = settings[:embedding]
            prefixes = prefix_pair(model: attempt.selection.model, registry: options[:prefix_registry])
            prefix = prefixes.fetch(task)
            target = options[:chunk_target_tokens] * Legion::LLM::TokenEstimation::CHARS_PER_TOKEN
            evidence = attempt.lane.context_evidence
            max_bytes = if evidence.known?
                          limit = (evidence.value * settings[:router][:context_headroom_ppm]) / 1_000_000
                          limit - prefix.bytesize
                        end

            { prefixes: prefixes, task: task, max_chars: [target - prefix.length, 1].max, max_bytes: max_bytes,
              boundary_ratio: options[:chunk_boundary_ratio] }.freeze
          end

          def prepare_chunks(text:, policy:, **)
            return if policy[:max_bytes] && !policy[:max_bytes].positive?

            chunks = chunk_text(text: text, max_chars: policy[:max_chars], max_bytes: policy[:max_bytes], boundary_ratio: policy[:boundary_ratio])
            prefix = policy.fetch(:prefixes).fetch(policy.fetch(:task))
            return chunks if prefix.empty? || chunks.nil?

            chunks.map { |chunk| "#{prefix}#{chunk}" }
          end

          def reject_unfit_input(router:, attempt:, **)
            outcome = Legion::Extensions::Llm::Routing::ProviderOutcome.new(kind: :context_rejected, reason: 'embedding prefix and one character exceed the context')
            failure = Legion::LLM::Call::SelectionDispatch::Result.failure(outcome: outcome)
            terminal = classify_failure(router: router, result: failure, attempt: attempt)
            raise terminal if terminal
          end

          def prefix_pair(model:, registry:, **)
            base = model.to_s.split(':').first
            model_prefixes = registry[base] || registry[base.to_sym] || {}
            %i[document query].to_h do |task|
              prefix = model_prefixes[task] || model_prefixes[task.to_s]
              [task, utf8(value: prefix.to_s).freeze]
            end.freeze
          end

          def chunk_text(text:, max_chars:, max_bytes:, boundary_ratio:, **)
            return [text] if text.length <= max_chars && (max_bytes.nil? || text.bytesize <= max_bytes)

            chunks = []
            remaining = text
            until remaining.empty?
              piece = remaining[0, max_chars]
              # A byte cut can end within a character. Advance only past the
              # complete characters so the next piece starts with the full one.
              piece = piece.byteslice(0, max_bytes).scrub('') if max_bytes && piece.bytesize > max_bytes
              return if piece.empty?

              if piece.bytesize < remaining.bytesize
                boundary = chunk_boundary(slice: piece, max_chars: piece.length, boundary_ratio: boundary_ratio)
                piece = piece[0, boundary]
              end
              chunks << piece
              remaining = remaining.byteslice(piece.bytesize..)
            end
            chunks
          end

          def chunk_boundary(slice:, max_chars:, boundary_ratio: Legion::Settings[:llm][:embedding][:chunk_boundary_ratio], **)
            candidates = [slice.rindex("\n\n"), slice.rindex("\n"), slice.rindex('. '), slice.rindex(' ')]
            boundary = candidates.compact.max
            return max_chars unless boundary && boundary >= (max_chars * boundary_ratio)

            boundary + 1
          end

          # Canonical provider artifacts use :embedding; LexLLMAdapter's defined
          # callable contract uses :result. Do not guess at arbitrary objects or
          # unwrap nested vectors (which would silently discard malformed data).
          def provider_vectors(value:, **)
            raw = if value.is_a?(Hash)
                    value.key?(:embedding) ? value[:embedding] : value[:result]
                  else
                    value
                  end
            return [] unless raw.is_a?(Array)
            return [raw] if raw.first.is_a?(Numeric)

            raw
          end

          def valid_vector?(vector:, dimensions: nil, **)
            return false unless vector.is_a?(Array) && !vector.empty?
            return false if dimensions && vector.size != dimensions
            return false unless vector.all? { |number| number.is_a?(Numeric) && number.real? && number.finite? }

            vector.any? { |number| !number.zero? }
          end

          def published_dimensions(attempt:, **)
            evidence = attempt.lane.embedding_dimensions_evidence
            evidence.value if evidence&.known?
          end

          def supported_width?(attempt:, size:, **)
            widths = published_dimensions(attempt: attempt)
            !widths || widths.include?(size)
          end

          def vectors_error(vectors:, expected:, dimensions:, attempt:, **)
            return "expected #{expected} vectors, got #{vectors.size}" unless vectors.size == expected
            return 'embedding contains an invalid, nonfinite, or zero vector' unless vectors.all? { |vector| valid_vector?(vector: vector) }

            size = dimensions || vectors.first&.size
            return 'embedding dimensions are not published for this offering' if size && !supported_width?(attempt: attempt, size: size)
            return 'embedding dimensions do not match across the complete request' unless vectors.all? { |vector| vector.size == size }

            nil
          end

          # All chunks have already been validated together. Never drop, truncate,
          # pad, or normalize vectors. One chunk preserves the provider values.
          def aggregate(vectors:, weights:, **)
            return vectors.first if vectors.one?

            total_weight = weights.sum { |weight| [weight, 1].max }.to_f
            Array.new(vectors.first.size) do |index|
              vectors.each_with_index.sum { |vector, chunk| vector[index] * ([weights[chunk], 1].max / total_weight) }
            end
          end

          def extract_tokens(value:, **)
            usage = value.is_a?(Hash) ? value[:usage] : nil
            count = case usage
                    when Legion::Extensions::Llm::Canonical::Usage then usage.input_tokens
                    when Hash then usage[:input_tokens]
                    end
            count if count.is_a?(Integer) && count >= 0
          end

          def not_started_result(model:, **)
            { vector: nil, model: model, provider: nil, error: 'LLM not started' }
          end
        end
      end
    end
  end
end
