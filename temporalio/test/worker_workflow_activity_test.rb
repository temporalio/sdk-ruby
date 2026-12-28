# frozen_string_literal: true

require 'securerandom'
require 'temporalio/client'
require 'temporalio/converters/data_converter'
require 'temporalio/testing'
require 'temporalio/worker'
require 'temporalio/worker/workflow_replayer'
require 'temporalio/workflow'
require 'test'

class WorkerWorkflowActivityTest < Test
  class SimpleActivity < Temporalio::Activity::Definition
    def execute(value)
      "from activity: #{value}"
    end
  end

  class SimpleWorkflow < Temporalio::Workflow::Definition
    def execute(scenario)
      case scenario.to_sym
      when :remote
        Temporalio::Workflow.execute_activity(SimpleActivity, 'remote', start_to_close_timeout: 10)
      when :remote_symbol_name
        Temporalio::Workflow.execute_activity(:SimpleActivity, 'remote', start_to_close_timeout: 10)
      when :remote_string_name
        Temporalio::Workflow.execute_activity('SimpleActivity', 'remote', start_to_close_timeout: 10)
      when :local
        Temporalio::Workflow.execute_local_activity(SimpleActivity, 'local', start_to_close_timeout: 10)
      when :local_symbol_name
        Temporalio::Workflow.execute_local_activity(:SimpleActivity, 'local', start_to_close_timeout: 10)
      when :local_string_name
        Temporalio::Workflow.execute_local_activity('SimpleActivity', 'local', start_to_close_timeout: 10)
      when :remote_with_summary
        Temporalio::Workflow.execute_activity(SimpleActivity, 'remote',
                                              start_to_close_timeout: 10, summary: 'remote summary')
      when :local_with_summary
        Temporalio::Workflow.execute_local_activity(SimpleActivity, 'local',
                                                    start_to_close_timeout: 10, summary: 'local summary')
      else
        raise NotImplementedError
      end
    end
  end

  history_test :test_simple, replay: :replay_simple do
    assert_equal 'from activity: remote',
                 execute_workflow(SimpleWorkflow, :remote, activities: [SimpleActivity])
    assert_equal 'from activity: remote',
                 execute_workflow(SimpleWorkflow, :remote_symbol_name, activities: [SimpleActivity])
    assert_equal 'from activity: remote',
                 execute_workflow(SimpleWorkflow, :remote_string_name, activities: [SimpleActivity])
    assert_equal 'from activity: local',
                 execute_workflow(SimpleWorkflow, :local, activities: [SimpleActivity])
    assert_equal 'from activity: local',
                 execute_workflow(SimpleWorkflow, :local_symbol_name, activities: [SimpleActivity])
    assert_equal 'from activity: local',
                 execute_workflow(SimpleWorkflow, :local_string_name, activities: [SimpleActivity])
  end

  class GoNoResultActivityWorkflow < Temporalio::Workflow::Definition
    def execute(activity_task_queue)
      Temporalio::Workflow.execute_activity(
        'no_result_activity',
        task_queue: activity_task_queue,
        start_to_close_timeout: 10
      )
    end
  end

  exclude_from_cloud :needs_cloud_adaptation,
                     'The Go kitchen-sink worker does not receive Cloud TLS configuration.'
  history_test :test_activity_without_result_from_go_sdk, replay: :replay_activity_without_result_from_go_sdk do
    env.with_kitchen_sink_worker do |activity_task_queue|
      execute_workflow(GoNoResultActivityWorkflow, activity_task_queue) do |handle|
        assert_nil assert_eventually_complete(handle:)
      end
    end
  end

  class FailureActivity < Temporalio::Activity::Definition
    def execute
      raise Temporalio::Error::ApplicationError.new('Intentional error', 'detail1', 'detail2', non_retryable: true)
    end
  end

  class FailureWorkflow < Temporalio::Workflow::Definition
    def execute(local)
      if local
        Temporalio::Workflow.execute_local_activity(FailureActivity, start_to_close_timeout: 10)
      else
        Temporalio::Workflow.execute_activity(FailureActivity, start_to_close_timeout: 10)
      end
    end
  end

  history_test :test_failure, replay: :replay_failure do
    # Most activity failure testing is already part of activity tests, this is just for checking it's propagated

    err = assert_raises(Temporalio::Error::WorkflowFailedError) do
      execute_workflow(FailureWorkflow, false, activities: [FailureActivity])
    end
    assert_instance_of Temporalio::Error::ActivityError, err.cause
    assert_instance_of Temporalio::Error::ApplicationError, err.cause.cause
    assert_equal %w[detail1 detail2], err.cause.cause.details

    err = assert_raises(Temporalio::Error::WorkflowFailedError) do
      execute_workflow(FailureWorkflow, true, activities: [FailureActivity])
    end
    assert_instance_of Temporalio::Error::ApplicationError, err.cause
    assert_equal %w[detail1 detail2], err.cause.details
  end

  class CancellationSleepActivity < Temporalio::Activity::Definition
    def execute(amount)
      sleep(amount)
    end
  end

  class CancellationActivity < Temporalio::Activity::Definition
    attr_reader :started, :done

    def initialize
      # Can't use queue because we need to heartbeat during pop and timeout is not in Ruby 3.1
      @force_complete = false
      @force_complete_mutex = Mutex.new
    end

    def execute
      @started = true
      # Heartbeat every 100ms
      loop do
        Temporalio::Activity::Context.current.heartbeat
        # Check or sleep-then-loop
        val = @force_complete_mutex.synchronize { @force_complete }
        if val
          @done = :success
          return val
        end
        sleep(0.1)
      end
    rescue Temporalio::Error::CanceledError
      @done ||= :canceled
      sleep(0.1)
      'cancel swallowed'
    ensure
      @done ||= :failure # rubocop:disable Naming/MemoizedInstanceVariableName
    end

    def force_complete(value)
      @force_complete_mutex.synchronize { @force_complete = value }
    end
  end

  class CancellationWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.wait_condition { false }
    end

    workflow_update
    def run(scenario, local)
      cancellation_type = case scenario.to_sym
                          when :try_cancel
                            Temporalio::Workflow::ActivityCancellationType::TRY_CANCEL
                          when :wait_cancel
                            Temporalio::Workflow::ActivityCancellationType::WAIT_CANCELLATION_COMPLETED
                          when :abandon
                            Temporalio::Workflow::ActivityCancellationType::ABANDON
                          else
                            raise NotImplementedError
                          end
      # Start
      cancellation, cancel_proc = Temporalio::Cancellation.new
      fut = Temporalio::Workflow::Future.new do
        if local
          Temporalio::Workflow.execute_local_activity(CancellationActivity,
                                                      schedule_to_close_timeout: 10,
                                                      cancellation:,
                                                      cancellation_type:)
        else
          Temporalio::Workflow.execute_activity(CancellationActivity,
                                                schedule_to_close_timeout: 10,
                                                heartbeat_timeout: 5,
                                                cancellation:,
                                                cancellation_type:)
        end
      end

      # Wait a bit then cancel
      if local
        Temporalio::Workflow.execute_local_activity(CancellationSleepActivity, 0.1,
                                                    schedule_to_close_timeout: 10)
      else
        Temporalio::Workflow.sleep(0.1)
      end
      cancel_proc.call

      fut.wait
    end
  end

  history_test :test_cancellation, replay: :replay_cancellation do
    [true, false].each do |local|
      # Try cancel
      # TODO(cretz): This is not working for local because worker shutdown hangs when local activity completes after
      # shutdown started
      unless local
        act = CancellationActivity.new
        execute_workflow(CancellationWorkflow, activities: [act, CancellationSleepActivity],
                                               max_heartbeat_throttle_interval: 0.2,
                                               task_timeout: 3) do |handle|
          update_handle = handle.start_update(
            CancellationWorkflow.run, :try_cancel, local,
            wait_for_stage: Temporalio::Client::WorkflowUpdateWaitStage::ACCEPTED
          )
          err = assert_raises(Temporalio::Error::WorkflowUpdateFailedError) { update_handle.result }
          assert_instance_of Temporalio::Error::ActivityError, err.cause
          assert_instance_of Temporalio::Error::CanceledError, err.cause.cause
          assert_eventually { assert_equal :canceled, act.done }
        end
      end

      # Wait cancel
      act = CancellationActivity.new
      execute_workflow(CancellationWorkflow, activities: [act, CancellationSleepActivity],
                                             max_heartbeat_throttle_interval: 0.2,
                                             task_timeout: 3) do |handle|
        update_handle = handle.start_update(
          CancellationWorkflow.run, :wait_cancel, local,
          wait_for_stage: Temporalio::Client::WorkflowUpdateWaitStage::ACCEPTED
        )
        # assert_eventually { assert act.started }
        # handle.signal(CancellationWorkflow.cancel)
        assert_equal 'cancel swallowed', update_handle.result
        assert_equal :canceled, act.done
      end

      # Abandon cancel
      act = CancellationActivity.new
      execute_workflow(CancellationWorkflow, activities: [act, CancellationSleepActivity],
                                             max_heartbeat_throttle_interval: 0.2,
                                             task_timeout: 3) do |handle|
        update_handle = handle.start_update(
          CancellationWorkflow.run, :abandon, local,
          wait_for_stage: Temporalio::Client::WorkflowUpdateWaitStage::ACCEPTED
        )
        # assert_eventually { assert act.started }
        # handle.signal(CancellationWorkflow.cancel)
        err = assert_raises(Temporalio::Error::WorkflowUpdateFailedError) { update_handle.result }
        assert_instance_of Temporalio::Error::ActivityError, err.cause
        assert_instance_of Temporalio::Error::CanceledError, err.cause.cause
        assert_nil act.done
        sleep(0.2)
        act.force_complete 'manually complete'
        assert_eventually { assert_equal :success, act.done }
      end
    end
  end

  class LocalBackoffActivity < Temporalio::Activity::Definition
    def execute
      # Succeed on the third attempt
      return 'done' if Temporalio::Activity::Context.current.info.attempt == 3

      raise 'Intentional failure'
    end
  end

  class LocalBackoffWorkflow < Temporalio::Workflow::Definition
    def execute
      # Give a fixed retry of every 200ms, but with a local threshold of 100ms
      Temporalio::Workflow.execute_local_activity(
        LocalBackoffActivity,
        schedule_to_close_timeout: 30,
        local_retry_threshold: 0.1,
        retry_policy: Temporalio::RetryPolicy.new(initial_interval: 0.2, backoff_coefficient: 1)
      )
    end
  end

  history_test :test_local_backoff, replay: :replay_local_backoff do
    execute_workflow(LocalBackoffWorkflow, activities: [LocalBackoffActivity]) do |handle|
      assert_equal 'done', handle.result
      history = handle.fetch_history
      # Make sure there were two 200ms timers
      assert_equal(2, history.events.count do |e|
        e.timer_started_event_attributes&.start_to_fire_timeout&.to_f == 0.2 # rubocop:disable Lint/FloatComparison
      end)

      backoffs = history.events.filter_map do |event|
        marker = event.marker_recorded_event_attributes
        next unless marker&.marker_name == 'core_local_activity'

        data = JSON.parse(marker.details['data'].payloads.first.data)
        data if data['backoff']
      end
      assert_equal 2, backoffs.size
      first, retry_marker = backoffs
      refute_equal first['seq'], retry_marker['seq']
      # The retry's marker shows whether lang preserved the origin from the first backoff.
      backoffs.each do |marker|
        assert_equal({ 'seq' => first['seq'], 'activity_id' => first['activity_id'] }, marker['local_activity_origin'])
      end
      assert_nil Temporalio::Worker::WorkflowReplayer.new(workflows: [LocalBackoffWorkflow])
                                                     .replay_workflow(history)
                                                     .replay_failure
    end
  end

  class CancellationDetailsActivity < Temporalio::Activity::Definition
    def initialize(queue)
      @queue = queue
    end

    def execute(swallow)
      @queue << Temporalio::Activity::Context.current.info.activity_id
      loop do
        Temporalio::Activity::Context.current.heartbeat
        sleep(0.1)
      end
    rescue Temporalio::Error::CanceledError
      Temporalio::Activity::Context.current.heartbeat('final-heartbeat')
      # Reraise if not catching
      raise unless swallow

      det = Temporalio::Activity::Context.current.cancellation_details
      "canceled - paused: #{det&.paused?}, requested: #{det&.cancel_requested?}, reset: #{det&.reset?}"
    end
  end

  class CancellationDetailsWorkflow < Temporalio::Workflow::Definition
    def execute(swallow)
      Temporalio::Workflow.execute_activity(
        CancellationDetailsActivity, swallow,
        start_to_close_timeout: 1000, heartbeat_timeout: 3
      )
    end
  end

  exclude_from_cloud :requires_cloud_provisioning,
                     'Requires Activity pause and reset APIs that are not enabled in Cloud CI.'
  history_test :test_cancellation_pause, replay: :replay_cancellation_pause do
    # Swallow
    queue = Queue.new
    execute_workflow(
      CancellationDetailsWorkflow, true,
      activities: [CancellationDetailsActivity.new(queue)]
    ) do |handle|
      # Wait for activity to start
      activity_id = queue.pop(timeout: 10)
      assert activity_id
      # Send pause, and confirm we get what we expect
      req = Temporalio::Api::WorkflowService::V1::PauseActivityRequest.new(
        namespace: env.client.namespace,
        execution: Temporalio::Api::Common::V1::WorkflowExecution.new(
          workflow_id: handle.id,
          run_id: handle.result_run_id
        ),
        identity: env.client.connection.options.identity,
        id: activity_id,
        reason: 'my reason'
      )
      env.client.workflow_service.pause_activity(req)
      assert_equal 'canceled - paused: true, requested: false, reset: false', handle.result
    end

    # Re-raise
    queue = Queue.new
    execute_workflow(
      CancellationDetailsWorkflow, false,
      activities: [CancellationDetailsActivity.new(queue)]
    ) do |handle|
      # Wait for activity to start
      activity_id = queue.pop(timeout: 10)
      assert activity_id
      # Send pause, and confirm we get what we expect
      req = Temporalio::Api::WorkflowService::V1::PauseActivityRequest.new(
        namespace: env.client.namespace,
        execution: Temporalio::Api::Common::V1::WorkflowExecution.new(
          workflow_id: handle.id,
          run_id: handle.result_run_id
        ),
        identity: env.client.connection.options.identity,
        id: activity_id,
        reason: 'my reason'
      )
      env.client.workflow_service.pause_activity(req)
      assert_eventually do
        acts = handle.describe.raw_description.pending_activities
        assert acts.size == 1
        assert acts.first.paused
        assert_equal '"final-heartbeat"', acts.first.heartbeat_details&.payloads&.first&.data # rubocop:disable Style/SafeNavigationChainLength
      end
    end
  end

  exclude_from_cloud :requires_cloud_provisioning,
                     'Requires Activity pause and reset APIs that are not enabled in Cloud CI.'
  history_test :test_cancellation_reset, replay: :replay_cancellation_pause do
    queue = Queue.new
    execute_workflow(
      CancellationDetailsWorkflow, true,
      activities: [CancellationDetailsActivity.new(queue)]
    ) do |handle|
      # Wait for activity to start
      activity_id = queue.pop(timeout: 10)
      assert activity_id
      # Send reset, and confirm we get what we expect
      req = Temporalio::Api::WorkflowService::V1::ResetActivityRequest.new(
        namespace: env.client.namespace,
        execution: Temporalio::Api::Common::V1::WorkflowExecution.new(
          workflow_id: handle.id,
          run_id: handle.result_run_id
        ),
        identity: env.client.connection.options.identity,
        id: activity_id
      )
      env.client.workflow_service.reset_activity(req)
      assert_equal 'canceled - paused: false, requested: false, reset: true', handle.result
    end
  end

  history_test :test_activity_summary, replay: :replay_simple do
    data_converter = Temporalio::Converters::DataConverter.default
    execute_workflow(SimpleWorkflow, :remote_with_summary, activities: [SimpleActivity]) do |handle|
      handle.result
      activity_events = handle.fetch_history.events
                              .select { |e| e.event_type == :EVENT_TYPE_ACTIVITY_TASK_SCHEDULED }
      assert_equal 1, activity_events.size
      assert_equal 'remote summary', data_converter.from_payload(activity_events.first.user_metadata.summary)
      assert_nil activity_events.first.user_metadata.details
    end
  end

  history_test :test_local_activity_summary, replay: :replay_simple do
    data_converter = Temporalio::Converters::DataConverter.default
    execute_workflow(SimpleWorkflow, :local_with_summary, activities: [SimpleActivity]) do |handle|
      handle.result
      print handle.fetch_history.events
      activity_events = handle.fetch_history.events.select do |e|
        e.event_type == :EVENT_TYPE_MARKER_RECORDED &&
          e.marker_recorded_event_attributes.marker_name == 'core_local_activity'
      end
      assert_equal 1, activity_events.size
      assert_equal 'local summary', data_converter.from_payload(activity_events.first.user_metadata.summary)
      assert_nil activity_events.first.user_metadata.details
    end
  end

  def self.replay_simple
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [SimpleWorkflow]
    )
  end

  def self.replay_activity_without_result_from_go_sdk
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [GoNoResultActivityWorkflow]
    )
  end

  def self.replay_failure
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [FailureWorkflow]
    )
  end

  def self.replay_cancellation
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [CancellationWorkflow]
    )
  end

  def self.replay_local_backoff
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [LocalBackoffWorkflow]
    )
  end

  def self.replay_cancellation_pause
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [CancellationDetailsWorkflow]
    )
  end

end
