# frozen_string_literal: true

require 'temporalio/converters/payload_cache'

class RecordingPayloadCache < Temporalio::Converters::PayloadCache
  def initialize(get_error: nil, set_error: nil)
    super()
    @get_error = get_error
    @set_error = set_error
    @mutex = Mutex.new
    @entries = {}
    @looked_up_keys = []
    @stored_keys = []
  end

  def entries
    @mutex.synchronize { @entries.dup }
  end

  def looked_up_keys
    @mutex.synchronize { @looked_up_keys.dup }
  end

  def stored_keys
    @mutex.synchronize { @stored_keys.dup }
  end

  def get(key)
    @mutex.synchronize { @looked_up_keys << key }
    error = @get_error
    raise error if error

    @mutex.synchronize { @entries[key] }
  end

  def set(key, payload) # rubocop:disable Naming/PredicateMethod
    @mutex.synchronize { @stored_keys << key }
    error = @set_error
    raise error if error

    @mutex.synchronize { @entries[key] = payload }
    true
  end
end
