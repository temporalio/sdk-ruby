# frozen_string_literal: true

require 'temporalio/cancellation'
require 'temporalio/converters/storage_driver_limiter'

module Temporalio
  module Converters
    StorageDriverStoreContext = Data.define(
      :target,
      :cancellation,
      :limiter,
      :namespace
    )

    # Context given to {StorageDriver#store}.
    #
    # @note WARNING: This API is experimental and may change in the future. Members may be added, so accept keyword
    #   arguments defensively if constructing this yourself.
    #
    # @!attribute [r] target
    #   @return [StorageDriverWorkflowInfo, StorageDriverActivityInfo, StorageDriverNexusInfo, nil] The workflow,
    #     standalone activity or Nexus operation the payloads are being stored on behalf of, or nil when there is none.
    #     More target types may be added, so check a target's class before reading its attributes, and handle a
    #     class you don't recognize, for example as you would nil.
    # @!attribute [r] cancellation
    #   @return [Cancellation] Cancellation for this store operation. The SDK may cancel it, such as when another store
    #     for the same workflow task fails, so that a driver checking it can stop early.
    # @!attribute [r] namespace
    #   @return [String, nil] Namespace of the client or worker performing the store, or nil when it is not known.
    class StorageDriverStoreContext
      def initialize(target:, cancellation:, limiter: StorageDriverLimiter::UNBOUNDED, namespace: nil)
        super
      end
    end
  end
end
