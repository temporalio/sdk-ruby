# frozen_string_literal: true

require 'temporalio/error'
require 'temporalio/worker/activity_executor'

# Runs activities on a ThreadContextThreadPool instead of the SDK's own pool. Similar to
# Temporalio::Worker::ActivityExecutor::ThreadPool, but with no shared default instance, so a pool
# must be passed in.
class ThreadContextActivityExecutor < Temporalio::Worker::ActivityExecutor
  ACTIVITY_CONTEXT_KEY = :temporal_activity_context

  def initialize(thread_pool)
    super()
    @thread_pool = thread_pool
  end

  def execute_activity(_defn, &)
    @thread_pool.execute(&)
  end

  def activity_context
    Thread.current[ACTIVITY_CONTEXT_KEY]
  end

  def set_activity_context(defn, context)
    Thread.current[ACTIVITY_CONTEXT_KEY] = context
    return unless defn.cancel_raise

    thread = Thread.current
    context&.cancellation&.add_cancel_callback do
      # The thread may have moved on to another activity by the time the cancel arrives.
      if thread[ACTIVITY_CONTEXT_KEY] == context
        thread.raise(Temporalio::Error::CanceledError.new('Activity canceled'))
      end
    end
  end
end
