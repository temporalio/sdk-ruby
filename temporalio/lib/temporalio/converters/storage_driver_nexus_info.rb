# frozen_string_literal: true

module Temporalio
  module Converters
    StorageDriverNexusInfo = Data.define(
      :endpoint,
      :service,
      :operation
    )

    # Identity of the Nexus operation a payload is being stored on behalf of. It has no namespace, because the caller
    # and the handler of an operation can be in different namespaces.
    #
    # @note WARNING: This API is experimental and may change in the future.
    #
    # @!attribute [r] endpoint
    #   @return [String, nil] Nexus endpoint name, if known. A handler may not be given the endpoint it was called
    #     through.
    # @!attribute [r] service
    #   @return [String, nil] Nexus service name, if known.
    # @!attribute [r] operation
    #   @return [String, nil] Nexus operation name, if known.
    class StorageDriverNexusInfo
      # Create Nexus operation target information.
      #
      # @param endpoint [String, nil] Nexus endpoint name.
      # @param service [String, nil] Nexus service name.
      # @param operation [String, nil] Nexus operation name.
      def initialize(endpoint: nil, service: nil, operation: nil)
        super
      end
    end
  end
end
