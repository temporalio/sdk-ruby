# frozen_string_literal: true

require 'temporalio/api/payload_visitor'
require 'temporalio/converters/storage_driver_workflow_info'
require 'temporalio/error'
require 'temporalio/internal/bridge/api'
require 'temporalio/internal/external_storage_references'
require 'temporalio/internal/external_storage_runner'
require 'temporalio/internal/proto_utils'
require 'temporalio/internal/storage_operation_metrics'
require 'temporalio/internal/worker/workflow_instance'
require 'temporalio/scoped_logger'
require 'temporalio/workflow'
require 'temporalio/workflow/definition'
require 'timeout'

module Temporalio
  module Internal
    module Worker
      # Worker for handling workflow activations. Most activation work is delegated to the workflow executor.
      class WorkflowWorker
        def self.workflow_definitions(workflows, should_enforce_versioning_behavior:)
          workflows.each_with_object({}) do |workflow, hash|
            # Load definition
            defn = begin
              if workflow.is_a?(Workflow::Definition::Info)
                workflow
              else
                Workflow::Definition::Info.from_class(workflow)
              end
            rescue StandardError
              raise ArgumentError, "Failed loading workflow #{workflow}"
            end

            # Confirm name not in use
            raise ArgumentError, "Multiple workflows named #{defn.name || '<dynamic>'}" if hash.key?(defn.name)

            # Enforce versioning behavior is set when versioning is on
            if should_enforce_versioning_behavior &&
               defn.versioning_behavior == VersioningBehavior::UNSPECIFIED && !defn.dynamic_options_method
              raise ArgumentError, "Workflow #{defn.name} must specify a versioning behavior"
            end

            hash[defn.name] = defn
          end
        end

        def self.bridge_workflow_failure_exception_type_options(
          workflow_failure_exception_types:,
          workflow_definitions:
        )
          as_fail = workflow_failure_exception_types.any? do |t|
            t.is_a?(Class) && t >= Workflow::NondeterminismError
          end
          as_fail_for_types = workflow_definitions.values.map do |defn|
            next unless defn.failure_exception_types.any? { |t| t.is_a?(Class) && t >= Workflow::NondeterminismError }

            # If they tried to do this on a dynamic workflow and haven't already set worker-level option, warn
            unless defn.name || as_fail
              warn('Note, dynamic workflows cannot trap non-determinism errors, so worker-level ' \
                   'workflow_failure_exception_types should be set to capture that if that is the intention')
            end
            defn.name
          end.compact
          [as_fail, as_fail_for_types]
        end

        def initialize(
          bridge_worker:,
          namespace:,
          task_queue:,
          workflow_definitions:,
          workflow_executor:,
          logger:,
          data_converter:,
          metric_meter:,
          workflow_interceptors:,
          disable_eager_activity_execution:,
          illegal_workflow_calls:,
          workflow_failure_exception_types:,
          workflow_payload_codec_thread_pool:,
          unsafe_workflow_io_enabled:,
          patch_activation_callback:,
          debug_mode:,
          assert_valid_local_activity:, on_eviction: nil
        )
          @executor = workflow_executor

          payload_codec = data_converter.payload_codec
          external_storage = data_converter.external_storage
          @workflow_payload_codec_thread_pool = workflow_payload_codec_thread_pool
          if !Fiber.current_scheduler && (payload_codec || external_storage) && !@workflow_payload_codec_thread_pool
            raise ArgumentError, 'Must have workflow payload codec thread pool if providing codec or external ' \
                                 'storage and not using fibers'
          end

          # If there is a payload codec or external storage, payloads are encoded and decoded by visitors built per
          # pass, so each pass can measure its own storage operations. Storage comes after the codec when encoding and
          # before it when decoding. These may block, so they run in the background.
          @payload_codec = payload_codec
          @external_storage = external_storage
          @storage_runner = ExternalStorageRunner.new(external_storage, namespace:)
          @decode_in_background = !payload_codec.nil? || !external_storage.nil?
          # Download metrics by run ID, waiting for the completion of the activation that measured them. Core never has
          # two activations of one run outstanding, so the run ID identifies the activation.
          @pending_download_metrics = {}
          @pending_download_metrics_mutex = Mutex.new
          @pending_initial_targets = {}
          @pending_initial_targets_mutex = Mutex.new
          unless @decode_in_background
            # Without a codec or storage, decoding only rejects references that were never retrieved. That needs no
            # I/O, so it runs inline and existing workers need no thread pool.
            storage_runner = @storage_runner
            @payload_rejecting_visitor = Api::PayloadVisitor.new(skip_search_attributes: true) do |payload_or_payloads|
              storage_runner.retrieve(
                payload_or_payloads.is_a?(Api::Common::V1::Payload) ? [payload_or_payloads] : payload_or_payloads.to_a
              )
            end
          end

          @state = State.new(
            workflow_definitions:,
            bridge_worker:,
            logger:,
            metric_meter:,
            data_converter:,
            deadlock_timeout: debug_mode ? nil : 2.0,
            # TODO(cretz): Make this more performant for the default set?
            illegal_calls: WorkflowInstance::IllegalCallTracer.frozen_validated_illegal_calls(
              illegal_workflow_calls || {}
            ),
            namespace:,
            task_queue:,
            disable_eager_activity_execution:,
            workflow_interceptors:,
            workflow_failure_exception_types: workflow_failure_exception_types.map do |t|
              unless t.is_a?(Class) && t <= Exception
                raise ArgumentError, 'All failure types must classes inheriting Exception'
              end

              t
            end.freeze,
            unsafe_workflow_io_enabled:,
            patch_activation_callback:,
            assert_valid_local_activity:
          )
          @state.on_eviction = on_eviction if on_eviction

          # Validate worker
          @executor._validate_worker(self, @state)
        end

        def handle_activation(runner:, activation:, decoded:)
          if !decoded && !@decode_in_background
            decode_activation(runner, activation)
          # Decode in background if not decoded but it needs to be
          elsif !decoded
            if Fiber.current_scheduler
              Fiber.schedule { decode_activation(runner, activation) }
            else
              @workflow_payload_codec_thread_pool.execute { decode_activation(runner, activation) }
            end
          else
            @executor._activate(activation, @state) do |activation_completion|
              runner.apply_workflow_activation_complete(workflow_worker: self, activation_completion:, encoded: false)
            end
          end
        rescue Exception => e # rubocop:disable Lint/RescueException
          # Should never happen, executors are expected to trap things
          @state.logger.error("Failed issuing activation on workflow run ID: #{activation.run_id}")
          @state.logger.error(e)
        end

        # Returns whether completion was submitted to the bridge
        # rubocop:disable-next Naming/PredicateMethod
        def handle_activation_complete(runner:, activation_completion:, encoded:, completion_complete_queue:)
          if @decode_in_background && !encoded
            if Fiber.current_scheduler
              Fiber.schedule { encode_activation_completion(runner, activation_completion) }
            else
              @workflow_payload_codec_thread_pool.execute do
                encode_activation_completion(runner, activation_completion)
              end
            end
            false
          else
            @state.bridge_worker.async_complete_workflow_activation(
              activation_completion.run_id, activation_completion.to_proto, completion_complete_queue
            )
            true
          end
        end

        def on_shutdown_complete
          @state.evict_all
        end

        private

        # Decoding and encoding run in a thread pool that only warns about errors, so a failure must complete the
        # activation as failed. Otherwise the run waits forever for a completion that never comes.

        def decode_activation(runner, activation)
          if @decode_in_background
            metrics = nil
            if @external_storage
              metrics = StorageOperationMetrics.new
              # Stored before the visit, so the completion reports what was retrieved even if decoding then fails
              @pending_download_metrics_mutex.synchronize { @pending_download_metrics[activation.run_id] = metrics }
              remember_initial_target(activation)
            end
            payload_decoding_visitor(metrics).run(activation)
          else
            @payload_rejecting_visitor&.run(activation)
          end
          runner.apply_workflow_activation_decoded(workflow_worker: self, activation:)
        rescue Exception => e # rubocop:disable Lint/RescueException
          activation_completion = WorkflowInstance.new_completion_with_failure(
            run_id: activation.run_id,
            error: e,
            failure_converter: @state.data_converter.failure_converter,
            payload_converter: @state.data_converter.payload_converter
          )
          activation_completion.failed.force_cause = task_failed_cause(e)
          # Not yet encoded, so the failure goes through the codec and storage like any other completion
          runner.apply_workflow_activation_complete(workflow_worker: self, activation_completion:, encoded: false)
        end

        def encode_activation_completion(runner, activation_completion)
          download_metrics = @pending_download_metrics_mutex.synchronize do
            @pending_download_metrics.delete(activation_completion.run_id)
          end
          initial_target = @pending_initial_targets_mutex.synchronize do
            @pending_initial_targets.delete(activation_completion.run_id)
          end
          upload_metrics = StorageOperationMetrics.new if @external_storage
          begin
            encode_completion_payloads(activation_completion, upload_metrics, initial_target)
          rescue Exception => e # rubocop:disable Lint/RescueException
            # Only the message is sent, and it is marked encoded, because encoding a failure that carries payloads
            # could fail the same way and retry forever
            activation_completion = Bridge::Api::WorkflowCompletion::WorkflowActivationCompletion.new(
              run_id: activation_completion.run_id,
              failed: Bridge::Api::WorkflowCompletion::Failure.new(
                failure: Api::Failure::V1::Failure.new(message: "Failed encoding completion: #{e.message}"),
                force_cause: encoding_failure_cause(e, activation_completion)
              )
            )
          end
          # Reported even when a pass failed, since what it moved before failing still took time
          activation_completion.payload_download_metrics = download_metrics&.to_proto
          activation_completion.payload_upload_metrics = upload_metrics&.to_proto
          runner.apply_workflow_activation_complete(workflow_worker: self, activation_completion:, encoded: true)
        end

        def task_failed_cause(error)
          if error.is_a?(Error::ExternalStorageError)
            :WORKFLOW_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE
          else
            :WORKFLOW_TASK_FAILED_CAUSE_UNSPECIFIED
          end
        end

        def encoding_failure_cause(encoding_error, activation_completion)
          if encoding_error.is_a?(Error::ExternalStorageError)
            :WORKFLOW_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE
          else
            activation_completion.failed&.force_cause || :WORKFLOW_TASK_FAILED_CAUSE_UNSPECIFIED
          end
        end

        def remember_initial_target(activation)
          initialize_job = activation.jobs.find { |job| !job.initialize_workflow.nil? }&.initialize_workflow
          return unless initialize_job

          initial_target = Converters::StorageDriverWorkflowInfo.new(
            namespace: @state.namespace, id: initialize_job.workflow_id, run_id: activation.run_id,
            type: initialize_job.workflow_type
          )
          @pending_initial_targets_mutex.synchronize { @pending_initial_targets[activation.run_id] = initial_target }
        end

        def encode_completion_payloads(activation_completion, metrics, initial_target)
          workflow_info = @state.running_workflow_info(activation_completion.run_id)
          current_workflow_target = workflow_info ? storage_target_for_workflow(workflow_info) : initial_target
          if activation_completion.has_successful?
            activation_completion.successful.commands.each do |command|
              command_target = storage_target_for_command(command, workflow_info, current_workflow_target)
              payload_encoding_visitor(metrics, command_target).run(command)
            end
          end
          return unless activation_completion.has_failed?

          payload_encoding_visitor(metrics, current_workflow_target).run(activation_completion.failed)
        end

        def storage_target_for_workflow(workflow_info)
          Converters::StorageDriverWorkflowInfo.new(
            namespace: workflow_info.namespace, id: workflow_info.workflow_id, run_id: workflow_info.run_id,
            type: workflow_info.workflow_type
          )
        end

        def storage_target_for_command(command, workflow_info, current_workflow_target)
          return current_workflow_target unless workflow_info

          case command.variant
          when :start_child_workflow_execution
            child = command.start_child_workflow_execution
            Converters::StorageDriverWorkflowInfo.new(
              namespace: ProtoUtils.string_or(child.namespace, workflow_info.namespace), id: child.workflow_id,
              type: child.workflow_type
            )
          when :signal_external_workflow_execution
            storage_target_for_signaled_workflow(command.signal_external_workflow_execution, workflow_info)
          when :continue_as_new_workflow_execution
            Converters::StorageDriverWorkflowInfo.new(
              namespace: workflow_info.namespace, id: workflow_info.workflow_id,
              type: ProtoUtils.string_or(
                command.continue_as_new_workflow_execution.workflow_type, workflow_info.workflow_type
              )
            )
          when :complete_workflow_execution
            storage_target_for_result(workflow_info, current_workflow_target)
          else
            current_workflow_target
          end
        end

        def storage_target_for_signaled_workflow(signal, workflow_info)
          case signal.target
          when :workflow_execution
            execution = signal.workflow_execution
            Converters::StorageDriverWorkflowInfo.new(
              namespace: ProtoUtils.string_or(execution.namespace, workflow_info.namespace), id: execution.workflow_id,
              run_id: ProtoUtils.string_or(execution.run_id)
            )
          when :child_workflow_id
            Converters::StorageDriverWorkflowInfo.new(namespace: workflow_info.namespace, id: signal.child_workflow_id)
          end
        end

        def storage_target_for_result(workflow_info, current_workflow_target)
          parent = workflow_info.parent
          return current_workflow_target if parent.nil? || workflow_info.continued_run_id

          Converters::StorageDriverWorkflowInfo.new(
            namespace: parent.namespace, id: parent.workflow_id, run_id: parent.run_id
          )
        end

        def payload_encoding_visitor(metrics, target)
          payload_codec = @payload_codec
          external_storage = @external_storage
          storage_runner = @storage_runner
          encode_references = external_storage&._encode_references
          Api::PayloadVisitor.new(skip_search_attributes: true) do |payload_or_payloads|
            replace_payloads_on_visit(payload_or_payloads) do |payloads|
              payloads = payload_codec.encode(payloads) if payload_codec
              payloads = storage_runner.store(payloads.to_a, target:, metrics:) if external_storage
              payloads = ExternalStorageReferences.encode_references(payloads, payload_codec:) if encode_references
              payloads
            end
          end
        end

        def payload_decoding_visitor(metrics)
          payload_codec = @payload_codec
          external_storage = @external_storage
          storage_runner = @storage_runner
          Api::PayloadVisitor.new(skip_search_attributes: true) do |payload_or_payloads|
            replace_payloads_on_visit(payload_or_payloads) do |payloads|
              payloads = payloads.to_a
              payloads = ExternalStorageReferences.decode_references(payloads, payload_codec:) if external_storage
              payloads = storage_runner.retrieve(payloads, metrics:)
              payloads = payload_codec.decode(payloads) if payload_codec
              payloads
            end
          end
        end

        def replace_payloads_on_visit(payload_or_payloads, &)
          case payload_or_payloads
          when Temporalio::Api::Common::V1::Payload
            new_payloads = yield [payload_or_payloads]
            payload_or_payloads.metadata = new_payloads.first.metadata
            payload_or_payloads.data = new_payloads.first.data
            # External storage records the original size of a stored payload here
            payload_or_payloads.external_payloads.replace(new_payloads.first.external_payloads.to_a)
          when Enumerable
            payload_or_payloads.replace(yield payload_or_payloads) # steep:ignore
          else
            raise 'Unrecognized visitor type'
          end
        end

        class State
          attr_reader :workflow_definitions, :bridge_worker, :logger, :metric_meter, :data_converter, :deadlock_timeout,
                      :illegal_calls, :namespace, :task_queue, :disable_eager_activity_execution,
                      :workflow_interceptors, :workflow_failure_exception_types, :unsafe_workflow_io_enabled,
                      :patch_activation_callback, :assert_valid_local_activity

          attr_writer :on_eviction

          def initialize(
            workflow_definitions:, bridge_worker:, logger:, metric_meter:, data_converter:, deadlock_timeout:,
            illegal_calls:, namespace:, task_queue:, disable_eager_activity_execution:,
            workflow_interceptors:, workflow_failure_exception_types:, unsafe_workflow_io_enabled:,
            patch_activation_callback:, assert_valid_local_activity:
          )
            @workflow_definitions = workflow_definitions
            @bridge_worker = bridge_worker
            @logger = logger
            @metric_meter = metric_meter
            @data_converter = data_converter
            @deadlock_timeout = deadlock_timeout
            @illegal_calls = illegal_calls
            @namespace = namespace
            @task_queue = task_queue
            @disable_eager_activity_execution = disable_eager_activity_execution
            @workflow_interceptors = workflow_interceptors
            @workflow_failure_exception_types = workflow_failure_exception_types
            @unsafe_workflow_io_enabled = unsafe_workflow_io_enabled
            @patch_activation_callback = patch_activation_callback
            @assert_valid_local_activity = assert_valid_local_activity

            @running_workflows = {}
            @running_workflows_mutex = Mutex.new
          end

          # This can never be called at the same time for the same run ID on the same state object
          def get_or_create_running_workflow(run_id, &)
            instance = @running_workflows_mutex.synchronize { @running_workflows[run_id] }
            # If instance is not there, we create it out of lock then store it under lock
            unless instance
              instance = yield
              @running_workflows_mutex.synchronize { @running_workflows[run_id] = instance }
            end
            instance
          end

          def running_workflow_info(run_id)
            @running_workflows_mutex.synchronize { @running_workflows[run_id] }&.info
          end

          def evict_running_workflow(run_id, cache_remove_job)
            @running_workflows_mutex.synchronize { @running_workflows.delete(run_id) }
            @on_eviction&.call(run_id, cache_remove_job)
          end

          def evict_all
            @running_workflows_mutex.synchronize { @running_workflows.clear }
          end
        end
      end
    end
  end
end
