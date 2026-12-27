# frozen_string_literal: true

require 'timeout'

class LlmSpecAuditFutures
  def initialize
    @pending = []
    @mutex = Mutex.new
  end

  def track(future:)
    return future unless future.is_a?(Concurrent::Promises::Future)

    @mutex.synchronize { @pending << future }
    future
  end

  def drain(timeout: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      batch = @mutex.synchronize { @pending.shift(@pending.length) }
      return true if batch.empty?

      batch.each do |future|
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise Timeout::Error, 'deferred tool audits did not drain before fixture teardown' unless remaining.positive? && future.wait!(remaining)
      end
    end
    raise Timeout::Error, 'deferred tool audits did not drain before fixture teardown'
  end
end

LLM_SPEC_AUDIT_FUTURES = LlmSpecAuditFutures.new.freeze

module LlmSpecDeferredToolAudits
  private

  def flush_deferred_tool_audits
    LLM_SPEC_AUDIT_FUTURES.track(future: super)
  end
end

Legion::LLM::Inference::Executor.prepend(LlmSpecDeferredToolAudits)
