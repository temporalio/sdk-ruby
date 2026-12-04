# frozen_string_literal: true

module Temporalio
  module Internal
    # A payload cache and the namespace its cache keys are built for.
    #
    # @!attribute cache
    #   @return [Converters::PayloadCache] Cache to store and look up payloads in.
    # @!attribute namespace
    #   @return [String] Namespace included in every cache key.
    #
    # @!visibility private
    NamespacedPayloadCache = Data.define(:cache, :namespace)
  end
end
