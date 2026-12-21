# frozen_string_literal: true

module Temporalio
  module Internal
    module Worker
      class WorkflowInstance
        # Details needed to instantiate a {WorkflowInstance}.
        class Details
          attr_reader :namespace, :task_queue, :definition, :initial_activation, :logger, :metric_meter,
                      :payload_converter, :failure_converter, :interceptors, :disable_eager_activity_execution,
                      :illegal_calls, :shared_tracer, :workflow_failure_exception_types, :unsafe_workflow_io_enabled,
                      :patch_activation_callback, :assert_valid_local_activity

          def initialize(
            namespace:,
            task_queue:,
            definition:,
            initial_activation:,
            logger:,
            metric_meter:,
            payload_converter:,
            failure_converter:,
            interceptors:,
            disable_eager_activity_execution:,
            illegal_calls:,
            workflow_failure_exception_types:,
            unsafe_workflow_io_enabled:,
            patch_activation_callback:,
            assert_valid_local_activity:,
            shared_tracer: nil
          )
            @namespace = namespace
            @task_queue = task_queue
            @definition = definition
            @initial_activation = initial_activation
            @logger = logger
            @metric_meter = metric_meter
            @payload_converter = payload_converter
            @failure_converter = failure_converter
            @interceptors = interceptors
            @disable_eager_activity_execution = disable_eager_activity_execution
            @illegal_calls = illegal_calls
            @shared_tracer = shared_tracer
            @workflow_failure_exception_types = workflow_failure_exception_types
            @unsafe_workflow_io_enabled = unsafe_workflow_io_enabled
            @patch_activation_callback = patch_activation_callback
            @assert_valid_local_activity = assert_valid_local_activity
          end
        end
      end
    end
  end
end
