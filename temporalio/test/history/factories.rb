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
      'last_failure' => %w[LastFailureWorkflow]
    },
    'WorkerWorkflowActivityTest' => {
      'simple' => %w[SimpleWorkflow],
      'failure' => %w[FailureWorkflow],
      'cancellation' => %w[CancellationWorkflow],
      'local_backoff' => %w[LocalBackoffWorkflow]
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
      'handler_name_reuse' => %w[HandlerNameReuseWorkflow]
    },
    'WorkerWorkflowPriorityTest' => {
      'workflow_priority' => %w[WorkflowUsingPriorities]
    },
    'WorkerWorkflowVersioningTest' => {
      'default_build_id' => %w[NoVersioningAnnotationWorkflow],
      'deployment_options_without_versioning' => %w[NoVersioningAnnotationWorkflow]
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
      'event_group_rejects_empty_id_and_label' => %w[EmptyIdAndLabelWorkflow]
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
    'WorkerWorkflowEventGroupsTest' => 'worker_workflow_event_groups_test'
  }.freeze

  RECIPES.each do |class_name, tests|
    tests.each do |test_name, workflows|
      factory_name = :"#{FILES.fetch(class_name)}_#{test_name}"
      define_singleton_method(factory_name) do
        require 'test'
        require FILES.fetch(class_name)
        owner = Object.const_get(class_name)
        options = {}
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

    "HistoryFactories.#{FILES.fetch(class_name)}_#{test_name}"
  end
end
