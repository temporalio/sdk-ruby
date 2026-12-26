# frozen_string_literal: true

require 'temporalio/worker/workflow_replayer'

# Explicit recipes keep replay configuration independent of live test fixtures.
module HistoryFactories
  RECIPES = {
    'WorkerWorkflowTest' => {
      'simple' => %w[SimpleWorkflow],
      'workflow_init' => %w[WorkflowInitWorkflow],
      'raw_value' => %w[RawValueWorkflow],
      'info' => %w[InfoWorkflow InfoFromChildWorkflow],
      'history_info' => %w[HistoryInfoWorkflow],
      'wait_condition' => %w[WaitConditionWorkflow],
      'search_attributes_memo' => %w[SearchAttributeMemoWorkflow],
      'continue_as_new' => %w[ContinueAsNewWorkflow],
      'cancel' => %w[CancelWorkflow],
      'future' => %w[FutureWorkflow],
      'fiber_yield' => %w[FiberYieldWorkflow],
      'queue' => %w[QueueWorkflow],
      'sized_queue' => %w[SizedQueueWorkflow],
      'mutex' => %w[MutexWorkflow],
      'mutex_sleep' => %w[MutexSleepWorkflow],
      'payload_codec' => %w[PayloadCodecWorkflow],
      'last_failure' => %w[LastFailureWorkflow],
      'arg_count' => %w[ArgCountWorkflow],
      'context_frozen' => %w[ContextFrozenWorkflow],
      'context_instance' => %w[ContextInstanceWorkflow],
      'custom_metrics' => %w[CustomMetricsWorkflow],
      'workflow_buffered_metrics' => %w[CustomMetricsWorkflow],
      'dynamic' => %w[DynamicWorkflow NonDynamicWorkflow],
      'dynamic_local_activity' => %w[MissingLocalActivityWorkflow],
      'initializer_failure' => %w[InitializerFailureWorkflow],
      'leftover_wait' => %w[LeftoverWaitWorkflow],
      'logger' => %w[LoggerWorkflow],
      'non_durable_timer' => %w[NonDurableTimerWorkfow],
      'patch_activation_callback' => %w[PatchActivationWorkflow],
      'patch_activation_callback_can_decline_patch' => %w[PatchActivationWorkflow],
      'patch_activation_default_still_activates_patch' => %w[PatchActivationWorkflow],
      'patch_activation_callback_not_called_on_replay_or_after_memoization' => %w[PatchActivationWorkflow],
      'patch_activation_callback_not_called_for_deprecate_patch' => %w[PatchActivationDeprecateWorkflow],
      'activated_patch_replays_on_unactivated_new_worker' => %w[PatchActivationRolloutWorkflow],
      'timer' => %w[TimerWorkflow],
      'upsert_memo_accepts_hash_or_keywords' => %w[UpsertMemoOverloadWorkflow],
      'user_metadata' => %w[UserMetadataWorkflow],
      'utilities' => %w[UtilitiesWorkflow],
      'worker_client_replacement' => %w[WorkerClientReplacementWorkflow],
      'workflow_metadata' => %w[WorkflowMetadataWorkflow],
      'fail_workflow_payload_converter' => %w[FailWorkflowPayloadConverterWorkflow],
      'hints' => %w[HintWorkflow HintChildWorkflow HintWithStartWorkflow],
      'stack_trace' => %w[StackTraceWorkflow]
    },
    'WorkerWorkflowActivityTest' => {
      'simple' => %w[SimpleWorkflow],
      'failure' => %w[FailureWorkflow],
      'cancellation' => %w[CancellationWorkflow],
      'local_backoff' => %w[LocalBackoffWorkflow],
      'activity_summary' => %w[SimpleWorkflow],
      'local_activity_summary' => %w[SimpleWorkflow],
      'cancellation_pause' => %w[CancellationDetailsWorkflow],
      'cancellation_reset' => %w[CancellationDetailsWorkflow],
      'activity_without_result_from_go_sdk' => %w[GoNoResultActivityWorkflow]
    },
    'WorkerWorkflowChildTest' => {
      'simple' => %w[SimpleParentWorkflow SimpleChildWorkflow],
      'cancel' => %w[CancelParentWorkflow CancelChildWorkflow],
      'signal' => %w[SignalParentWorkflow SignalChildWorkflow],
      'parent_close_policy' => %w[ParentClosePolicyParentWorkflow ParentClosePolicyChildWorkflow],
      'search_attributes' => %w[SearchAttributesParentWorkflow SearchAttributesChildWorkflow],
      'many_children' => %w[ManyChildrenWorkflow ManyChildrenChildWorkflow]
    },
    'WorkerWorkflowExternalTest' => {
      'signal' => %w[ExternalWorkflow ExternalWaitingWorkflow],
      'cancel' => %w[ExternalWorkflow ExternalWaitingWorkflow]
    },
    'WorkerWorkflowHandlerTest' => {
      'simple' => %w[SimpleWorkflow],
      'manual_definition' => %w[ManualDefinitionWorkflow],
      'custom_name' => %w[CustomNameWorkflow],
      'arguments' => %w[ArgumentsWorkflow],
      'update_validator' => %w[UpdateValidatorWorkflow],
      'unfinished_handlers_warn' => %w[UnfinishedHandlersWorkflow],
      'unfinished_handlers_all_finished' => %w[UnfinishedHandlersWorkflow],
      'update_and_workflow_completion' => %w[UpdateAndWorkflowCompletionWorkflow],
      'update_info' => %w[UpdateInfoWorkflow],
      'retry_start_update' => %w[RetryStartUpdateWorkflow],
      'update_with_start_simple' => %w[UpdateWithStartWorkflow],
      'update_with_start_update_failure' => %w[UpdateWithStartWorkflow],
      'update_with_start_cancel' => %w[UpdateWithStartWorkflow],
      'signal_with_start' => %w[SignalWithStartWorkflow],
      'signal_with_start_user_metadata' => %w[SignalWithStartWorkflow],
      'update_with_start_user_metadata' => %w[UpdateWithStartWorkflow],
      'handler_name_reuse' => %w[HandlerNameReuseWorkflow],
      'dynamic' => %w[DynamicWorkflow],
      'rejected_update_does_not_evaluate_conditions' => %w[ConditionEvaluationWorkflow],
      'update_with_start_start_fail' => %w[UpdateWithStartWorkflow],
      'update_with_start_validator_rejection' => %w[UpdateWithStartWorkflow]
    },
    'WorkerWorkflowPriorityTest' => {
      'workflow_priority' => %w[WorkflowUsingPriorities]
    },
    'WorkerWorkflowVersioningTest' => {
      'default_build_id' => %w[NoVersioningAnnotationWorkflow],
      'deployment_options_without_versioning' => %w[NoVersioningAnnotationWorkflow],
      'workflows_can_use_default_versioning_behavior' => %w[NoVersioningAnnotationWorkflow],
      'workflows_can_use_versioning_override' => %w[DeploymentVersioningWorkflowV1AutoUpgrade],
      'child_workflow_without_versioning_override' => %w[
        ChildVersioningOverrideWorkflow AutoUpgradeVersionedChildWorkflow PinnedVersionedChildWorkflow
      ],
      'child_workflow_pinned_versioning_override' => %w[
        ChildVersioningOverrideWorkflow AutoUpgradeVersionedChildWorkflow PinnedVersionedChildWorkflow
      ],
      'child_workflow_auto_upgrade_versioning_override' => %w[
        ChildVersioningOverrideWorkflow AutoUpgradeVersionedChildWorkflow PinnedVersionedChildWorkflow
      ],
      'child_workflow_one_time_versioning_override' => %w[
        ChildVersioningOverrideWorkflow AutoUpgradeVersionedChildWorkflow PinnedVersionedChildWorkflow
      ]
    },
    'WorkerWorkflowEventGroupsTest' => {
      'user_provided_label_ids' => %w[UserProvidedIdsWorkflow],
      'label_payload_is_json_plain' => %w[LabelPayloadWorkflow],
      'commands_in_a_scope_carry_its_marker' => %w[ScopeBaselineWorkflow NoopChildWorkflow],
      'nesting_scopes_composes' => %w[NestedScopesWorkflow],
      'reentering_a_group_nests_correctly' => %w[ReenteredScopeWorkflow],
      'a_group_can_be_scoped_from_two_concurrent_branches' => %w[ConcurrentScopesWorkflow],
      'a_task_started_inside_a_scope_keeps_it_after_exit' => %w[DetachedTaskScopeWorkflow],
      'a_task_created_outside_a_scope_does_not_inherit_it' => %w[OutsiderTaskScopeWorkflow],
      'a_scope_unwinds_cleanly_when_its_body_throws' => %w[ThrowingScopeWorkflow],
      'static_signal_handler_implicit_group' => %w[StaticSignalHandlerWorkflow],
      'runtime_signal_handler_implicit_group' => %w[RuntimeSignalHandlerWorkflow],
      'buffered_signal_keeps_its_original_implicit_marker' => %w[BufferedSignalWorkflow],
      'catch_all_signal_handler_implicit_group' => %w[CatchAllSignalWorkflow],
      'static_update_handler_implicit_group' => %w[StaticUpdateHandlerWorkflow],
      'runtime_update_handler_implicit_group' => %w[RuntimeUpdateHandlerWorkflow],
      'catch_all_update_handler_implicit_group' => %w[CatchAllUpdateWorkflow],
      'markers_dedupe_by_id' => %w[AggregationWorkflow],
      'timer_commands_carry_markers' => %w[TimerCommandsWorkflow],
      'stdlib_timeout_and_sleep_carry_ambient_markers' => %w[StdlibTimerCommandsWorkflow],
      'activity_commands_carry_markers' => %w[ActivityCommandsWorkflow],
      'local_activity_commands_carry_markers' => %w[LocalActivityCommandsWorkflow],
      'child_workflow_commands_carry_markers' => %w[ChildWorkflowCommandsWorkflow NoopChildWorkflow SleepChildWorkflow],
      'external_workflow_commands_carry_markers' => %w[ExternalWorkflowCommandsWorkflow],
      'child_workflow_signal_commands_carry_markers' => %w[ChildWorkflowSignalCommandsWorkflow
                                                           WaitForSignalChildWorkflow],
      'metadata_commands_carry_markers' => %w[MetadataCommandsWorkflow],
      'continue_as_new_carries_markers' => %w[ContinueAsNewCommandsWorkflow],
      'event_group_rejects_empty_id_and_label' => %w[EmptyIdAndLabelWorkflow],
      'label_payload_uses_default_converter_not_worker_converter' => %w[LabelPayloadWorkflow],
      'label_payload_is_codec_encoded_but_ids_are_not' => %w[LabelPayloadWorkflow],
      'local_activity_backoff_rebuilds_label_markers' => %w[LocalActivityBackoffLabelWorkflow],
      'outbound_interceptor_can_add_event_groups' => %w[InterceptorCommandsWorkflow],
      'nexus_operation_commands_carry_markers' => %w[NexusCommandsWorkflow]
    },
    'ClientTest' => {
      'result_retries_when_history_long_poll_returns_no_events' => %w[SimpleWorkflow],
      'last_completion_result' => %w[LastResultWorkflow],
      'has_last_completion_result' => %w[HasLastResultWorkflow]
    },
    'ClientWorkflowInterceptorChainTest' => {
      'two_workflow_interceptors_called_in_order_on_start' => %w[SimpleWorkflow],
      'workflow_interceptor_list_order_determines_call_order' => %w[SimpleWorkflow]
    },
    'Worker::WorkflowReplayerTest' => {
      'simple' => %w[SayHelloWorkflow],
      'failed_run' => %w[SayHelloWorkflow],
      'incomplete_run' => %w[SayHelloWorkflow],
      'task_failure' => %w[SayHelloWorkflow]
    },
    'WorkerTest' => {
      'can_run_with_autoscaling_poller_behavior' => %w[WaitOnSignalWorkflow],
      'custom_slot_supplier_simple' => %w[SlotSupplierWorkflow],
      'custom_slot_supplier_blocking' => %w[BlockingSlotSupplierWorkflow],
      'custom_slot_supplier_raising' => %w[SlotSupplierRaisingWorkflow]
    },
    'PluginTest' => {
      'client_plugin' => %w[SimpleWorkflow],
      'worker_plugin' => %w[SimpleWorkflow],
      'simple_plugin' => %w[SimpleWorkflow]
    },
    'Contrib::OpenTelemetryTest' => {
      'activity' => %w[TestWorkflow],
      'benign_activity_exception' => %w[TestWorkflow],
      'benign_workflow_exception' => %w[TestWorkflow],
      'child_and_external' => %w[TestWorkflow],
      'client_fail' => %w[TestWorkflow],
      'continue_as_new' => %w[TestWorkflow],
      'handler_failures' => %w[TestWorkflow],
      'otel_context_cleared' => %w[TestWorkflow],
      'signal_with_start' => %w[TestWorkflow],
      'simple_successes' => %w[TestWorkflow]
    },
    'WorkerWorkflowNexusTest' => {
      'nexus_sync_operation_success' => %w[NexusSyncOperationSuccessWorkflow],
      'nexus_sync_operation_handler_error' => %w[NexusSyncOperationHandlerErrorWorkflow],
      'nexus_async_operation_success' => %w[NexusAsyncOperationSuccessWorkflow],
      'nexus_async_operation_failure' => %w[NexusAsyncOperationFailureWorkflow],
      'nexus_operation_handle_async_has_token' => %w[NexusOperationHandleWorkflow],
      'nexus_operation_handle_sync_has_no_token' => %w[NexusOperationHandleWorkflow],
      'nexus_operation_cancellation_try_cancel' => %w[NexusCancellationWorkflow],
      'nexus_operation_cancellation_abandon' => %w[NexusCancellationWorkflow],
      'nexus_multiple_operations_in_sequence' => %w[NexusMultipleOperationsWorkflow],
      'nexus_concurrent_operations' => %w[NexusConcurrentOperationsWorkflow],
      'nexus_operation_with_timeout' => %w[NexusOperationWithTimeoutSuccessWorkflow],
      'nexus_operation_timeout' => %w[NexusOperationTimeoutWorkflow],
      'nexus_operation_error_attributes' => %w[NexusOperationErrorCheckWorkflow],
      'nexus_operation_with_symbol_names' => %w[NexusSymbolNamesWorkflow],
      'nexus_handler_error' => %w[NexusHandlerErrorWorkflow],
      'nexus_operation_summary_in_history' => %w[NexusOperationSummaryWorkflow],
      'nexus_schedule_to_start_timeout' => %w[NexusScheduleToStartTimeoutWorkflow],
      'nexus_start_to_close_timeout' => %w[NexusStartToCloseTimeoutWorkflow],
      'nexus_operation_open_telemetry_tracing' => %w[NexusOperationTracingWorkflow]
    },
    'ActivityInfoStandaloneTest' => {
      'info_workflow_scheduled_fields_set_correctly' => %w[CallActivityWorkflow]
    },
    'WorkerExternalStorageTest' => {
      'workflow_payloads_are_stored_as_references_in_history' => %w[StorageWorkflow],
      'client_without_storage_cannot_read_stored_result' => %w[StorageWorkflow],
      'codec_encodes_payloads_before_they_are_stored' => %w[StorageWorkflow],
      'activity_reads_stored_raw_args_and_heartbeat_details' => %w[HeartbeatRetryWorkflow],
      'async_activity_completion_is_stored' => %w[AsyncCompletionWorkflow],
      'async_activity_completion_by_id_is_stored_for_the_workflow' => %w[AsyncCompletionWorkflow],
      'async_activity_failure_by_id_is_stored_for_the_workflow' => %w[AsyncCompletionWorkflow],
      'async_activity_cancellation_by_id_is_stored_for_the_workflow' => %w[AsyncCancellationWorkflow],
      'child_workflow_input_and_result_are_stored' => %w[ParentWorkflow ChildWorkflow],
      'local_activity_result_is_stored' => %w[LocalActivityWorkflow],
      'activity_failure_details_are_stored' => %w[ActivityFailureWorkflow],
      'workflow_failure_details_are_stored' => %w[FailingWorkflow],
      'workflow_result_is_stored_for_the_workflow' => %w[EchoWorkflow],
      'workflow_activity_payloads_are_stored_for_the_workflow' => %w[ScheduleActivityWorkflow],
      'child_input_is_stored_for_the_child_and_its_result_for_the_parent' => %w[TargetParentWorkflow ChildWorkflow],
      'external_signal_is_stored_for_the_signaled_workflow' => %w[HandlerWorkflow SignalExternalWorkflow],
      'continue_as_new_input_is_stored_for_the_next_run' => %w[ContinueAsNewWorkflow EchoWorkflow],
      'child_signal_is_stored_for_the_child' => %w[SignalChildWorkflow HandlerWorkflow],
      'result_of_a_child_that_continued_as_new_is_stored_for_the_child' => %w[ContinuingChildParentWorkflow
                                                                              ContinuingChildWorkflow],
      'client_workflow_payloads_are_stored_for_the_workflow' => %w[ClientTargetWorkflow],
      'with_start_payloads_are_stored_for_the_workflow' => %w[ClientTargetWorkflow],
      'client_headers_are_stored_for_the_call' => %w[ClientTargetWorkflow],
      'worker_reads_encoded_reference' => %w[EchoWorkflow],
      'worker_retrieve_failure_fails_the_task_and_is_retried' => %w[EchoWorkflow],
      'worker_store_failure_fails_the_task_and_is_retried' => %w[EchoWorkflow],
      'workflow_worker_stores_carry_the_worker_namespace' => %w[NoInputWorkflow],
      'nexus_operation_input_is_stored' => %w[NexusWorkflow]
    }
  }.freeze

  FILES = {
    'WorkerWorkflowTest' => 'worker_workflow_test',
    'WorkerWorkflowActivityTest' => 'worker_workflow_activity_test',
    'WorkerWorkflowChildTest' => 'worker_workflow_child_test',
    'WorkerWorkflowExternalTest' => 'worker_workflow_external_test',
    'WorkerWorkflowHandlerTest' => 'worker_workflow_handler_test',
    'WorkerWorkflowPriorityTest' => 'worker_workflow_priority_test',
    'WorkerWorkflowVersioningTest' => 'worker_workflow_versioning_test',
    'WorkerWorkflowEventGroupsTest' => 'worker_workflow_event_groups_test',
    'ClientTest' => 'client_test',
    'ClientWorkflowInterceptorChainTest' => 'client_workflow_interceptor_chain_test',
    'Worker::WorkflowReplayerTest' => 'worker/workflow_replayer_test',
    'WorkerTest' => 'worker_test',
    'PluginTest' => 'plugin_test',
    'Contrib::OpenTelemetryTest' => 'contrib/open_telemetry_test',
    'WorkerWorkflowNexusTest' => 'worker_workflow_nexus_test',
    'WorkerExternalStorageTest' => 'worker_external_storage_test',
    'ActivityInfoStandaloneTest' => 'activity_info_standalone_test'
  }.freeze

  RECIPES.each do |class_name, tests|
    tests.each do |test_name, workflows|
      factory_name = :"#{FILES.fetch(class_name).tr('/', '_')}_#{test_name}"
      define_singleton_method(factory_name) do
        require 'test'
        require FILES.fetch(class_name)
        owner = Object.const_get(class_name)
        options = replay_options(class_name, test_name, owner)
        if class_name == 'WorkerWorkflowTest' && test_name == 'payload_codec'
          require 'base64'
          require 'base64_codec'
          options = {
            data_converter: Temporalio::Converters::DataConverter.new(payload_codec: Base64Codec.new),
            workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
          }
        end
        Temporalio::Worker::WorkflowReplayer.new(
          workflows: workflows.map { |name| owner.const_get(name, false) }, **options
        )
      end
    end
  end

  def self.reference(class_name, test_name)
    test_name = test_name.delete_suffix('_in_fiber').delete_prefix('test_')
    return unless RECIPES[class_name]&.key?(test_name)

    "HistoryFactories.#{FILES.fetch(class_name).tr('/', '_')}_#{test_name}"
  end

  def self.replay_options(class_name, test_name, owner)
    if class_name == 'WorkerExternalStorageTest'
      require 'in_memory_storage_driver'
      codec = %w[codec_encodes_payloads_before_they_are_stored worker_reads_encoded_reference].include?(test_name)
      driver = case test_name
               when 'worker_retrieve_failure_fails_the_task_and_is_retried'
                 owner::FailOnceStorageDriver.new(fail_retrieve: true)
               when 'worker_store_failure_fails_the_task_and_is_retried'
                 owner::FailOnceStorageDriver.new(fail_store_containing: 'done')
               else
                 InMemoryStorageDriver.new
               end
      return {
        namespace: 'default',
        data_converter: Temporalio::Converters::DataConverter.new(
          payload_codec: codec ? Base64Codec.new : nil,
          external_storage: Temporalio::Converters::ExternalStorage.new(
            drivers: [driver], payload_size_threshold: 0
          )
        ),
        workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
      }
    end
    if class_name == 'WorkerWorkflowTest'
      case test_name
      when 'context_instance'
        return { interceptors: [owner::ContextInstanceInterceptor.new] }
      when 'fail_workflow_payload_converter'
        return { data_converter: Temporalio::Converters::DataConverter.new(payload_converter: owner::FailWorkflowPayloadConverter.new) }
      when 'hints'
        converter = owner::HintTrackingJSONConverter.new
        components = Temporalio::Converters::PayloadConverter.default.converters.values.map do |item|
          item.is_a?(Temporalio::Converters::PayloadConverter::JSONPlain) ? converter : item
        end
        return { data_converter: Temporalio::Converters::DataConverter.new(
          payload_converter: Temporalio::Converters::PayloadConverter::Composite.new(*components)
        ) }
      end
    end
    if class_name == 'WorkerWorkflowEventGroupsTest'
      case test_name
      when 'label_payload_uses_default_converter_not_worker_converter'
        converter = Temporalio::Converters::PayloadConverter::Composite.new(
          owner::CustomStringConverter.new, *Temporalio::Converters::PayloadConverter.new_with_defaults.converters.values
        )
        return { data_converter: Temporalio::Converters::DataConverter.new(payload_converter: converter) }
      when 'label_payload_is_codec_encoded_but_ids_are_not', 'local_activity_backoff_rebuilds_label_markers'
        return {
          data_converter: Temporalio::Converters::DataConverter.new(payload_codec: Base64Codec.new),
          workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
        }
      when 'outbound_interceptor_can_add_event_groups'
        return { interceptors: [owner::EventGroupOutboundInterceptor.new] }
      end
    end
    if class_name == 'PluginTest'
      if test_name == 'worker_plugin'
        return { plugins: [owner::WorkerPluginForTest.new,
                           owner::SecondWorkerPluginForTest.new] }
      end

      if test_name == 'simple_plugin'
        values = []
        converter = owner::ToPayloadTrackingPayloadConverter.new(Temporalio::Converters::PayloadConverter.default)
        plugin = Temporalio::SimplePlugin.new(
          name: 'simple-plugin',
          data_converter: Temporalio::Converters::DataConverter.new(payload_converter: converter),
          workflows: [owner::SimpleWorkflow],
          run_context: proc { |options, next_call|
            values << options
            next_call.call(options)
          }
        )
        return { workflows: [], plugins: [plugin] }
      end
    end
    if class_name == 'Contrib::OpenTelemetryTest' ||
       (class_name == 'WorkerWorkflowNexusTest' && test_name == 'nexus_operation_open_telemetry_tracing')
      provider = OpenTelemetry::SDK::Trace::TracerProvider.new
      exporter = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
      provider.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter))
      name = class_name == 'Contrib::OpenTelemetryTest' ? 'test-tracer' : 'nexus-test-tracer'
      return { interceptors: [Temporalio::Contrib::OpenTelemetry::TracingInterceptor.new(provider.tracer(name))] }
    end
    {}
  end
end
