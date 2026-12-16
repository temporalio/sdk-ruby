# frozen_string_literal: true

require 'temporalio/error'

module Temporalio
  module Internal
    # Runs independent jobs, at most a given number at once, and returns their results in job order.
    #
    # The caller runs jobs alongside the helpers it spawns. A helper that starts late, such as one queued behind a full
    # thread pool that the caller itself is running on, finds no jobs left and the caller does not wait for it, so it
    # can only slow the jobs down, never deadlock them.
    #
    # @!visibility private
    class ConcurrentJobs
      # @param count [Integer] Number of jobs, each identified by its index.
      # @param concurrency [Integer] Most jobs to run at once.
      # @param spawn [Proc] Runs the given proc on another thread or fiber.
      # @param on_failure [Proc, nil] Called once when the first job raises, while other jobs may still be running. If
      #   it raises, its error is ordered after every job's.
      # @yield [index] Runs one job.
      # @yieldparam index [Integer] Index of the job.
      # @return [Array<Object>] What each job returned, by index.
      # @raise [Exception] Once every started job has finished, the first error in job order that is not a
      #   cancellation, or else the first error. Jobs that had not started when one raised never run.
      def self.run(count, concurrency:, spawn:, on_failure: nil, &job)
        return Array.new(count, &job) if concurrency <= 1 || count <= 1

        new(count, on_failure, &job).run(concurrency, spawn)
      end

      private_class_method :new

      # @!visibility private
      def initialize(count, on_failure, &job)
        @count = count
        @on_failure = on_failure
        @job = job
        @mutex = Mutex.new
        @helpers_done = ConditionVariable.new
        @next_index = 0
        @running_helpers = 0
        @results = Array.new(count)
        @errors = {}
      end

      # @!visibility private
      def run(concurrency, spawn)
        # A proc rather than a lambda, since a fiber scheduler may pass it arguments, as Async passes its task
        helper = proc { help } #: ^() -> void
        ([concurrency, @count].min - 1).times { spawn.call(helper) }
        run_jobs_from(take_next_index)
        @mutex.synchronize { @helpers_done.wait(@mutex) while @running_helpers.positive? }
        error = first_error
        raise error if error

        @results
      end

      private

      def help
        # Counted as running in the same step that takes a job, so a helper that starts after the jobs have run out is
        # never waited for
        index = @mutex.synchronize do
          taken = locked_take_index
          @running_helpers += 1 if taken
          taken
        end
        return unless index

        begin
          run_jobs_from(index)
        ensure
          @mutex.synchronize do
            @running_helpers -= 1
            @helpers_done.broadcast if @running_helpers.zero?
          end
        end
      end

      def run_jobs_from(index)
        while index
          run_job(index)
          index = take_next_index
        end
      end

      def take_next_index
        @mutex.synchronize { locked_take_index }
      end

      def locked_take_index
        return nil if !@errors.empty? || @next_index >= @count

        index = @next_index
        @next_index += 1
        index
      end

      def run_job(index)
        result = @job.call(index)
        @mutex.synchronize { @results[index] = result }
      rescue Exception => e # rubocop:disable Lint/RescueException
        # Errors are kept rather than raised, since one raised on a helper never reaches the caller, and one raised on
        # the caller would stop it from waiting for its helpers
        first = @mutex.synchronize do
          @errors[index] = e
          @errors.size == 1
        end
        begin
          @on_failure&.call if first
        rescue Exception => e # rubocop:disable Lint/RescueException
          # Placed after every job's error, since the job's error is the actual failure
          @mutex.synchronize { @errors[@count] = e }
        end
      end

      def first_error
        @errors.min_by { |index, error| [error.is_a?(Error::CanceledError) ? 1 : 0, index] }&.last
      end
    end
  end
end
