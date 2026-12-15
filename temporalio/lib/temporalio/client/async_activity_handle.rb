# frozen_string_literal: true

require 'temporalio/api'
require 'temporalio/client/activity_id_reference'
require 'temporalio/client/interceptor'
require 'temporalio/error'

module Temporalio
  class Client
    # Handle representing an external activity for completion and heartbeat. This is usually created via
    # {Client.async_activity_handle}.
    class AsyncActivityHandle
      # @return [String, nil] Task token if created with a task token. Mutually exclusive with {id_reference}.
      attr_reader :task_token

      # @return [ActivityIDReference, nil] Activity ID reference if created with one. Mutually exclusive with
      # {task_token}.
      attr_reader :id_reference

      # @!visibility private
      def initialize(client:, task_token:, id_reference:, nexus_serialization_context: nil)
        @client = client
        @task_token = task_token
        @id_reference = id_reference
        @nexus_serialization_context = nexus_serialization_context
      end

      # Return a handle that reports with the original Nexus operation's endpoint context.
      #
      # Use this when an Activity backing a Nexus operation is completed by a separate process.
      # @param endpoint [String] Nexus endpoint name.
      # @param service [String] Nexus service name.
      # @param operation [String] Nexus operation name.
      # @return [AsyncActivityHandle] A handle for the same Activity.
      def with_nexus_serialization_context(endpoint:, service:, operation:)
        self.class.new(
          client: @client, task_token: @task_token, id_reference: @id_reference,
          nexus_serialization_context: Api::Nexus::V1::PropagatedSerializationContext.new(
            endpoint:, service:, operation:
          ).freeze
        )
      end

      # Record a heartbeat for the activity.
      #
      # @param details [Array<Object>] Details of the heartbeat.
      # @param detail_hints [Array<Object>, nil] Converter hints for the details.
      # @param rpc_options [RPCOptions, nil] Advanced RPC options.
      # @raise [Error::AsyncActivityCanceledError] If the activity was canceled, paused, and/or reset.
      def heartbeat(*details, detail_hints: nil, rpc_options: nil)
        @client._impl.heartbeat_async_activity(Interceptor::HeartbeatAsyncActivityInput.new(
                                                 task_token_or_id_reference:,
                                                 details:,
                                                 detail_hints:,
                                                 rpc_options:,
                                                 nexus_serialization_context: @nexus_serialization_context
                                               ))
      end

      # Complete the activity.
      #
      # @param result [Object, nil] Result of the activity.
      # @param result_hint [Object, nil] Converter hint for the result.
      # @param rpc_options [RPCOptions, nil] Advanced RPC options.
      def complete(result = nil, result_hint: nil, rpc_options: nil)
        @client._impl.complete_async_activity(Interceptor::CompleteAsyncActivityInput.new(
                                                task_token_or_id_reference:,
                                                result:,
                                                result_hint:,
                                                rpc_options:,
                                                nexus_serialization_context: @nexus_serialization_context
                                              ))
      end

      # Fail the activity.
      #
      # @param error [Exception] Error for the activity.
      # @param last_heartbeat_details [Array<Object>] Last heartbeat details for the activity.
      # @param last_heartbeat_detail_hints [Array<Object>, nil] Converter hints for the last heartbeat details.
      # @param rpc_options [RPCOptions, nil] Advanced RPC options.
      def fail(error, last_heartbeat_details: [], last_heartbeat_detail_hints: nil, rpc_options: nil)
        @client._impl.fail_async_activity(Interceptor::FailAsyncActivityInput.new(
                                            task_token_or_id_reference:,
                                            error:,
                                            last_heartbeat_details:,
                                            last_heartbeat_detail_hints:,
                                            rpc_options:,
                                            nexus_serialization_context: @nexus_serialization_context
                                          ))
      end

      # Report the activity as canceled.
      #
      # @param details [Array<Object>] Cancellation details.
      # @param detail_hints [Array<Object>, nil] Converter hints for the details.
      # @param rpc_options [RPCOptions, nil] Advanced RPC options.
      # @raise [AsyncActivityCanceledError] If the activity has been canceled.
      def report_cancellation(*details, detail_hints: nil, rpc_options: nil)
        @client._impl.report_cancellation_async_activity(Interceptor::ReportCancellationAsyncActivityInput.new(
                                                           task_token_or_id_reference:,
                                                           details:,
                                                           detail_hints:,
                                                           rpc_options:,
                                                           nexus_serialization_context: @nexus_serialization_context
                                                         ))
      end

      private

      def task_token_or_id_reference
        @task_token || @id_reference or raise
      end
    end
  end
end
