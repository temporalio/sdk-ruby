# frozen_string_literal: true

require 'temporalio/worker/activity_executor'

# Runs activities on a ThreadContextThreadPool instead of the SDK's own pool. Identical to
# Temporalio::Worker::ActivityExecutor::ThreadPool apart from which pool it holds.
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

  def set_activity_context(_defn, context)
    Thread.current[ACTIVITY_CONTEXT_KEY] = context
  end
end
