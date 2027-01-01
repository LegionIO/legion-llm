# frozen_string_literal: true

require 'English'
require 'digest/sha2'
require 'legion/llm/inference/conversation'
require 'legion/logging/helper'

module Legion
  module LLM
    module API
      # One request owns one Rack body and at most one delivery receipt. Returning
      # from inference, serializing JSON and writing the last SSE event all precede
      # the server's final write and flush.
      class ResponseDelivery
        include Legion::Logging::Helper

        ENV_KEY = 'legion.llm.response_delivery'
        APPLIED_IDS = %i[adjustment_ids behavioral_synapse_ids trace_ids].freeze

        PlainAnswer = ::Data.define(:text)
        private_constant :PlainAnswer

        class << self
          # Called only by the renderer of a completed visible assistant reply.
          # JSON is rendered before #each, while SSE is rendered during #each.
          def rendered!(env:, executor:, response_id:, progress: nil, **, &render)
            return unless supported?(env: env)

            # An ordinary reply can reach the reader without applying an
            # advisory. Both checks share one rendering and one Rack finish.
            target = executor.rendered_reply_target(plain: true) if render && response_id.is_a?(String) && !response_id.strip.empty?
            text = target ? render.call : nil
            artifact_reply = nil
            receipt = if render
                        executor.delivery_receipt(on_artifact: ->(reply) { artifact_reply = reply }) { target ? text : render.call }
                      else
                        executor.delivery_receipt
                      end
            return unless receipt || (target && text.is_a?(String))

            delivery = env[ENV_KEY] ||= new(callbacks: env['rack.response_finished'])
            if receipt
              answer = artifact_reply
              if !answer && target && text.is_a?(String) && text.valid_encoding?
                answer = PlainAnswer.new(text.frozen? ? text : text.dup.freeze)
              end
              delivery.capture!(receipt: receipt, response_id: response_id, artifact_reply: answer)
            end
            return unless target && text.is_a?(String)

            # The stream verifier has checked this round's terminal bytes.
            # Earlier narration can precede them. The replay journal checks
            # the final candidate against the exact generated answer too.
            size = target[:terminal_bytes]
            if size && text.bytesize > size
              target = target.merge(displayed_signature: "wire:#{Digest::SHA256.hexdigest(text)}".freeze)
              text = text.byteslice(-size, size)
            end
            if size && progress
              signature = Legion::LLM::Inference::Conversation::ReplayState.progress_signature(items: progress)
              target = target.merge(progress_signature: signature)
            end
            return unless text.valid_encoding?

            digest = Legion::LLM::Inference::Conversation::ReplayState.legacy_signature(attributes: { role: :assistant, content: text })
            reference = Digest::SHA256.hexdigest(response_id).freeze unless response_id == target[:conversation_id].to_s
            delivery.capture_transcript!(target: target.merge(response_digest: reference), digest: digest) if digest
          end

          def rendered_transcript!(env:, executor:, **)
            return unless supported?(env: env)

            target = executor.rendered_reply_target
            return unless target

            delivery = env[ENV_KEY] ||= new(callbacks: env['rack.response_finished'])
            delivery.capture_transcript!(target: target, digest: yield)
          end

          def wrap(env:, body:, **)
            return body unless supported?(env: env)
            return body if body.is_a?(String) && !env.key?(ENV_KEY)

            delivery = env[ENV_KEY] ||= new(callbacks: env['rack.response_finished'])
            delivery.attach!(body: body)
          end

          private

          def supported?(env:)
            callbacks = env['rack.response_finished']
            callbacks.is_a?(Array) && !callbacks.frozen? && !env['async.callback']
          end
        end

        def initialize(callbacks:, **)
          @lock = Mutex.new
          @state = :pending
          callbacks << lambda do |env, status, headers, error|
            # Puma 8.2 runs this in ensure and can supply a nil error even when
            # the terminal chunk or socket flush failed after all yields returned.
            finish!(env: env, status: status, headers: headers, error: error || $ERROR_INFO)
          end
        end

        def inspect(**)
          "#<#{self.class.name}>"
        end

        def attach!(body:, **)
          @lock.synchronize do
            return self if body.equal?(self)
            return body unless @state == :pending

            @body = body.is_a?(String) ? [body] : body
            @state = :ready
          end
          self
        end

        def capture!(receipt:, response_id:, artifact_reply: nil, **)
          return unless receipt.is_a?(Hash)

          applied = receipt[:applied]
          return unless applied.is_a?(Hash)
          return if [receipt, applied].any? do |row|
            row.key?(:delivery_status) || row.key?(:outcome) || row[:error] || row.values_at(:success, :delivered).include?(false)
          end
          return if applied.key?(:identity) && applied[:identity] != receipt[:identity]
          return if applied.key?(:advisory_id) && applied[:advisory_id] != receipt[:advisory_id]
          return if applied.key?(:response_id) && applied[:response_id] != response_id

          scope = { conversation_id: applied[:conversation_id], exchange_id: applied[:exchange_id], response_id: response_id }
          scope.merge!(applied.slice(:context_key, :agent_id).compact)
          return unless [receipt[:identity], receipt[:advisory_id], *scope.values].all? { |id| identifier?(id: id) }

          return unless APPLIED_IDS.all? do |field|
            values = applied[field]
            values.is_a?(Array) && values.all? { |id| identifier?(id: id) }
          end

          ids = applied.slice(*APPLIED_IDS).transform_values { |values| values.uniq.map { |id| id.dup.freeze }.freeze }
          return if ids.values.all?(&:empty?)

          if applied.key?(:visible_adjustment_ids)
            visible = applied[:visible_adjustment_ids]
            return unless visible.is_a?(Array) && visible.size == 1 && ids[:adjustment_ids].include?(visible.first)

            ids[:visible_adjustment_ids] = [visible.first.dup.freeze].freeze
          end

          details = scope.transform_values { |id| id.dup.freeze }.merge(ids, delivery_status: :sent).freeze
          candidate = { identity: receipt[:identity].dup.freeze, advisory_id: receipt[:advisory_id].dup.freeze, applied: details }.freeze
          @lock.synchronize do
            return unless %i[pending reading].include?(@state)

            @state = :failed if @receipt && (@receipt != candidate || @artifact_reply != artifact_reply)
            @receipt ||= candidate
            @artifact_reply ||= artifact_reply.dup.freeze if artifact_reply
          end
          nil
        end

        def capture_transcript!(target:, digest:, **)
          field = target[:plain] ? :answer_digest : :digest
          candidate = target.merge(field => digest.freeze).freeze
          @lock.synchronize do
            return unless %i[pending reading].include?(@state)

            # One write can prove both the exact server-tool transcript
            # and its final answer. All shared identifiers must agree.
            if @transcript
              candidate = @transcript.merge(candidate) do |_key, original, value|
                @state = :failed unless original == value
                original
              end.freeze
            end
            @transcript = candidate
          end
          nil
        end

        # Deliberately expose only Rack's each/close protocol. Delegating to_ary
        # lets a server extract an array before writing, bypassing this observer.
        def each
          return enum_for(:each) unless block_given?

          body = @lock.synchronize do
            return unless @state == :ready

            @state = :reading
            @body
          end
          consumed = false
          body.each do |chunk|
            written = false
            begin
              yield chunk
              written = true
              consumed = true unless chunk.empty?
            ensure
              # A streaming renderer may catch a client disconnect itself.
              @lock.synchronize { @state = :failed } unless written
            end
          end
          @lock.synchronize { @state = :consumed if consumed && @state == :reading }
        end

        def close
          body = @lock.synchronize do
            return unless @body

            current = @body
            @body = nil
            @state = :failed unless @state == :consumed && $ERROR_INFO.nil?
            current
          end
          # Rack permits bodies with or without a close method.
          body.close if body.respond_to?(:close)
          @lock.synchronize { @state = :closed if @state == :consumed }
        end

        private

        def identifier?(id:)
          id.is_a?(String) && id.valid_encoding? && !id.strip.empty?
        end

        def confirmed_plain?(state:, transcript:, receipt:)
          return false unless state.is_a?(Legion::LLM::Inference::Conversation::ReplayState)
          return false unless transcript[:plain] && transcript[:answer_digest]
          return false if transcript[:displayed_signature] || transcript[:progress_signature]

          scope = transcript[:conversation_id]
          return false unless scope.is_a?(Legion::LLM::Inference::Conversation::HistoryKey)
          return false unless scope.public_id == receipt.dig(:applied, :conversation_id)
          return false unless state.delivered_reply?(response_id: receipt.dig(:applied, :response_id))

          # A repeated Rack write can find an earlier binding for these IDs.
          # Check its visibility too, even when this transcript looks plain.
          answer = state.delivered_answer
          return false unless answer
          return false if answer[:displayed_signature] || answer[:progress_signature]

          answer[:message_id] == transcript[:message_id] && answer[:delivered_prompt_id] == transcript[:prompt_id] &&
            answer[:signature] == transcript[:answer_digest]
        end

        def finish!(env:, status:, headers:, error:)
          receipt, transcript, artifact_reply = @lock.synchronize do
            pending = @state == :closed ? [@receipt, @transcript, @artifact_reply] : nil
            @receipt = @transcript = @artifact_reply = nil
            @state = :finished
            pending
          end
          return unless (receipt || transcript) && status == 200 && headers && error.nil?
          return if env['sinatra.error'] || env['puma.connection_closed?']&.call

          state = Legion::LLM::Inference::Conversation.record_rendered_reply(**transcript) if transcript
          return unless receipt

          # Standalone hosts may omit GAIA or load a version without receipts.
          return unless defined?(Legion::Gaia) && Legion::Gaia.respond_to?(:record_response_applied)

          # Reuse the same short-lived reader after the host verifies the
          # terminal response. No rendered text enters the receipt.
          if artifact_reply.is_a?(PlainAnswer)
            artifact_reply = confirmed_plain?(state:, transcript:, receipt:) ? artifact_reply.text : nil
          end
          reader = artifact_reply ? -> { artifact_reply } : nil
          Legion::Gaia.record_response_applied(**receipt, &reader)
        rescue IOError, SystemCallError => e
          handle_exception(e, level: :warn, operation: :record_response_delivery)
        ensure
          artifact_reply = nil
        end
      end
    end
  end
end
