# frozen_string_literal: true

require 'net/http'
require 'openssl'
require 'timeout'
require 'uri'
require 'legion/json'
require 'securerandom'

require 'legion/logging/helper'
module Legion
  module LLM
    module Call
      module DaemonClient
        extend Legion::Logging::Helper

        module_function

        def state_mutex
          @state_mutex ||= Mutex.new
        end

        # Returns true if the daemon is reachable and healthy.
        # Returns false immediately if daemon_url is nil.
        # Caches a positive health check for the configured health_cache_ttl seconds.
        # An unhealthy result is not cached — rechecks on every call.
        def available?
          return false if daemon_url.nil?

          now = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          cached_healthy = state_mutex.synchronize do
            @healthy == true && @health_checked_at && (now - @health_checked_at) < Legion::Settings[:llm][:daemon][:health_cache_ttl]
          end
          return true if cached_healthy

          result = check_health
          record_health(result) if result
          result
        end

        # POSTs a chat request to the daemon REST API.
        # Returns a status hash based on the HTTP response code.
        def chat(message:, request_id: nil, context: {}, tier_preference: :auto, model: nil, provider: nil)
          request_id ||= SecureRandom.uuid

          body = {
            message:         message,
            request_id:      request_id,
            context:         context,
            tier_preference: tier_preference
          }
          body[:model]    = model    if model
          body[:provider] = provider if provider

          response = http_post('/api/llm/chat', body)
          interpret_response(response)
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.daemon_client.chat', request_id: request_id)
          mark_unhealthy
          { status: :unavailable, error: e.message }
        end

        # Returns the daemon URL from settings, cached after first read.
        # Returns nil if settings are unavailable or the key is missing.
        def daemon_url
          state_mutex.synchronize do
            return @daemon_url if defined?(@daemon_url)

            @daemon_url = fetch_daemon_url
          end
        end

        # Clears all cached state. Returns self for chaining.
        def reset!
          state_mutex.synchronize do
            remove_instance_variable(:@daemon_url) if defined?(@daemon_url)
            @healthy           = nil
            @health_checked_at = nil
          end
          self
        end

        # GETs /api/health. Returns true on 200, false otherwise.
        # Updates @healthy and @health_checked_at.
        def check_health
          response = http_get('/api/health')
          healthy = response.code == '200'
          record_health(healthy)
          log.info("Daemon health check result=#{healthy ? 'healthy' : 'unhealthy'} url=#{daemon_url}")
          healthy
        rescue StandardError => e
          handle_exception(e, level: :warn)
          mark_unhealthy
          false
        end

        # Marks the daemon as unhealthy and records the timestamp.
        def mark_unhealthy
          log.warn("Daemon marked unhealthy url=#{daemon_url}")
          record_health(false)
        end

        # Builds and sends a GET request. Returns Net::HTTPResponse.
        def http_get(path)
          uri     = URI.parse("#{daemon_url}#{path}")
          http    = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = (uri.scheme == 'https')
          http.open_timeout = Legion::Settings[:llm][:daemon][:health_open_timeout]
          http.read_timeout = Legion::Settings[:llm][:daemon][:health_read_timeout]
          request = Net::HTTP::Get.new(uri.request_uri)
          request['Content-Type'] = 'application/json'
          http.request(request)
        end

        # POSTs a conversation-level inference request to the daemon REST API.
        # Pass only the declared turn fields. The bearer credential belongs to
        # this HTTP request and must stay out of the JSON body and caller data.
        def inference(messages:, tools: [], model: nil, provider: nil, caller: nil, conversation_id: nil,
                      request_id: nil, in_reply_to: nil, bearer_token: nil,
                      timeout: Legion::Settings[:llm][:daemon][:inference_timeout], **controls)
          body = { messages: messages, tools: tools }
          body[:model]           = model           if model
          body[:provider]        = provider        if provider
          body[:caller]          = caller          if caller
          body[:conversation_id] = conversation_id if conversation_id
          body[:request_id]      = request_id      if request_id
          body[:in_reply_to]     = in_reply_to     if in_reply_to
          fields, limit = inference_controls(controls: controls, streaming: block_given?)
          body.merge!(fields)
          options = { timeout: timeout }
          options[:maximum_attempts] = limit if limit
          options[:bearer_token] = bearer_token unless bearer_token.nil?
          response = http_post('/api/llm/inference', body, **options)
          interpret_inference_response(response)
        rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError, Net::HTTPBadResponse => e
          handle_exception(e, level: :warn, operation: 'llm.daemon_client.inference', conversation_id: conversation_id)
          mark_unhealthy
          { status: :unavailable, error: e.message }
        end

        # Translate the documented native options into wire fields only.
        # The daemon validates routing policy against its own snapshot.
        def inference_controls(controls:, streaming:, **)
          disabled = %i[routing routing_headers trusted_constraints routing_seed provider_pin model_pin instance_pin tier_pin stream_observer]
          headers = controls[:headers]
          raise ArgumentError, 'daemon inference supports non-streaming requests only' if streaming || controls[:stream] || controls[:streaming]
          if controls.slice(*disabled).compact.any? || (headers.is_a?(Hash) && headers.keys.any? { |key| key.to_s.match?(/\A(?:HTTP_)?X[-_]LEGION[-_]/i) })
            raise ArgumentError, 'use named inference controls instead of raw routing fields'
          end

          body = controls.slice(:system, :tokens, :max_tokens, :max_output_tokens, :max_completion_tokens, :num_predict,
                                :generation, :thinking, :temperature, :top_p, :top_k, :seed, :frequency_penalty, :presence_penalty,
                                :stop, :stop_sequences, :response_format, :tool_choice, :schema, :json_schema,
                                :history_mode, :idempotency_key, :tier).compact
          raise ArgumentError, 'history_mode must be replay or delta' if body.key?(:history_mode) && !%w[replay delta].include?(body[:history_mode].to_s)

          names = controls.values_at(:instance, :instance_id, :provider_instance).compact
          unless names.empty?
            raise ArgumentError, 'instance must be a nonempty name' unless names.all? { |name| name.is_a?(String) || name.is_a?(Symbol) }

            instances = names.map { |name| name.to_s.strip }.uniq
            raise ArgumentError, 'supply one nonempty instance' unless instances.one? && !instances.first.empty?

            body[:instance] = instances.first
          end

          limits = controls.values_at(:maximum_attempts, :max_attempts).compact.uniq
          raise ArgumentError, 'maximum_attempts must be one positive integer' unless limits.empty? || (limits.one? && limits.first.is_a?(Integer) && limits.first.positive?)

          [body, limits.first]
        end
        private_class_method :inference_controls

        # Builds and sends a POST request with a JSON body.
        # Returns Net::HTTPResponse.
        # The optional timeout: keyword overrides the default read timeout.
        def http_post(path, body, timeout: Legion::Settings[:llm][:daemon][:read_timeout], bearer_token: nil, maximum_attempts: nil, **)
          uri = URI.parse("#{daemon_url}#{path}")
          http = if bearer_token.nil?
                   Net::HTTP.new(uri.host, uri.port)
                 else
                   authenticated_http(uri: uri, bearer_token: bearer_token)
                 end
          http.use_ssl = (uri.scheme == 'https')
          http.open_timeout = Legion::Settings[:llm][:daemon][:open_timeout]
          http.read_timeout = timeout
          request = Net::HTTP::Post.new(uri.request_uri)
          request['Content-Type'] = 'application/json'
          request['X-Legion-Max-Attempts'] = maximum_attempts.to_s if maximum_attempts
          request['Authorization'] = "Bearer #{bearer_token}" unless bearer_token.nil?
          request.body = Legion::JSON.dump(body)
          http.request(request)
        end

        # Maps an HTTP response to a status hash.
        # Follows the Legion API format: { data: {...} } for success,
        # { error: {...} } for failure.
        def interpret_response(response)
          code   = response.code.to_i
          parsed = safe_parse(response.body)

          case code
          when 200
            { status: :immediate, body: parsed.fetch(:data, parsed) }
          when 201
            { status: :created, body: parsed.fetch(:data, parsed) }
          when 202
            data = parsed.fetch(:data, {})
            { status: :accepted, request_id: data[:request_id], poll_key: data[:poll_key] }
          when 403
            log.warn("Daemon returned 403 Denied url=#{daemon_url}")
            { status: :denied, error: parsed.fetch(:error, parsed) }
          when 429
            retry_after = extract_retry_after(response, parsed)
            log.warn("Daemon returned 429 RateLimited url=#{daemon_url} retry_after=#{retry_after}")
            { status: :rate_limited, retry_after: retry_after }
          when 503
            { status: :unavailable }
          else
            { status: :error, code: code, body: parsed }
          end
        end

        # ── private helpers ────────────────────────────────────────────────

        def authenticated_http(uri:, bearer_token:, **)
          raise ArgumentError, 'Invalid daemon bearer token' unless bearer_token.is_a?(String) && bearer_token.ascii_only? && bearer_token.match?(/\A[!-~]+\z/)

          host = uri.hostname
          host = '127.0.0.1' if uri.scheme == 'http' && host == 'localhost'
          local = uri.scheme == 'http' && %w[127.0.0.1 ::1].include?(host)
          raise ArgumentError, 'Use HTTPS for remote daemon credentials' unless uri.scheme == 'https' || local

          Net::HTTP.new(host, uri.port, nil)
        end

        def fetch_daemon_url
          daemon = Legion::Settings[:llm]&.[](:daemon) || {}
          return nil if daemon[:enabled] == false

          daemon[:url]
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'llm.daemon_client.fetch_daemon_url')
          nil
        end

        def record_health(healthy)
          state_mutex.synchronize do
            @healthy = healthy == true
            @health_checked_at = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          end
        end

        def safe_parse(body)
          return {} if body.nil? || body.strip.empty?

          Legion::JSON.load(body)
        rescue Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: 'llm.daemon_client.parse_response')
          {}
        end

        def extract_retry_after(response, parsed)
          from_body = parsed.dig(:error, :retry_after) || parsed[:retry_after]
          return from_body.to_i if from_body

          header = response['Retry-After']
          return header.to_i if header

          0
        end

        # Maps an HTTP response from /api/llm/inference to a structured status hash.
        # On 200 returns :ok with structured inference fields extracted from the body.
        # All other codes follow the same error handling as interpret_response.
        def interpret_inference_response(response)
          code   = response.code.to_i
          parsed = safe_parse(response.body)

          if code == 200
            data = parsed.fetch(:data, parsed)
            return {
              status: :ok,
              data:   {
                request_id:    data[:request_id],
                content:       data[:content],
                tool_calls:    data[:tool_calls] || [],
                stop_reason:   data[:stop_reason],
                model:         data[:model],
                input_tokens:  data[:input_tokens],
                output_tokens: data[:output_tokens]
              }.merge(data.slice(:requires_tool_result, :response_id))
            }
          end

          case code
          when 403
            log.warn("Daemon returned 403 Denied url=#{daemon_url}")
            { status: :denied, error: parsed.fetch(:error, parsed) }
          when 429
            retry_after = extract_retry_after(response, parsed)
            log.warn("Daemon returned 429 RateLimited url=#{daemon_url} retry_after=#{retry_after}")
            { status: :rate_limited, retry_after: retry_after }
          when 503
            { status: :unavailable }
          else
            { status: :error, code: code, body: parsed }
          end
        end

        private_class_method :state_mutex, :authenticated_http, :fetch_daemon_url, :record_health, :safe_parse, :extract_retry_after,
                             :interpret_inference_response
      end
    end
  end
end
