# frozen_string_literal: true

require_relative 'thread_context_thread_pool'

# Opens one connection per pool thread and closes it when that thread exits. The connection is
# reused by every activity that lands on the thread.
#
# The same instance is shared by every thread in the pool, so it holds no per-thread state itself --
# the connection lives in a thread local, set inside `call`.
class DatabaseThreadContext < ThreadContextThreadPool::ThreadContext
  CONNECTION_KEY = :demo_database_connection

  # @return [FakeDatabaseConnection] The connection belonging to the calling thread.
  def self.current_connection
    Thread.current[CONNECTION_KEY] ||
      raise("no database connection on #{Thread.current.name.inspect}")
  end

  def initialize(registry)
    super()
    @registry = registry
  end

  def call
    connection = @registry.open_connection
    Thread.current[CONNECTION_KEY] = connection
    yield
  ensure
    # Runs on every exit path, including ThreadContextThreadPool#kill.
    Thread.current[CONNECTION_KEY] = nil
    connection&.close
  end
end
