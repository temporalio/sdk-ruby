# frozen_string_literal: true

require 'temporalio/cancellation'
require 'temporalio/converters/storage_driver_limiter'

module Temporalio
  module Converters
    StorageDriverRetrieveContext = Data.define(
      :cancellation,
      :limiter
    )

    # Context given to {StorageDriver#retrieve}.
    #
    # This deliberately carries no execution target. A payload must be retrievable from its {StorageDriverClaim}
    # alone, since the same payload can be read from a different execution than the one that stored it.
    #
    # @note WARNING: This API is experimental and may change in the future. Members may be added, so accept keyword
    #   arguments defensively if constructing this yourself.
    #
    # @!attribute [r] cancellation
    #   @return [Cancellation] Cancellation for this retrieve operation. The SDK may cancel it, such as when another
    #     retrieve for the same workflow task fails, so that a driver checking it can stop early.
    class StorageDriverRetrieveContext
      def initialize(cancellation:, limiter: StorageDriverLimiter::UNBOUNDED)
        super
      end
    end
  end
end
