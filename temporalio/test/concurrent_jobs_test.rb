# frozen_string_literal: true

require 'one_shot_barrier'
require 'temporalio/error'
require 'temporalio/internal/concurrent_jobs'
require 'temporalio/worker/thread_pool'
require 'test'

class ConcurrentJobsTest < Test
  also_run_all_tests_in_fiber

  ConcurrentJobs = Temporalio::Internal::ConcurrentJobs

  def test_one_at_a_time_runs_every_job_on_the_caller_in_order
    caller = Fiber.current
    order = []
    results = ConcurrentJobs.run(4, concurrency: 1, spawn: ->(_job) { flunk('Spawned a helper') }) do |index|
      assert_same caller, Fiber.current
      order << index
      index * 10
    end

    assert_equal [0, 1, 2, 3], order
    assert_equal [0, 10, 20, 30], results
  end

  def test_runs_as_many_jobs_at_once_as_the_concurrency_allows
    barrier = OneShotBarrier.new(parties: 3)
    spawned = 0
    workers = Queue.new
    results = ConcurrentJobs.run(
      5,
      concurrency: 3,
      spawn: lambda do |job|
        spawned += 1
        run_in_background(&job)
      end
    ) do |index|
      workers << Fiber.current
      barrier.pass { index * 10 }
    end

    assert_equal [0, 10, 20, 30, 40], results
    refute barrier.timed_out?, 'Jobs did not run at once'
    assert_equal 3, barrier.peak
    assert_equal 2, spawned
    assert_equal 3, drain(workers).uniq.size
  end

  def test_caller_runs_every_job_when_its_helpers_cannot_start
    pool = Temporalio::Worker::ThreadPool.new(max_threads: 1)
    runs = Queue.new
    done = Queue.new
    # The caller holds the pool's only thread, so the helpers it queues there start only after it has run every job
    pool.execute do
      done << ConcurrentJobs.run(4, concurrency: 3, spawn: ->(job) { pool.execute(&job) }) do |index|
        runs << index
        index
      end
    rescue Exception => e # rubocop:disable Lint/RescueException
      done << e
    end

    assert_equal [0, 1, 2, 3], done.pop(timeout: 10)
    assert_eventually { assert_equal pool.scheduled_task_count, pool.completed_task_count }
    assert_equal [0, 1, 2, 3], drain(runs).sort
  ensure
    pool&.shutdown
  end

  def test_first_failure_stops_new_jobs_and_waits_for_running_ones
    started = Queue.new
    canceled = Queue.new
    ran = Queue.new
    finished = Queue.new
    failure_calls = Queue.new
    error = assert_raises(RuntimeError) do
      ConcurrentJobs.run(
        6,
        concurrency: 3,
        spawn: ->(job) { run_in_background(&job) },
        on_failure: lambda do
          failure_calls << true
          2.times { canceled << true }
        end
      ) do |index|
        ran << index
        if index == 1
          # Fails only once the other two jobs are running, so both must be waited for
          2.times { started.pop(timeout: 10) or raise 'Other jobs never started' }
          raise 'Job failed'
        end
        started << index
        canceled.pop(timeout: 10) or raise 'Never canceled'
        finished << index
        # Raised by the lower index, so the real failure must win over it rather than come first
        raise Temporalio::Error::CanceledError, 'Canceled' if index.zero?
      end
    end

    assert_equal 'Job failed', error.message
    assert_equal 1, failure_calls.size
    assert_equal [0, 1, 2], drain(ran).sort
    assert_equal [0, 2], drain(finished).sort
  end

  def test_on_failure_error_on_a_helper_does_not_escape_it
    caller = Fiber.current
    helper_started = Queue.new
    helper_exits = Queue.new
    error = assert_raises(RuntimeError) do
      ConcurrentJobs.run(
        2,
        concurrency: 2,
        spawn: lambda do |job|
          run_in_background do
            job.call
            helper_exits << :returned
          rescue Exception => e # rubocop:disable Lint/RescueException
            helper_exits << e
          end
        end,
        on_failure: -> { raise 'Callback failed' }
      ) do
        # The caller waits in its job until the helper has taken the other, so the failing job always runs on the helper
        if Fiber.current == caller
          helper_started.pop(timeout: 10) or raise 'Helper never started'
          next
        end
        helper_started << true
        raise 'Job failed'
      end
    end

    assert_equal 'Job failed', error.message
    assert_equal :returned, helper_exits.pop(timeout: 10)
  end

  def test_on_failure_error_on_the_caller_neither_hides_the_job_error_nor_skips_waiting
    caller = Fiber.current
    helper_started = Queue.new
    canceled = Queue.new
    finished = Queue.new
    error = assert_raises(RuntimeError) do
      ConcurrentJobs.run(
        2,
        concurrency: 2,
        spawn: ->(job) { run_in_background(&job) },
        on_failure: lambda do
          canceled << true
          raise 'Callback failed'
        end
      ) do
        # The caller fails its job only after the helper has taken the other, so on_failure raises on the caller while
        # the helper is still running
        if Fiber.current == caller
          helper_started.pop(timeout: 10) or raise 'Helper never started'
          raise 'Job failed'
        end
        helper_started << true
        canceled.pop(timeout: 10) or raise 'Never canceled'
        finished << true
      end
    end

    assert_equal 'Job failed', error.message
    assert_equal 1, finished.size
  end

  private

  def drain(queue)
    Array.new(queue.size) { queue.pop }
  end
end
