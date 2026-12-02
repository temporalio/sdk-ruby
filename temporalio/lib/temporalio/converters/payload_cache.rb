# frozen_string_literal: true

module Temporalio
  module Converters
    # Base class for a cache of payloads stored under opaque string keys. External storage is currently its only user.
    #
    # Implementations should not raise. The SDK treats a failed {#get} as a miss and ignores a failed {#set}. Methods
    # block, are called concurrently, and must be thread safe.
    #
    # @note WARNING: This API is experimental and may change in the future.
    #
    # @!visibility private
    class PayloadCache
      # Get the payload stored under a key.
      #
      # @param key [String] Opaque cache key.
      # @return [Api::Common::V1::Payload, nil] The cached payload, or nil on a miss.
      def get(key)
        raise NotImplementedError
      end

      # Store a payload under a key.
      #
      # @param key [String] Opaque cache key.
      # @param payload [Api::Common::V1::Payload] Payload to cache. This value should not be mutated.
      # @return [Boolean] Whether the cache accepted the payload.
      def set(key, payload)
        raise NotImplementedError
      end
    end
  end
end
