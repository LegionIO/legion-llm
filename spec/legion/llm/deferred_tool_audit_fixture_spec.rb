# frozen_string_literal: true

require 'spec_helper'

RSpec.describe LlmSpecAuditFutures do
  subject(:tracker) { described_class.new }

  it 'waits for accepted deferred work before allowing the next settings reset' do
    future = Concurrent::Promises.resolvable_future
    waiting = Queue.new
    allow(future).to receive(:wait!).and_wrap_original do |original, timeout|
      waiting << true
      original.call(timeout)
    end
    expect(tracker.track(future: future)).to equal(future)
    worker = Thread.new { tracker.drain }
    expect(waiting.pop(timeout: 5)).to be(true)
    expect(worker).to be_alive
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
