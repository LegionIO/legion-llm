# frozen_string_literal: true

require 'spec_helper'

RSpec.describe LlmSpecAuditFutures do
  subject(:tracker) { described_class.new }

  it 'waits for accepted deferred work before allowing the next settings reset' do
    future = Concurrent::Promises.resolvable_future
    waiting = Queue.new
    expect(tracker.track(future: future)).to equal(future)
    worker = Thread.new do
      waiting << true
      tracker.drain
    end
    expect(waiting.pop(timeout: 5)).to be(true)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    Thread.pass while worker.alive? && !worker.stop? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    expect(worker).to be_alive
    expect(worker).to be_stop
    future.fulfill(:completed)
    expect(worker.value).to be(true)
  ensure
    future&.fulfill(:cleanup) unless future&.resolved?
    worker&.join(5)
  end

  it 'retains synchronous return values and bounds an unresolved job' do
    expect(tracker.track(future: :synchronous)).to eq(:synchronous)
    future = Concurrent::Promises.resolvable_future
    tracker.track(future: future)
    expect { tracker.drain(timeout: 0.01) }.to raise_error(Timeout::Error, /did not drain before fixture teardown/)
  ensure
    future&.fulfill(:cleanup) unless future&.resolved?
  end

  it 'surfaces deferred failures while the originating example still owns its fixtures' do
    failure = IOError.new('fixture failure')
    future = Concurrent::Promises.rejected_future(failure)
    tracker.track(future: future)
    expect { tracker.drain }.to raise_error(failure)
  end
end
