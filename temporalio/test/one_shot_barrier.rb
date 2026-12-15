# frozen_string_literal: true

# A one-shot barrier that also measures concurrency: whoever passes through is held back until a given number of
# parties are inside at once, then everyone is let through, and the barrier stays open. It records the most that were
# ever inside at once.
#
# A run that never gets that many inside at once is let through once the timeout passes, with {#timed_out?} set, so a
# test of concurrency fails on its assertions instead of hanging.
class OneShotBarrier
  def initialize(parties:, timeout: 10)
    @parties = parties
    @timeout = timeout
    @mutex = Mutex.new
    @opened_cond = ConditionVariable.new
    @inside = 0
    @peak = 0
    @opened = false
    @timed_out = false
  end

  def peak
    @mutex.synchronize { @peak }
  end

  def timed_out?
    @mutex.synchronize { @timed_out }
  end

  def pass
    @mutex.synchronize do
      @inside += 1
      @peak = [@peak, @inside].max
      @opened ||= @inside >= @parties
      locked_wait_until_opened
    end
    yield
  ensure
    @mutex.synchronize { @inside -= 1 }
  end

  private

  def locked_wait_until_opened
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
    until @opened
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if remaining <= 0
        @timed_out = true
        @opened = true
        break
      end
      @opened_cond.wait(@mutex, remaining)
    end
    @opened_cond.broadcast
  end
end
