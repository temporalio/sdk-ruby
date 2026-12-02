# frozen_string_literal: true

require 'temporalio/api'
require 'temporalio/converters/payload_cache'

module Temporalio
  module Converters
    # In-memory {PayloadCache} that evicts the least recently used payload once either limit is reached.
    #
    # Payloads are kept serialized, and every {#get} returns a new payload.
    #
    # @note WARNING: This API is experimental and may change in the future.
    #
    # @!visibility private
    class InMemoryPayloadCache < PayloadCache
      DEFAULT_MAX_TOTAL_BYTES = 64 * 1024 * 1024

      DEFAULT_MAX_ENTRIES = 10_000

      # Create an in-memory payload cache.
      #
      # @param max_total_bytes [Integer] Maximum total serialized size, in bytes, of all cached payloads. A payload
      #   larger than this is not cached. Must be a non-negative Integer.
      # @param max_entries [Integer] Maximum number of cached payloads. Zero caches nothing. Must be a non-negative
      #   Integer.
      def initialize(max_total_bytes: DEFAULT_MAX_TOTAL_BYTES, max_entries: DEFAULT_MAX_ENTRIES)
        super()
        unless max_total_bytes.is_a?(Integer) && max_total_bytes >= 0
          raise ArgumentError, 'max_total_bytes must be a non-negative Integer'
        end
        unless max_entries.is_a?(Integer) && max_entries >= 0
          raise ArgumentError, 'max_entries must be a non-negative Integer'
        end

        @max_total_bytes = max_total_bytes
        @max_entries = max_entries
        @mutex = Mutex.new
        @entries = {}
        @total_bytes = 0
      end

      # (see PayloadCache#get)
      def get(key)
        serialized = @mutex.synchronize do
          value = @entries.delete(key)
          @entries[key] = value unless value.nil?
          value
        end
        Api::Common::V1::Payload.decode(serialized) if serialized
      end

      # (see PayloadCache#set)
      def set(key, payload) # rubocop:disable Naming/PredicateMethod
        serialized = payload.to_proto
        return false if serialized.bytesize > @max_total_bytes || @max_entries.zero?

        @mutex.synchronize do
          existing = @entries.delete(key)
          @total_bytes -= existing.bytesize if existing
          while @entries.size >= @max_entries || @total_bytes + serialized.bytesize > @max_total_bytes
            _, evicted = @entries.shift
            break unless evicted

            @total_bytes -= evicted.bytesize
          end
          @entries[key] = serialized
          @total_bytes += serialized.bytesize
        end
        true
      end
    end
  end
end
