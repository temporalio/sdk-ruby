# frozen_string_literal: true

# A stand-in for a real connection. `query` only works while the connection is open, so the demo can
# prove that teardown actually happened.
class FakeDatabaseConnection
  attr_reader :id

  def initialize(id, registry)
    @id = id
    @registry = registry
    @open = true
  end

  def query(sql)
    raise "connection #{@id} is closed" unless @open

    "#{sql} -> 1 row (via connection #{@id})"
  end

  def close
    return unless @open

    @open = false
    @registry.connection_closed(self)
  end

  def open?
    @open
  end
end

# Hands out connections and records what happened to them. Every method is called from pool threads,
# so all state is behind a mutex.
class ConnectionRegistry
  def initialize
    @mutex = Mutex.new
    @next_id = 0
    @open = {}
    @created = 0
    @closed = 0
    @max_concurrently_open = 0
  end

  def open_connection
    @mutex.synchronize do
      @next_id += 1
      connection = FakeDatabaseConnection.new(@next_id, self)
      @open[@next_id] = connection
      @created += 1
      @max_concurrently_open = @open.size if @open.size > @max_concurrently_open
      connection
    end
  end

  def connection_closed(connection)
    @mutex.synchronize do
      @open.delete(connection.id)
      @closed += 1
    end
  end

  def stats
    @mutex.synchronize do
      { created: @created, closed: @closed, still_open: @open.size,
        max_concurrently_open: @max_concurrently_open }
    end
  end
end
