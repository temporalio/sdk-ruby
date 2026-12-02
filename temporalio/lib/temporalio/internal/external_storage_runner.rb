# frozen_string_literal: true

require 'temporalio/api'
require 'temporalio/cancellation'
require 'temporalio/converters/payload_cache'
require 'temporalio/converters/storage_driver_claim'
require 'temporalio/converters/storage_driver_limiter'
require 'temporalio/converters/storage_driver_retrieve_context'
require 'temporalio/converters/storage_driver_select_context'
require 'temporalio/converters/storage_driver_store_context'
require 'temporalio/error'
require 'temporalio/internal/external_storage_references'

module Temporalio
  module Internal
    # Stores large payloads in external storage and fetches them back.
    #
    # Storing replaces each payload at or above the size threshold with a reference to what a driver stored. Retrieving
    # swaps references back for the payloads they point at. Payloads are expected to already be codec-encoded when
    # stored, and are returned still encoded when retrieved.
    #
    # Each driver gets one batched request per call, and requests to different drivers run one after another. The
    # configured concurrency limits are not enforced and the driver target is always nil.
    #
    # With a payload cache, every stored and every downloaded payload is written to the cache, and retrieving only
    # downloads payloads the cache misses. Cache lookups run one after another.
    #
    # @!visibility private
    class ExternalStorageRunner
      # @param storage [Converters::ExternalStorage, nil] Configured storage. When nil, storing does nothing and
      #   retrieving raises if it finds a reference, so a reference is never mistaken for an ordinary payload.
      # @param namespace [String, nil] Namespace of the client or worker storing through this runner, or nil when it is
      #   not known.
      # @param payload_cache [Converters::PayloadCache, nil] Cache for stored payloads, or nil for no cache.
      def initialize(storage, namespace:, payload_cache:)
        @storage = storage
        @namespace = namespace
        @payload_cache = payload_cache
      end

      # @param payloads [Array<Api::Common::V1::Payload>] Codec-encoded payloads. Not mutated.
      # @return [Array<Api::Common::V1::Payload>] Payloads with every eligible one replaced by a reference.
      def store(payloads)
        storage = @storage
        return payloads unless storage

        payload_cache = @payload_cache

        # TODO: Populate the target with the workflow or activity the payloads belong to, here and in the store context.
        # That needs callers to pass it in, which happens once storage moves to per-request passes.
        select_context = Converters::StorageDriverSelectContext.new(
          target: nil, cancellation: Cancellation.new, namespace: @namespace
        )

        # Driver => [[index, serialized payload], ...] for each payload that driver stores
        payloads_by_driver = Hash.new { |hash, driver| hash[driver] = [] }
        payloads.each_with_index do |payload, index|
          serialized = payload.to_proto
          next if serialized.bytesize < storage.payload_size_threshold

          driver = storage.driver_selector.call(select_context, payload)
          next unless driver

          # Checked by identity, so a driver built to look like a registered one is rejected.
          unless storage.driver(driver.name).equal?(driver)
            raise Error, "External storage driver selector returned a driver that is not registered: #{driver.inspect}"
          end

          payloads_by_driver[driver] << [index, serialized]
        end

        result = payloads.dup
        payloads_by_driver.each do |driver, indexes_and_serialized|
          context = Converters::StorageDriverStoreContext.new(
            target: nil, cancellation: Cancellation.new, limiter: UNBOUNDED_LIMITER, namespace: @namespace
          )
          # Drivers get copies, since a driver may keep a payload after returning and the SDK modifies some payloads in
          # place
          copies = indexes_and_serialized.map { |_index, serialized| Api::Common::V1::Payload.decode(serialized) }
          claims = driver.store(context, copies)
          check_result_count(driver, 'store', indexes_and_serialized.size, claims)

          indexes_and_serialized.zip(claims) do |(index, serialized), claim|
            result[index] = ExternalStorageReferences.create_reference_payload(
              driver_name: driver.name, claim_data: claim.claim_data, original_size_bytes: serialized.bytesize
            )
            next unless payload_cache

            cache_key = ExternalStorageReferences.cache_key(driver_name: driver.name, claim_data: claim.claim_data)
            ignoring_cache_errors { payload_cache.set(cache_key, Api::Common::V1::Payload.decode(serialized)) }
          end
        end
        result
      end

      # @param payloads [Array<Api::Common::V1::Payload>] Payloads that may contain references. Not mutated.
      # @return [Array<Api::Common::V1::Payload>] Payloads with every reference replaced by what it points at.
      # @raise [Error::ExternalStorageNotConfiguredError] If there is a reference but no storage is configured.
      def retrieve(payloads)
        storage = @storage
        payload_cache = @payload_cache
        result = payloads.dup
        # Driver => [[index, claim, cache key], ...] for each reference that driver stored and the cache missed. Every
        # driver is looked up here, so an unregistered name fails before any request is made.
        claims_by_driver = Hash.new { |hash, driver| hash[driver] = [] }
        payloads.each_with_index do |payload, index|
          reference = ExternalStorageReferences.parse_reference(payload)
          next unless reference
          raise Error::ExternalStorageNotConfiguredError unless storage

          driver = storage.driver(reference.driver_name)
          raise Error, "No external storage driver registered with name '#{reference.driver_name}'" unless driver

          if payload_cache
            cache_key = ExternalStorageReferences.cache_key(
              driver_name: reference.driver_name, claim_data: reference.claim_data.to_h
            )
            cached = ignoring_cache_errors { payload_cache.get(cache_key) }
          end
          if cached
            result[index] = cached
          else
            claim = Converters::StorageDriverClaim.new(claim_data: reference.claim_data.to_h)
            claims_by_driver[driver] << [index, claim, cache_key]
          end
        end

        claims_by_driver.each do |driver, indexes_claims_and_cache_keys|
          context = Converters::StorageDriverRetrieveContext.new(
            cancellation: Cancellation.new, limiter: UNBOUNDED_LIMITER
          )
          retrieved = driver.retrieve(context, indexes_claims_and_cache_keys.map { |_index, claim, _cache_key| claim })
          check_result_count(driver, 'retrieve', indexes_claims_and_cache_keys.size, retrieved)

          indexes_claims_and_cache_keys.zip(retrieved) do |(index, _claim, cache_key), payload|
            result[index] = payload
            next unless payload_cache && cache_key

            ignoring_cache_errors { payload_cache.set(cache_key, Api::Common::V1::Payload.decode(payload.to_proto)) }
          end
        end
        result
      end

      private

      # Run a cache call, returning nil if it raises anything other than {Error::CanceledError}.
      def ignoring_cache_errors
        yield
      rescue Error::CanceledError
        raise
      rescue StandardError
        nil
      end

      def check_result_count(driver, operation, requested, returned)
        return if returned.is_a?(Array) && returned.size == requested

        raise Error, "External storage driver '#{driver.name}' #{operation} was given #{requested} item(s) but " \
                     "returned #{returned.is_a?(Array) ? returned.size : returned.inspect}"
      end

      # Grants every permit immediately, since concurrency limits are not enforced yet.
      class UnboundedLimiter < Converters::StorageDriverLimiter
        def permit(_item)
          yield
        end
      end

      UNBOUNDED_LIMITER = UnboundedLimiter.new
      private_constant :UnboundedLimiter, :UNBOUNDED_LIMITER
    end
  end
end
