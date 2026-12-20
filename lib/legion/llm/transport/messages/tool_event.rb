# frozen_string_literal: true

require 'digest'
require 'legion/llm/transport/message'

module Legion
  module LLM
    module Transport
      module Messages
        class ToolEvent < Legion::LLM::Transport::Message
          def type        = 'llm.audit.tool'
          def exchange    = Legion::LLM::Transport::Exchanges::Audit
          def routing_key = "audit.tool.#{@options[:tool_name]}"
          def priority    = 0
          def encrypt?    = Legion::Settings[:llm][:compliance][:encrypt_audit] == true
          def expiration  = nil

          def headers
            super.merge(tool_headers).merge(classification_headers)
          end

          # Preserve the receipt when a large argument would displace it.
          # Only project the wire copy and account for encryption expansion.
          def encode_message
            return @audit_encoded_message if @audit_encoded_message

            limit = self.class.max_payload_bytes
            encoded = super
            return @audit_encoded_message = encoded if fits_payload?(encoded: encoded, limit: limit)

            call = @options[:tool_call]
            if call && call[:arguments]
              raw = Legion::JSON.dump(call[:arguments])
              omission = { audit_omitted: true, bytes: raw.bytesize, sha256: Digest::SHA256.hexdigest(raw) }
              if raw.bytesize > Legion::JSON.dump(omission).bytesize
                @options = @options.merge(tool_call: call.merge(arguments: omission))
                encoded = super
                return @audit_encoded_message = encoded if fits_payload?(encoded: encoded, limit: limit)
              end
            end
            if @options[:result].is_a?(String) && @options.dig(:tool_call, :result_sha256)
              @options = @options.merge(result: '', tool_call: @options[:tool_call].merge(result_truncated: true))
              encoded = super
              return @audit_encoded_message = encoded if fits_payload?(encoded: encoded, limit: limit)
            end

            raise Legion::Transport::PayloadTooLarge, "tool audit metadata exceeds transport limit of #{limit} bytes"
          end

          private

          def fits_payload?(encoded:, limit:)
            encoded.bytesize <= limit && (!encrypt? || Legion::JSON.dump(message).bytesize <= limit)
          end

          def message_id_prefix = 'audit_tool'

          def tool_headers
            tc = @options[:tool_call] || {}
            src = tc[:source] || {}
            h = {}
            tool_name = tc[:name] || @options[:tool_name]
            h['x-legion-tool-name']          = tool_name.to_s    if tool_name
            h['x-legion-tool-source-type']   = src[:type].to_s   if src[:type]
            h['x-legion-tool-source-server'] = src[:server].to_s if src[:server]
            h['x-legion-tool-status']        = tc[:status].to_s  if tc[:status]
            h
          end

          def classification_headers
            cls = @options[:classification] || {}
            h = {}
            h['x-legion-classification'] = cls[:level].to_s if cls[:level]
            h['x-legion-contains-phi']   = cls[:contains_phi].to_s unless cls[:contains_phi].nil?
            h
          end
        end
      end
    end
  end
end
