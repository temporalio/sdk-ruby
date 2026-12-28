# frozen_string_literal: true

require 'base64'
require 'base64_codec'
require 'temporalio/client'
require 'temporalio/converters/data_converter'
require 'temporalio/converters/payload_converter'
require 'temporalio/error'
require 'temporalio/testing'
require 'temporalio/worker'
require 'temporalio/workflow'
require 'test'
require 'timeout'

class WorkerWorkflowEventGroupsTest < Test
  ACT_TIMEOUT = 10

  class EventGroupWorkflow < Temporalio::Workflow::Definition
    def activity(activity_id, event_groups: nil)
      Temporalio::Workflow.execute_activity(
        NoopActivity,
        start_to_close_timeout: ACT_TIMEOUT,
        activity_id:,
        event_groups:
      )
    end
  end

  ####################################################################################################
  # EG-LABEL-ID
  ####################################################################################################

  class UserProvidedIdsWorkflow < EventGroupWorkflow
    def execute
      c = Temporalio::Workflow.create_event_group('c-id', label: 'ccc')
      d1 = Temporalio::Workflow.create_event_group('d-id', label: 'ddd1')
      d2 = Temporalio::Workflow.create_event_group('d-id', label: 'ddd2')
      not_c = Temporalio::Workflow.create_event_group('not-c-id', label: 'ccc')
      activity('activity-c', event_groups: [c])
      activity('activity-d1', event_groups: [d1])
      activity('activity-d2', event_groups: [d2])
      activity('activity-not-c', event_groups: [not_c])
    end
  end

  history_test :test_user_provided_label_ids, replay: :replay_user_provided_label_ids do
    run_and_events(UserProvidedIdsWorkflow) do |_handle, events|
      assert_equal 4, events_of_type(events, :EVENT_TYPE_ACTIVITY_TASK_SCHEDULED).size
      assert_marker_ids(activity_event(events, 'activity-c'), label_marker_id('c-id'))
      assert_equal marker_ids(activity_event(events, 'activity-d1')),
                   marker_ids(activity_event(events, 'activity-d2'))
      refute_equal marker_ids(activity_event(events, 'activity-c')),
                   marker_ids(activity_event(events, 'activity-not-c'))
    end
  end

  ####################################################################################################
  # EG-LABEL-PAYLOAD
  ####################################################################################################

  class LabelPayloadWorkflow < EventGroupWorkflow
    def execute
      a = Temporalio::Workflow.create_event_group('aaa')
      b = Temporalio::Workflow.create_event_group('bbb', label: 'Label B')
      Temporalio::Workflow.execute_activity(
        ControlActivity, 'control', start_to_close_timeout: ACT_TIMEOUT, activity_id: 'control'
      )
      activity('activity-a', event_groups: [a])
      activity('activity-b', event_groups: [b])
      activity('activity-b-again', event_groups: [b])
    end
  end

  history_test :test_label_payload_is_json_plain, replay: :replay_label_payload_is_json_plain do
    run_and_events(LabelPayloadWorkflow, activities: [NoopActivity, ControlActivity]) do |_handle, events|
      activity_a = activity_event(events, 'activity-a')
      activity_b = activity_event(events, 'activity-b')
      assert_markers(activity_a, label_marker_id('aaa'))
      assert_markers(activity_b, label_marker('bbb', 'Label B'))
      assert_equal ['json/plain', '"Label B"'], label_payload_of(activity_b, 'bbb')
      refute label_payload_set?(activity_a, 'aaa')
    end
  end

  history_test :test_label_payload_uses_default_converter_not_worker_converter,
               replay: :replay_label_payload_uses_default_converter_not_worker_converter do
    payload_converter = Temporalio::Converters::PayloadConverter::Composite.new(
      CustomStringConverter.new,
      *Temporalio::Converters::PayloadConverter.new_with_defaults.converters.values
    )
    client = Temporalio::Client.new(
      **env.client.options.with(data_converter: Temporalio::Converters::DataConverter.new(payload_converter:)).to_h
    )
    run_and_events(LabelPayloadWorkflow, activities: [NoopActivity, ControlActivity], client:) do |_handle, events|
      control = activity_event(events, 'control')
      control_payload = control.activity_task_scheduled_event_attributes.input.payloads.first
      assert_equal 'custom', control_payload.metadata['encoding']
      assert_equal 'custom-converter-control', control_payload.data

      activity_a = activity_event(events, 'activity-a')
      activity_b = activity_event(events, 'activity-b')
      assert_equal ['json/plain', '"Label B"'], label_payload_of(activity_b, 'bbb')
      refute label_payload_set?(activity_a, 'aaa')
    end
  end

  history_test :test_label_payload_is_codec_encoded_but_ids_are_not,
               replay: :replay_label_payload_is_codec_encoded_but_ids_are_not do
    codec = Base64Codec.new
    client = Temporalio::Client.new(
      **env.client.options.with(data_converter: Temporalio::Converters::DataConverter.new(payload_codec: codec)).to_h
    )
    run_and_events(
      LabelPayloadWorkflow,
      activities: [NoopActivity, ControlActivity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |_handle, events|
      activity_a = activity_event(events, 'activity-a')
      activity_b = activity_event(events, 'activity-b')
      activity_b_again = activity_event(events, 'activity-b-again')
      assert_marker_ids(activity_a, label_marker_id('aaa'))
      assert_marker_ids(activity_b, label_marker_id('bbb'))
      assert_marker_ids(activity_b_again, label_marker_id('bbb'))
      [activity_b, activity_b_again].each do |event|
        assert_equal 'test/base64', label_payload_of(event, 'bbb').first
        decoded = codec.decode([raw_label_payload(event, 'bbb')]).first
        assert_equal 'Label B', Temporalio::Converters::PayloadConverter.default.from_payload(decoded)
      end
      refute label_payload_set?(activity_a, 'aaa')
    end
  end

  ####################################################################################################
  # EG-SCOPE
  ####################################################################################################

  class ScopeBaselineWorkflow < EventGroupWorkflow
    def execute
      a = Temporalio::Workflow.create_event_group('aaa')
      Temporalio::Workflow.with_event_groups(a) do
        activity('activity')
        Temporalio::Workflow.sleep(0.001)
        Temporalio::Workflow.start_child_workflow(
          NoopChildWorkflow, id: "#{Temporalio::Workflow.info.workflow_id}_child"
        )
      end
    end
  end

  history_test :test_commands_in_a_scope_carry_its_marker, replay: :replay_commands_in_a_scope_carry_its_marker do
    run_and_events(ScopeBaselineWorkflow, more_workflows: [NoopChildWorkflow]) do |_handle, events|
      a = label_marker_id('aaa')
      assert_markers(activity_event(events, 'activity'), a)
      assert_markers(single_event(events, :EVENT_TYPE_TIMER_STARTED), a)
      assert_markers(single_event(events, :EVENT_TYPE_START_CHILD_WORKFLOW_EXECUTION_INITIATED), a)
    end
  end

  class NestedScopesWorkflow < EventGroupWorkflow
    def execute
      a = Temporalio::Workflow.create_event_group('aaa')
      b = Temporalio::Workflow.create_event_group('bbb')
      Temporalio::Workflow.with_event_groups(a) do
        activity('a-before')
        Temporalio::Workflow.with_event_groups(b) { activity('a-b') }
        activity('a-after')
      end
      activity('outside')
    end
  end

  history_test :test_nesting_scopes_composes, replay: :replay_nesting_scopes_composes do
    run_and_events(NestedScopesWorkflow) do |_handle, events|
      a = label_marker_id('aaa')
      b = label_marker_id('bbb')
      assert_equal 4, events_of_type(events, :EVENT_TYPE_ACTIVITY_TASK_SCHEDULED).size
      assert_markers(activity_event(events, 'a-before'), a)
      assert_markers(activity_event(events, 'a-b'), a, b)
      assert_markers(activity_event(events, 'a-after'), a)
      assert_markers(activity_event(events, 'outside'))
    end
  end

  class ReenteredScopeWorkflow < EventGroupWorkflow
    def execute
      a = Temporalio::Workflow.create_event_group('aaa')
      Temporalio::Workflow.with_event_groups(a) do
        activity('a-before')
        Temporalio::Workflow.with_event_groups(a) { activity('a-a') }
        activity('a-after')
      end
    end
  end

  history_test :test_reentering_a_group_nests_correctly, replay: :replay_reentering_a_group_nests_correctly do
    run_and_events(ReenteredScopeWorkflow) do |_handle, events|
      a = label_marker_id('aaa')
      assert_markers(activity_event(events, 'a-before'), a)
      assert_markers(activity_event(events, 'a-a'), a)
      assert_markers(activity_event(events, 'a-after'), a)
    end
  end

  class ConcurrentScopesWorkflow < EventGroupWorkflow
    def execute
      a = Temporalio::Workflow.create_event_group('aaa')
      b = Temporalio::Workflow.create_event_group('bbb')
      c = Temporalio::Workflow.create_event_group('ccc')
      d = Temporalio::Workflow.create_event_group('ddd')
      e = Temporalio::Workflow.create_event_group('eee')

      left = Temporalio::Workflow::Future.new do
        Temporalio::Workflow.with_event_groups(b) do
          Temporalio::Workflow.with_event_groups(a) do
            Temporalio::Workflow.with_event_groups(c) { activity('b-a-c') }
            activity('b-a')
          end
          activity('b-after-a')
        end
      end
      right = Temporalio::Workflow::Future.new do
        Temporalio::Workflow.with_event_groups(d) do
          Temporalio::Workflow.with_event_groups(a) do
            Temporalio::Workflow.with_event_groups(e) { activity('d-a-e') }
            activity('d-a')
          end
          activity('d-after-a')
        end
      end
      left.wait
      right.wait
      activity('outside')
    end
  end

  history_test :test_a_group_can_be_scoped_from_two_concurrent_branches,
               replay: :replay_a_group_can_be_scoped_from_two_concurrent_branches do
    run_and_events(ConcurrentScopesWorkflow) do |_handle, events|
      a = label_marker_id('aaa')
      b = label_marker_id('bbb')
      c = label_marker_id('ccc')
      d = label_marker_id('ddd')
      e = label_marker_id('eee')
      assert_equal 7, events_of_type(events, :EVENT_TYPE_ACTIVITY_TASK_SCHEDULED).size
      assert_markers(activity_event(events, 'b-a-c'), b, a, c)
      assert_markers(activity_event(events, 'b-a'), b, a)
      assert_markers(activity_event(events, 'b-after-a'), b)
      assert_markers(activity_event(events, 'd-a-e'), d, a, e)
      assert_markers(activity_event(events, 'd-a'), d, a)
      assert_markers(activity_event(events, 'd-after-a'), d)
      assert_markers(activity_event(events, 'outside'))
    end
  end

  class DetachedTaskScopeWorkflow < EventGroupWorkflow
    def execute
      a = Temporalio::Workflow.create_event_group('aaa')
      # @type var fut: Temporalio::Workflow::Future[untyped]
      fut = Temporalio::Workflow.with_event_groups(a) do
        started = Temporalio::Workflow::Future.new do
          activity('inside-before')
          @started = true
          Temporalio::Workflow.wait_condition { @released }
          activity('inside-after')
        end
        Temporalio::Workflow.wait_condition { @started }
        started
      end
      activity('outside-after-scope')
      @released = true
      fut.wait
    end
  end

  history_test :test_a_task_started_inside_a_scope_keeps_it_after_exit,
               replay: :replay_a_task_started_inside_a_scope_keeps_it_after_exit do
    run_and_events(DetachedTaskScopeWorkflow) do |_handle, events|
      a = label_marker_id('aaa')
      assert_markers(activity_event(events, 'inside-before'), a)
      assert_markers(activity_event(events, 'inside-after'), a)
      assert_markers(activity_event(events, 'outside-after-scope'))
    end
  end

  class OutsiderTaskScopeWorkflow < EventGroupWorkflow
    def execute
      a = Temporalio::Workflow.create_event_group('aaa')
      fut = Temporalio::Workflow::Future.new do
        Temporalio::Workflow.wait_condition { @started }
        activity('outside-task')
      end
      Temporalio::Workflow.with_event_groups(a) do
        @started = true
        activity('in-a')
        fut.wait
      end
    end
  end

  history_test :test_a_task_created_outside_a_scope_does_not_inherit_it,
               replay: :replay_a_task_created_outside_a_scope_does_not_inherit_it do
    run_and_events(OutsiderTaskScopeWorkflow) do |_handle, events|
      assert_markers(activity_event(events, 'in-a'), label_marker_id('aaa'))
      assert_markers(activity_event(events, 'outside-task'))
    end
  end

  class ThrowingScopeWorkflow < EventGroupWorkflow
    def execute
      a = Temporalio::Workflow.create_event_group('aaa')
      b = Temporalio::Workflow.create_event_group('bbb')
      Temporalio::Workflow.with_event_groups(a) do
        begin
          Temporalio::Workflow.with_event_groups(b) do
            activity('a-b')
            raise 'boom'
          end
        rescue RuntimeError
          nil
        end
        activity('a-after')
      end
    end
  end

  history_test :test_a_scope_unwinds_cleanly_when_its_body_throws,
               replay: :replay_a_scope_unwinds_cleanly_when_its_body_throws do
    run_and_events(ThrowingScopeWorkflow) do |_handle, events|
      a = label_marker_id('aaa')
      b = label_marker_id('bbb')
      assert_equal 2, events_of_type(events, :EVENT_TYPE_ACTIVITY_TASK_SCHEDULED).size
      assert_markers(activity_event(events, 'a-b'), a, b)
      assert_markers(activity_event(events, 'a-after'), a)
    end
  end

  ####################################################################################################
  # EG-IMPLICIT
  ####################################################################################################

  class StaticSignalHandlerWorkflow < EventGroupWorkflow
    def execute
      activity('from-main-before-signal')
      Temporalio::Workflow.wait_condition { @done }
      activity('from-main-after-signal')
    end

    workflow_signal
    def my_signal
      activity('from-static-signal')
      a = Temporalio::Workflow.create_event_group('aaa')
      Temporalio::Workflow.with_event_groups(a) { activity('from-static-signal-scoped') }
      @done = true
    end
  end

  history_test :test_static_signal_handler_implicit_group, replay: :replay_static_signal_handler_implicit_group do
    execute_workflow(StaticSignalHandlerWorkflow, activities: [NoopActivity]) do |handle|
      handle.signal(StaticSignalHandlerWorkflow.my_signal)
      handle.result
      events = fetch_events(handle)
      signal = event_marker(signaled_event_ids(events).first)
      a = label_marker_id('aaa')
      assert_markers(activity_event(events, 'from-static-signal'), signal)
      assert_markers(activity_event(events, 'from-static-signal-scoped'), signal, a)
      assert_markers(activity_event(events, 'from-main-before-signal'))
      assert_markers(activity_event(events, 'from-main-after-signal'))
    end
  end

  class RuntimeSignalHandlerWorkflow < EventGroupWorkflow
    def execute
      outside = Temporalio::Workflow.create_event_group('outside')
      inside = Temporalio::Workflow.create_event_group('inside')
      Temporalio::Workflow.with_event_groups(outside) do
        Temporalio::Workflow.signal_handlers['mySignal'] = Temporalio::Workflow::Definition::Signal.new(
          name: 'mySignal',
          to_invoke: proc do
            activity('from-runtime-signal')
            Temporalio::Workflow.with_event_groups(inside) do
              activity('from-runtime-signal-scoped')
            end
            @done = true
          end
        )
        activity('in-outside')
      end
      activity('from-main-before-signal')
      Temporalio::Workflow.wait_condition { @done }
      activity('from-main-after-signal')
    end
  end

  history_test :test_runtime_signal_handler_implicit_group, replay: :replay_runtime_signal_handler_implicit_group do
    execute_workflow(RuntimeSignalHandlerWorkflow, activities: [NoopActivity]) do |handle|
      handle.signal(:mySignal)
      handle.result
      events = fetch_events(handle)
      signal_ids = signaled_event_ids(events)
      assert_equal 1, signal_ids.size
      signal = event_marker(signal_ids.first)
      outside = label_marker_id('outside')
      inside = label_marker_id('inside')
      assert_markers(activity_event(events, 'from-runtime-signal'), signal)
      assert_markers(activity_event(events, 'in-outside'), outside)
      assert_markers(activity_event(events, 'from-runtime-signal-scoped'), signal, inside)
      assert_markers(activity_event(events, 'from-main-before-signal'))
      assert_markers(activity_event(events, 'from-main-after-signal'))
    end
  end

  class BufferedSignalWorkflow < EventGroupWorkflow
    def execute
      Temporalio::Workflow.signal_handlers['unblock'] = Temporalio::Workflow::Definition::Signal.new(
        name: 'unblock',
        to_invoke: proc { @unblocked = true }
      )
      Temporalio::Workflow.wait_condition { @unblocked }
      Temporalio::Workflow.signal_handlers['mySignal'] = Temporalio::Workflow::Definition::Signal.new(
        name: 'mySignal',
        to_invoke: proc do
          activity('from-runtime-signal')
          @handled = true
        end
      )
      Temporalio::Workflow.wait_condition { @handled }
    end
  end

  history_test :test_buffered_signal_keeps_its_original_implicit_marker,
               replay: :replay_buffered_signal_keeps_its_original_implicit_marker do
    execute_workflow(BufferedSignalWorkflow, activities: [NoopActivity]) do |handle|
      handle.signal(:mySignal)
      handle.signal(:unblock)
      handle.result
      events = fetch_events(handle)
      my_signal = events.find do |event|
        event.event_type == :EVENT_TYPE_WORKFLOW_EXECUTION_SIGNALED &&
          event.workflow_execution_signaled_event_attributes.signal_name == 'mySignal'
      end
      assert_markers(activity_event(events, 'from-runtime-signal'), event_marker(my_signal.event_id))
    end
  end

  class CatchAllSignalWorkflow < EventGroupWorkflow
    def execute
      Temporalio::Workflow.wait_condition { @done }
    end

    workflow_signal dynamic: true
    def catch_all(_name)
      activity('from-catch-all-signal')
      @done = true
    end
  end

  history_test :test_catch_all_signal_handler_implicit_group, replay: :replay_catch_all_signal_handler_implicit_group do
    execute_workflow(CatchAllSignalWorkflow, activities: [NoopActivity]) do |handle|
      handle.signal(:unknownSignal)
      handle.result
      events = fetch_events(handle)
      assert_markers(activity_event(events, 'from-catch-all-signal'), event_marker(signaled_event_ids(events).first))
    end
  end

  class StaticUpdateHandlerWorkflow < EventGroupWorkflow
    def execute
      activity('from-main-before-update')
      Temporalio::Workflow.wait_condition { @done }
      activity('from-main-after-update')
    end

    workflow_update
    def my_update
      activity('from-static-update')
      inside = Temporalio::Workflow.create_event_group('inside')
      Temporalio::Workflow.with_event_groups(inside) do
        activity('from-static-update-scoped')
      end
      @done = true
    end
  end

  history_test :test_static_update_handler_implicit_group, replay: :replay_static_update_handler_implicit_group do
    update_id = 'static-update-1'
    execute_workflow(StaticUpdateHandlerWorkflow, activities: [NoopActivity]) do |handle|
      handle.execute_update(StaticUpdateHandlerWorkflow.my_update, id: update_id)
      handle.result
      events = fetch_events(handle)
      update = update_marker(update_id)
      inside = label_marker_id('inside')
      assert_markers(activity_event(events, 'from-static-update'), update)
      assert_markers(activity_event(events, 'from-static-update-scoped'), update, inside)
      assert_markers(activity_event(events, 'from-main-before-update'))
      assert_markers(activity_event(events, 'from-main-after-update'))
    end
  end

  class RuntimeUpdateHandlerWorkflow < EventGroupWorkflow
    def execute
      outside = Temporalio::Workflow.create_event_group('outside')
      inside = Temporalio::Workflow.create_event_group('inside')
      Temporalio::Workflow.with_event_groups(outside) do
        Temporalio::Workflow.update_handlers['myUpdate'] = Temporalio::Workflow::Definition::Update.new(
          name: 'myUpdate',
          to_invoke: proc do
            activity('from-runtime-update')
            Temporalio::Workflow.with_event_groups(inside) do
              activity('from-runtime-update-scoped')
            end
            @done = true
          end
        )
        activity('in-outside')
      end
      activity('from-main-before-update')
      Temporalio::Workflow.wait_condition { @done }
      activity('from-main-after-update')
    end
  end

  history_test :test_runtime_update_handler_implicit_group, replay: :replay_runtime_update_handler_implicit_group do
    update_id = 'runtime-update-1'
    execute_workflow(RuntimeUpdateHandlerWorkflow, activities: [NoopActivity]) do |handle|
      # Updates that arrive before registration are rejected, not buffered.
      assert_eventually { activity_event(fetch_events(handle), 'in-outside') }
      handle.execute_update(:myUpdate, id: update_id)
      handle.result
      events = fetch_events(handle)
      update = update_marker(update_id)
      outside = label_marker_id('outside')
      inside = label_marker_id('inside')
      assert_markers(activity_event(events, 'from-runtime-update'), update)
      assert_markers(activity_event(events, 'in-outside'), outside)
      assert_markers(activity_event(events, 'from-runtime-update-scoped'), update, inside)
      assert_markers(activity_event(events, 'from-main-before-update'))
      assert_markers(activity_event(events, 'from-main-after-update'))
    end
  end

  class CatchAllUpdateWorkflow < EventGroupWorkflow
    def execute
      Temporalio::Workflow.wait_condition { @done }
    end

    workflow_update dynamic: true
    def catch_all(_name)
      activity('from-catch-all-update')
      @done = true
    end
  end

  history_test :test_catch_all_update_handler_implicit_group, replay: :replay_catch_all_update_handler_implicit_group do
    update_id = 'catch-all-update-1'
    execute_workflow(CatchAllUpdateWorkflow, activities: [NoopActivity]) do |handle|
      handle.execute_update(:unknownUpdate, id: update_id)
      handle.result
      events = fetch_events(handle)
      assert_markers(activity_event(events, 'from-catch-all-update'), update_marker(update_id))
    end
  end

  ####################################################################################################
  # EG-AGGREGATION
  ####################################################################################################

  class AggregationWorkflow < EventGroupWorkflow
    def execute
      a1 = Temporalio::Workflow.create_event_group('aaa')
      a2 = Temporalio::Workflow.create_event_group('aaa')
      b1 = Temporalio::Workflow.create_event_group('b-id', label: 'bbb1')
      b2 = Temporalio::Workflow.create_event_group('b-id', label: 'bbb2')
      activity('direct-duplicates', event_groups: [a2, b1, a1, b1, a2, a1])
      Temporalio::Workflow.with_event_groups(a1) do
        Temporalio::Workflow.with_event_groups(a2) do
          Temporalio::Workflow.with_event_groups(b1) { activity('nested-scopes') }
        end
      end
      Temporalio::Workflow.with_event_groups(a1) do
        Temporalio::Workflow.with_event_groups(b1) do
          activity('scope-and-direct-b', event_groups: [b1])
          activity('scope-and-direct-a-b', event_groups: [b1, a1])
        end
      end
      activity('same-instance-twice', event_groups: [a1, a1])
      activity('same-id-direct', event_groups: [b1, b2])
      Temporalio::Workflow.with_event_groups(b1) do
        activity('same-id-scope-and-direct', event_groups: [b2])
      end
    end
  end

  history_test :test_markers_dedupe_by_id, replay: :replay_markers_dedupe_by_id do
    run_and_events(AggregationWorkflow) do |_handle, events|
      a = label_marker_id('aaa')
      b = label_marker('b-id', 'bbb1')
      both = [a, b]
      assert_markers(activity_event(events, 'direct-duplicates'), *both)
      assert_markers(activity_event(events, 'nested-scopes'), *both)
      assert_markers(activity_event(events, 'scope-and-direct-b'), *both)
      assert_markers(activity_event(events, 'scope-and-direct-a-b'), *both)
      assert_markers(activity_event(events, 'same-instance-twice'), a)
      assert_marker_ids(activity_event(events, 'same-id-direct'), label_marker_id('b-id'))
      assert_marker_ids(activity_event(events, 'same-id-scope-and-direct'), label_marker_id('b-id'))
    end
  end

  ####################################################################################################
  # EG-COMMANDS
  ####################################################################################################

  class TimerCommandsWorkflow < EventGroupWorkflow
    def execute
      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      Temporalio::Workflow.with_event_groups(scope) do
        Temporalio::Workflow.sleep(0.001, event_groups: [direct])
        begin
          Temporalio::Workflow.timeout(0.001, event_groups: [direct]) { Temporalio::Workflow.wait_condition { false } }
        rescue Timeout::Error
          nil
        end
        cancel, cancel_proc = Temporalio::Cancellation.new
        long = Temporalio::Workflow::Future.new do
          Temporalio::Workflow.sleep(60, cancellation: cancel, event_groups: [direct])
        end
        Temporalio::Workflow.sleep(0.001)
        cancel_proc.call
        begin
          long.wait
        rescue Temporalio::Error::CanceledError
          nil
        end
      end
    end
  end

  history_test :test_timer_commands_carry_markers, replay: :replay_timer_commands_carry_markers do
    run_and_events(TimerCommandsWorkflow, activities: []) do |_handle, events|
      both = [label_marker_id('direct'), label_marker_id('scope')]
      ambient = [label_marker_id('scope')]
      timers = events_of_type(events, :EVENT_TYPE_TIMER_STARTED)
      assert_equal 4, timers.size
      cancels = events_of_type(events, :EVENT_TYPE_TIMER_CANCELED)
      assert_equal 1, cancels.size
      assert_markers(timers[0], *both)
      assert_markers(timers[1], *both)
      rest = timers.drop(2)
      ambient_timers = rest.select { |timer| timer.event_group_markers.map { render_marker(_1) }.sort == ambient.sort }
      both_timers = rest.select { |timer| timer.event_group_markers.map { render_marker(_1) }.sort == both.sort }
      assert_equal 1, ambient_timers.size
      assert_equal 1, both_timers.size
      assert_markers(cancels[0], *both)
    end
  end

  # Timeout.timeout and Kernel#sleep are on the illegal-call list, but with tracing disabled the
  # durable scheduler still accepts them (timeout_after / kernel_sleep). Neither exposes an
  # event_groups argument, so the ambient scope is all their timers can carry. The inner sleep
  # returns first, which cancels the timeout timer after its start command has been sent. The sleep
  # after the scope is the unscoped boundary.
  class StdlibTimerCommandsWorkflow < EventGroupWorkflow
    def execute
      scope = Temporalio::Workflow.create_event_group('scope')
      Temporalio::Workflow.with_event_groups(scope) do
        Temporalio::Workflow::Unsafe.illegal_call_tracing_disabled do
          Timeout.timeout(60) { sleep(0.001) }
        end
      end
      Temporalio::Workflow.sleep(0.001)
    end
  end

  history_test :test_stdlib_timeout_and_sleep_carry_ambient_markers,
               replay: :replay_stdlib_timeout_and_sleep_carry_ambient_markers do
    run_and_events(StdlibTimerCommandsWorkflow, activities: []) do |_handle, events|
      ambient = [label_marker_id('scope')]
      timers = events_of_type(events, :EVENT_TYPE_TIMER_STARTED)
      assert_equal 3, timers.size
      cancels = events_of_type(events, :EVENT_TYPE_TIMER_CANCELED)
      assert_equal 1, cancels.size

      timeout_timer = timers.find do |timer|
        timer.timer_started_event_attributes.start_to_fire_timeout.seconds == 60
      end
      refute_nil timeout_timer
      assert_marker_ids(timeout_timer, *ambient)
      assert_marker_ids(cancels[0], *ambient)

      short_timers = timers.reject { |timer| timer.equal?(timeout_timer) }
      scoped, unscoped = short_timers.partition { |timer| marker_ids(timer) == ambient }
      assert_equal [1, 1], [scoped.size, unscoped.size]
      assert_empty marker_ids(unscoped[0])
    end
  end

  class ActivityCommandsWorkflow < EventGroupWorkflow
    def execute
      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      Temporalio::Workflow.with_event_groups(scope) do
        Temporalio::Workflow.execute_activity(
          NoopActivity,
          start_to_close_timeout: ACT_TIMEOUT,
          schedule_to_start_timeout: 10,
          event_groups: [direct],
          activity_id: 'activity'
        )
        cancel, cancel_proc = Temporalio::Cancellation.new
        fut = Temporalio::Workflow::Future.new do
          Temporalio::Workflow.execute_activity(
            SleepActivity,
            start_to_close_timeout: ACT_TIMEOUT,
            schedule_to_start_timeout: 10,
            cancellation: cancel,
            cancellation_type: Temporalio::Workflow::ActivityCancellationType::TRY_CANCEL,
            event_groups: [direct],
            activity_id: 'activity-cancelled-sleep-5s'
          )
        end
        Temporalio::Workflow.sleep(0.001)
        cancel_proc.call
        begin
          fut.wait
        rescue Temporalio::Error::ActivityError, Temporalio::Error::CanceledError
          nil
        end
      end
    end
  end

  history_test :test_activity_commands_carry_markers, replay: :replay_activity_commands_carry_markers do
    run_and_events(ActivityCommandsWorkflow, activities: [NoopActivity, SleepActivity]) do |_handle, events|
      both = [label_marker_id('direct'), label_marker_id('scope')]
      assert_markers(activity_event(events, 'activity'), *both)
      assert_markers(activity_event(events, 'activity-cancelled-sleep-5s'), *both)
      assert_markers(single_event(events, :EVENT_TYPE_ACTIVITY_TASK_CANCEL_REQUESTED), *both)
    end
  end

  class LocalActivityCommandsWorkflow < EventGroupWorkflow
    def execute
      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      Temporalio::Workflow.with_event_groups(scope) do
        Temporalio::Workflow.execute_local_activity(
          NoopActivity,
          start_to_close_timeout: ACT_TIMEOUT,
          event_groups: [direct],
          activity_id: 'local-activity'
        )

        cancel_trigger = Temporalio::Workflow.create_event_group('cancel-trigger')
        cancelled_la = Temporalio::Workflow.create_event_group('cancelled-la')
        cancel, cancel_proc = Temporalio::Cancellation.new
        sleeping = Temporalio::Workflow::Future.new do
          Temporalio::Workflow.execute_local_activity(
            SleepActivity,
            start_to_close_timeout: ACT_TIMEOUT,
            cancellation: cancel,
            cancellation_type: Temporalio::Workflow::ActivityCancellationType::TRY_CANCEL,
            event_groups: [direct, cancelled_la],
            activity_id: 'cancelled-local-activity-sleep-5s'
          )
        end
        trigger = Temporalio::Workflow::Future.new do
          Temporalio::Workflow.execute_local_activity(
            NoopActivity,
            start_to_close_timeout: ACT_TIMEOUT,
            event_groups: [direct, cancel_trigger],
            activity_id: 'cancel-trigger'
          )
          cancel_proc.call
        end
        begin
          sleeping.wait
        rescue Temporalio::Error::ActivityError, Temporalio::Error::CanceledError
          nil
        end
        trigger.wait

        Temporalio::Workflow.execute_local_activity(
          FailFirstActivity,
          start_to_close_timeout: ACT_TIMEOUT,
          local_retry_threshold: 0.001,
          retry_policy: Temporalio::RetryPolicy.new(initial_interval: 1, backoff_coefficient: 1, max_attempts: 2),
          event_groups: [direct],
          activity_id: 'backoff-local-activity-fail-first-attempt'
        )
      end
    end
  end

  history_test :test_local_activity_commands_carry_markers, replay: :replay_local_activity_commands_carry_markers do
    execute_workflow(
      LocalActivityCommandsWorkflow,
      activities: [NoopActivity, SleepActivity, FailFirstActivity],
      task_timeout: 5
    ) do |handle|
      handle.result
      events = fetch_events(handle)
      both = [label_marker_id('direct'), label_marker_id('scope')]
      cancel_trigger = [*both, label_marker_id('cancel-trigger')]
      cancelled_la = [*both, label_marker_id('cancelled-la')]
      local_acts = markers_named(events, 'core_local_activity')
      assert_equal 5, local_acts.size
      assert_markers(local_acts[0], *both)
      assert_markers(local_acts[1], *cancel_trigger)
      assert_markers(local_acts[2], *cancelled_la)
      backoff_timer = events_of_type(events, :EVENT_TYPE_TIMER_STARTED)
      assert_equal 1, backoff_timer.size
      assert_markers(backoff_timer[0], *both)
      assert_markers(local_acts[3], *both)
      assert_markers(local_acts[4], *both)
    end
  end

  class LocalActivityBackoffLabelWorkflow < EventGroupWorkflow
    def execute
      group = Temporalio::Workflow.create_event_group('backoff', label: 'Backoff Label')
      Temporalio::Workflow.execute_local_activity(
        FailFirstActivity,
        start_to_close_timeout: ACT_TIMEOUT,
        local_retry_threshold: 0.001,
        retry_policy: Temporalio::RetryPolicy.new(initial_interval: 1, backoff_coefficient: 1, max_attempts: 2),
        event_groups: [group],
        activity_id: 'backoff-local-activity'
      )
    end
  end

  history_test :test_local_activity_backoff_rebuilds_label_markers,
               replay: :replay_local_activity_backoff_rebuilds_label_markers do
    codec = Base64Codec.new
    client = Temporalio::Client.new(
      **env.client.options.with(data_converter: Temporalio::Converters::DataConverter.new(payload_codec: codec)).to_h
    )
    run_and_events(
      LocalActivityBackoffLabelWorkflow,
      activities: [FailFirstActivity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default,
      task_timeout: 5
    ) do |_handle, events|
      local_acts = markers_named(events, 'core_local_activity')
      assert_equal 2, local_acts.size
      local_acts.each do |event|
        assert_equal 'test/base64', label_payload_of(event, 'backoff').first
        decoded = codec.decode([raw_label_payload(event, 'backoff')]).first
        assert_equal 'Backoff Label', Temporalio::Converters::PayloadConverter.default.from_payload(decoded)
      end
    end
  end

  class ChildWorkflowCommandsWorkflow < EventGroupWorkflow
    def execute
      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      Temporalio::Workflow.with_event_groups(scope) do
        Temporalio::Workflow.start_child_workflow(
          NoopChildWorkflow,
          id: "#{Temporalio::Workflow.info.workflow_id}_child",
          event_groups: [direct]
        )
        cancel, cancel_proc = Temporalio::Cancellation.new
        fut = Temporalio::Workflow::Future.new do
          Temporalio::Workflow.execute_child_workflow(
            SleepChildWorkflow,
            id: "#{Temporalio::Workflow.info.workflow_id}_child_cancel",
            cancellation: cancel,
            cancellation_type: Temporalio::Workflow::ChildWorkflowCancellationType::WAIT_CANCELLATION_REQUESTED,
            event_groups: [direct]
          )
        end
        Temporalio::Workflow.sleep(0.001)
        cancel_proc.call
        begin
          fut.wait
        rescue Temporalio::Error::ChildWorkflowError, Temporalio::Error::CanceledError
          nil
        end
      end
    end
  end

  history_test :test_child_workflow_commands_carry_markers, replay: :replay_child_workflow_commands_carry_markers do
    run_and_events(
      ChildWorkflowCommandsWorkflow,
      activities: [],
      more_workflows: [NoopChildWorkflow, SleepChildWorkflow]
    ) do |_handle, events|
      both = [label_marker_id('direct'), label_marker_id('scope')]
      initiated = events_of_type(events, :EVENT_TYPE_START_CHILD_WORKFLOW_EXECUTION_INITIATED)
      assert_equal 2, initiated.size
      assert_markers(initiated[0], *both)
      assert_markers(initiated[1], *both)
      assert_markers(single_event(events, :EVENT_TYPE_REQUEST_CANCEL_EXTERNAL_WORKFLOW_EXECUTION_INITIATED), *both)
    end
  end

  class NexusCommandsWorkflow < EventGroupWorkflow
    def execute(endpoint)
      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      client = Temporalio::Workflow.create_nexus_client(endpoint:, service: 'test-service')
      Temporalio::Workflow.with_event_groups(scope) do
        client.execute_operation('echo', 'success', event_groups: [direct])
        cancel, cancel_proc = Temporalio::Cancellation.new
        running = Temporalio::Workflow::Future.new do
          client.execute_operation(
            'workflow-operation',
            { 'action' => 'wait-for-cancel' },
            cancellation: cancel,
            cancellation_type: Temporalio::Workflow::NexusOperationCancellationType::TRY_CANCEL,
            event_groups: [direct]
          )
        end
        Temporalio::Workflow.sleep(0.001)
        cancel_proc.call
        begin
          running.wait
        rescue Temporalio::Error::NexusOperationError, Temporalio::Error::CanceledError
          nil
        end
      end
    end
  end

  exclude_from_cloud :needs_cloud_adaptation,
                     'Requires Cloud Nexus endpoint setup and a Go worker with Cloud TLS configuration.'
  history_test :test_nexus_operation_commands_carry_markers, replay: :replay_nexus_operation_commands_carry_markers do
    env.with_kitchen_sink_worker(nexus: true) do |task_queue|
      endpoint = "nexus-endpoint-#{task_queue}"
      run_and_events(NexusCommandsWorkflow, endpoint, activities: []) do |_handle, events|
        both = [label_marker_id('direct'), label_marker_id('scope')]
        scheduled = events_of_type(events, :EVENT_TYPE_NEXUS_OPERATION_SCHEDULED)
        assert_equal 2, scheduled.size
        assert_markers(scheduled[0], *both)
        assert_markers(scheduled[1], *both)
        assert_markers(single_event(events, :EVENT_TYPE_NEXUS_OPERATION_CANCEL_REQUESTED), *both)
      end
    end
  end

  class ExternalWorkflowCommandsWorkflow < EventGroupWorkflow
    def execute
      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      missing = Temporalio::Workflow.external_workflow_handle('event-groups-no-such-workflow')
      Temporalio::Workflow.with_event_groups(scope) do
        begin
          missing.signal('signal', event_groups: [direct])
        rescue Temporalio::Error
          nil
        end
        begin
          missing.cancel(event_groups: [direct])
        rescue Temporalio::Error
          nil
        end
      end
    end
  end

  history_test :test_external_workflow_commands_carry_markers,
               replay: :replay_external_workflow_commands_carry_markers do
    run_and_events(ExternalWorkflowCommandsWorkflow, activities: []) do |_handle, events|
      both = [label_marker_id('direct'), label_marker_id('scope')]
      assert_markers(single_event(events, :EVENT_TYPE_SIGNAL_EXTERNAL_WORKFLOW_EXECUTION_INITIATED), *both)
      assert_markers(single_event(events, :EVENT_TYPE_REQUEST_CANCEL_EXTERNAL_WORKFLOW_EXECUTION_INITIATED), *both)
    end
  end

  class ChildWorkflowSignalCommandsWorkflow < EventGroupWorkflow
    def execute
      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      child = Temporalio::Workflow.start_child_workflow(
        WaitForSignalChildWorkflow,
        id: "#{Temporalio::Workflow.info.workflow_id}_child"
      )
      Temporalio::Workflow.with_event_groups(scope) { child.signal(:noop, event_groups: [direct]) }
      child.result
    end
  end

  history_test :test_child_workflow_signal_commands_carry_markers,
               replay: :replay_child_workflow_signal_commands_carry_markers do
    run_and_events(
      ChildWorkflowSignalCommandsWorkflow,
      activities: [],
      more_workflows: [WaitForSignalChildWorkflow]
    ) do |_handle, events|
      both = [label_marker_id('direct'), label_marker_id('scope')]
      assert_markers(single_event(events, :EVENT_TYPE_SIGNAL_EXTERNAL_WORKFLOW_EXECUTION_INITIATED), *both)
    end
  end

  class MetadataCommandsWorkflow < EventGroupWorkflow
    def execute
      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      Temporalio::Workflow.with_event_groups(scope) do
        Temporalio::Workflow.upsert_memo({ 'some-key' => 'some-value' }, event_groups: [direct])
        Temporalio::Workflow.upsert_search_attributes(
          WorkerWorkflowEventGroupsTest::ATTR_KEY_BOOLEAN.value_set(false),
          event_groups: [direct]
        )
        Temporalio::Workflow.patched('my-patch-1', event_groups: [direct])
        Temporalio::Workflow.deprecate_patch('my-patch-2', event_groups: [direct])
      end
    end
  end

  exclude_from_cloud :needs_cloud_adaptation,
                     'Requires custom search attributes that the Cloud harness does not provision.'
  history_test :test_metadata_commands_carry_markers, replay: :replay_metadata_commands_carry_markers do
    env.ensure_common_search_attribute_keys
    run_and_events(MetadataCommandsWorkflow, activities: []) do |_handle, events|
      both = [label_marker_id('direct'), label_marker_id('scope')]
      assert_markers(single_event(events, :EVENT_TYPE_WORKFLOW_PROPERTIES_MODIFIED), *both)
      patches = markers_named(events, 'core_patch')
      assert_equal 2, patches.size
      patches.each { |patch| assert_markers(patch, *both) }
      upserts = events_of_type(events, :EVENT_TYPE_UPSERT_WORKFLOW_SEARCH_ATTRIBUTES)
      assert_equal 3, upserts.size
      upserts.each { |upsert| assert_markers(upsert, *both) }
    end
  end

  class ContinueAsNewCommandsWorkflow < EventGroupWorkflow
    def execute(second_run = nil)
      return if second_run

      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      Temporalio::Workflow.with_event_groups(scope) do
        raise Temporalio::Workflow::ContinueAsNewError.new(true, event_groups: [direct])
      end
    end
  end

  history_test :test_continue_as_new_carries_markers, replay: :replay_continue_as_new_carries_markers do
    execute_workflow(ContinueAsNewCommandsWorkflow, false, activities: []) do |handle|
      handle.result
      first = env.client.workflow_handle(handle.id, run_id: handle.first_execution_run_id)
      events = fetch_events(first)
      both = [label_marker_id('direct'), label_marker_id('scope')]
      assert_markers(single_event(events, :EVENT_TYPE_WORKFLOW_EXECUTION_CONTINUED_AS_NEW), *both)
    end
  end

  class EmptyIdAndLabelWorkflow < EventGroupWorkflow
    def execute
      errors = []
      begin
        Temporalio::Workflow.create_event_group('')
      rescue ArgumentError => e
        errors << e.message
      end
      begin
        Temporalio::Workflow.create_event_group('id', label: '')
      rescue ArgumentError => e
        errors << e.message
      end
      errors
    end
  end

  history_test :test_event_group_rejects_empty_id_and_label, replay: :replay_event_group_rejects_empty_id_and_label do
    assert_equal(
      ['Event group id cannot be empty', 'Event group label cannot be empty'],
      execute_workflow(EmptyIdAndLabelWorkflow, activities: [])
    )
  end

  def test_create_event_group_requires_workflow_context
    err = assert_raises(Temporalio::Error) { Temporalio::Workflow.create_event_group('outside-workflow') }
    assert_equal 'Not in workflow environment', err.message
  end

  # Outbound interceptors may add direct groups and wrap command creation in further scopes. Capture has to happen
  # inside that call, including for continue-as-new, which builds its command later from the raised error.
  class EventGroupOutboundInterceptor
    include Temporalio::Worker::Interceptor::Workflow

    def intercept_workflow(next_interceptor)
      Inbound.new(next_interceptor)
    end

    class Inbound < Temporalio::Worker::Interceptor::Workflow::Inbound
      def init(outbound)
        super(Outbound.new(outbound))
      end
    end

    class Outbound < Temporalio::Worker::Interceptor::Workflow::Outbound
      def sleep(input)
        scope = Temporalio::Workflow.create_event_group('from-interceptor')
        direct = Temporalio::Workflow.create_event_group('interceptor-direct')
        Temporalio::Workflow.with_event_groups(scope) do
          super(input.with(event_groups: [*input.event_groups, direct]))
        end
      end

      def initialize_continue_as_new_error(input)
        Temporalio::Workflow.with_event_groups(
          Temporalio::Workflow.create_event_group('interceptor-direct'),
          Temporalio::Workflow.create_event_group('from-interceptor')
        ) { super }
      end
    end
  end

  class InterceptorCommandsWorkflow < EventGroupWorkflow
    def execute(continued = nil)
      return if continued

      direct = Temporalio::Workflow.create_event_group('direct')
      scope = Temporalio::Workflow.create_event_group('scope')
      Temporalio::Workflow.with_event_groups(scope) do
        Temporalio::Workflow.sleep(0.001, event_groups: [direct])
        raise Temporalio::Workflow::ContinueAsNewError.new(true, event_groups: [direct])
      end
    end
  end

  history_test :test_outbound_interceptor_can_add_event_groups,
               replay: :replay_outbound_interceptor_can_add_event_groups do
    expected = [
      label_marker_id('direct'),
      label_marker_id('scope'),
      label_marker_id('from-interceptor'),
      label_marker_id('interceptor-direct')
    ]
    execute_workflow(
      InterceptorCommandsWorkflow,
      false,
      activities: [],
      interceptors: [EventGroupOutboundInterceptor.new]
    ) do |handle|
      handle.result
      first = env.client.workflow_handle(handle.id, run_id: handle.first_execution_run_id)
      events = fetch_events(first)
      assert_markers(single_event(events, :EVENT_TYPE_TIMER_STARTED), *expected)
      assert_markers(single_event(events, :EVENT_TYPE_WORKFLOW_EXECUTION_CONTINUED_AS_NEW), *expected)
    end
  end

  ####################################################################################################
  # Test helpers
  ####################################################################################################

  class NoopActivity < Temporalio::Activity::Definition
    def execute
      nil
    end
  end

  class ControlActivity < Temporalio::Activity::Definition
    def execute(value)
      value
    end
  end

  class SleepActivity < Temporalio::Activity::Definition
    def execute
      sleep 5
    end
  end

  class FailFirstActivity < Temporalio::Activity::Definition
    def execute
      return unless Temporalio::Activity::Context.current.info.attempt == 1

      raise Temporalio::Error::ApplicationError, 'retry me'
    end
  end

  class NoopChildWorkflow < Temporalio::Workflow::Definition
    def execute
      nil
    end
  end

  class SleepChildWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.sleep(5)
    end
  end

  class WaitForSignalChildWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.wait_condition { @done }
    end

    workflow_signal
    def noop
      @done = true
    end
  end

  class CustomStringConverter < Temporalio::Converters::PayloadConverter::Encoding
    def encoding
      'custom'
    end

    def to_payload(value, hint: nil) # rubocop:disable Lint/UnusedMethodArgument
      return unless value.is_a?(String)

      Temporalio::Api::Common::V1::Payload.new(
        metadata: { 'encoding' => encoding },
        data: "custom-converter-#{value}".b
      )
    end

    def from_payload(payload, hint: nil) # rubocop:disable Lint/UnusedMethodArgument
      text = payload.data
      prefix = 'custom-converter-'
      text.start_with?(prefix) ? text.delete_prefix(prefix) : text
    end
  end

  def events_of_type(events, event_type)
    events.select { |event| event.event_type == event_type }
  end

  def single_event(events, event_type)
    matches = events_of_type(events, event_type)
    assert_equal 1, matches.size, "expected 1 #{event_type}, got #{matches.size}"
    matches.first
  end

  def activity_event(events, activity_id)
    match = events.find do |event|
      event.event_type == :EVENT_TYPE_ACTIVITY_TASK_SCHEDULED &&
        event.activity_task_scheduled_event_attributes.activity_id == activity_id
    end
    refute_nil match, "no activity #{activity_id.inspect}"
    match
  end

  def markers_named(events, marker_name)
    events.select do |event|
      event.event_type == :EVENT_TYPE_MARKER_RECORDED &&
        event.marker_recorded_event_attributes.marker_name == marker_name
    end
  end

  def signaled_event_ids(events)
    events.filter_map do |event|
      event.event_id if event.event_type == :EVENT_TYPE_WORKFLOW_EXECUTION_SIGNALED
    end
  end

  def render_marker(marker)
    case marker.variant
    when :inbound_event
      "event:#{marker.inbound_event.inbound_event_id}"
    when :inbound_update
      "update:#{marker.inbound_update.inbound_update_id}"
    else
      if marker.label.has_label?
        begin
          label = Temporalio::Converters::PayloadConverter.default.from_payload(marker.label.label)
          "label:#{marker.label.id}:#{label}"
        rescue StandardError
          "label:#{marker.label.id}"
        end
      else
        "label:#{marker.label.id}"
      end
    end
  end

  def render_marker_id(marker)
    case marker.variant
    when :inbound_event
      "event:#{marker.inbound_event.inbound_event_id}"
    when :inbound_update
      "update:#{marker.inbound_update.inbound_update_id}"
    else
      "label:#{marker.label.id}"
    end
  end

  def marker_ids(event)
    event.event_group_markers.map { |marker| render_marker_id(marker) }.sort
  end

  def assert_markers(event, *expected)
    actual = event.event_group_markers.map { |marker| render_marker(marker) }
    assert_equal expected.size, actual.size, "marker count #{actual} != #{expected}"
    assert_equal expected.sort, actual.sort
  end

  def assert_marker_ids(event, *expected)
    actual = marker_ids(event)
    assert_equal expected.size, actual.size, "marker id count #{actual} != #{expected}"
    assert_equal expected.sort, actual.sort
  end

  def label_marker(group_id, label)
    "label:#{group_id}:#{label}"
  end

  def label_marker_id(group_id)
    "label:#{group_id}"
  end

  def event_marker(event_id)
    "event:#{event_id}"
  end

  def update_marker(update_id)
    "update:#{update_id}"
  end

  def label_payload_of(event, marker_id)
    event.event_group_markers.each do |marker|
      next unless marker.variant == :label && marker.label.id == marker_id

      flunk "label marker #{marker_id.inspect} has no payload" unless marker.label.has_label?

      encoding = marker.label.label.metadata['encoding']
      return [encoding, marker.label.label.data]
    end
    flunk "no label marker #{marker_id.inspect} on event"
  end

  def label_payload_set?(event, marker_id)
    event.event_group_markers.each do |marker|
      next unless marker.variant == :label && marker.label.id == marker_id

      return marker.label.has_label?
    end
    flunk "no label marker #{marker_id.inspect} on event"
  end

  def raw_label_payload(event, marker_id)
    event.event_group_markers.each do |marker|
      next unless marker.variant == :label && marker.label.id == marker_id

      return marker.label.label
    end
    flunk "no label marker #{marker_id.inspect} on event"
  end

  def fetch_events(handle)
    handle.fetch_history_events.to_a
  end

  def run_and_events(workflow, *args, activities: [NoopActivity], more_workflows: [], **kwargs)
    execute_workflow(workflow, *args, activities:, more_workflows:, **kwargs) do |handle|
      handle.result
      yield handle, fetch_events(handle)
    end
  end

  def self.replay_user_provided_label_ids
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [UserProvidedIdsWorkflow]
    )
  end

  def self.replay_label_payload_is_json_plain
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [LabelPayloadWorkflow]
    )
  end

  def self.replay_label_payload_uses_default_converter_not_worker_converter
    converter = Temporalio::Converters::PayloadConverter::Composite.new(
      CustomStringConverter.new, *Temporalio::Converters::PayloadConverter.new_with_defaults.converters.values
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [LabelPayloadWorkflow],
      data_converter: Temporalio::Converters::DataConverter.new(payload_converter: converter)
    )
  end

  def self.replay_label_payload_is_codec_encoded_but_ids_are_not
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [LabelPayloadWorkflow],
      data_converter: Temporalio::Converters::DataConverter.new(payload_codec: Base64Codec.new),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_commands_in_a_scope_carry_its_marker
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ScopeBaselineWorkflow, NoopChildWorkflow]
    )
  end

  def self.replay_nesting_scopes_composes
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [NestedScopesWorkflow]
    )
  end

  def self.replay_reentering_a_group_nests_correctly
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ReenteredScopeWorkflow]
    )
  end

  def self.replay_a_group_can_be_scoped_from_two_concurrent_branches
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ConcurrentScopesWorkflow]
    )
  end

  def self.replay_a_task_started_inside_a_scope_keeps_it_after_exit
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [DetachedTaskScopeWorkflow]
    )
  end

  def self.replay_a_task_created_outside_a_scope_does_not_inherit_it
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [OutsiderTaskScopeWorkflow]
    )
  end

  def self.replay_a_scope_unwinds_cleanly_when_its_body_throws
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ThrowingScopeWorkflow]
    )
  end

  def self.replay_static_signal_handler_implicit_group
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [StaticSignalHandlerWorkflow]
    )
  end

  def self.replay_runtime_signal_handler_implicit_group
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [RuntimeSignalHandlerWorkflow]
    )
  end

  def self.replay_buffered_signal_keeps_its_original_implicit_marker
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [BufferedSignalWorkflow]
    )
  end

  def self.replay_catch_all_signal_handler_implicit_group
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [CatchAllSignalWorkflow]
    )
  end

  def self.replay_static_update_handler_implicit_group
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [StaticUpdateHandlerWorkflow]
    )
  end

  def self.replay_runtime_update_handler_implicit_group
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [RuntimeUpdateHandlerWorkflow]
    )
  end

  def self.replay_catch_all_update_handler_implicit_group
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [CatchAllUpdateWorkflow]
    )
  end

  def self.replay_markers_dedupe_by_id
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [AggregationWorkflow]
    )
  end

  def self.replay_timer_commands_carry_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [TimerCommandsWorkflow]
    )
  end

  def self.replay_stdlib_timeout_and_sleep_carry_ambient_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [StdlibTimerCommandsWorkflow]
    )
  end

  def self.replay_activity_commands_carry_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ActivityCommandsWorkflow]
    )
  end

  def self.replay_local_activity_commands_carry_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [LocalActivityCommandsWorkflow]
    )
  end

  def self.replay_local_activity_backoff_rebuilds_label_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [LocalActivityBackoffLabelWorkflow],
      data_converter: Temporalio::Converters::DataConverter.new(payload_codec: Base64Codec.new),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_child_workflow_commands_carry_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ChildWorkflowCommandsWorkflow, NoopChildWorkflow, SleepChildWorkflow]
    )
  end

  def self.replay_nexus_operation_commands_carry_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [NexusCommandsWorkflow]
    )
  end

  def self.replay_external_workflow_commands_carry_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ExternalWorkflowCommandsWorkflow]
    )
  end

  def self.replay_child_workflow_signal_commands_carry_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ChildWorkflowSignalCommandsWorkflow, WaitForSignalChildWorkflow]
    )
  end

  def self.replay_metadata_commands_carry_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [MetadataCommandsWorkflow]
    )
  end

  def self.replay_continue_as_new_carries_markers
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ContinueAsNewCommandsWorkflow]
    )
  end

  def self.replay_event_group_rejects_empty_id_and_label
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [EmptyIdAndLabelWorkflow]
    )
  end

  def self.replay_outbound_interceptor_can_add_event_groups
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [InterceptorCommandsWorkflow],
      interceptors: [EventGroupOutboundInterceptor.new]
    )
  end

end
