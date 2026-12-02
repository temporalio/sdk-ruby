# frozen_string_literal: true

require 'base64_codec'
require 'in_memory_storage_driver'
require 'recording_payload_cache'
require 'securerandom'
require 'temporalio/client'
require 'temporalio/converters/external_storage'
require 'temporalio/converters/in_memory_payload_cache'
require 'temporalio/error'
require 'temporalio/internal/external_storage_references'
require 'temporalio/testing'
require 'temporalio/worker'
require 'temporalio/workflow'
require 'test'

class WorkerExternalStorageTest < Test
  References = Temporalio::Internal::ExternalStorageReferences

  class StorageActivity < Temporalio::Activity::Definition
    def execute(input)
      "activity got #{input}"
    end
  end

  class StorageWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      activity_result = Temporalio::Workflow.execute_activity(StorageActivity, input, start_to_close_timeout: 10)
      Temporalio::Workflow.wait_condition { @signal_input }
      "#{activity_result} #{@signal_input}"
    end

    workflow_signal
    def finish(input)
      @signal_input = input
    end

    workflow_query
    def echo_query(input)
      "query got #{input}"
    end

    workflow_update
    def echo_update(input)
      "update got #{input}"
    end
  end

  def test_workflow_payloads_are_stored_as_references_in_history
    client = client_with_storage(InMemoryStorageDriver.new)
    execute_workflow(
      StorageWorkflow, 'start-input',
      activities: [StorageActivity],
      memo: { 'memo-key' => 'memo-value' },
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'query got query-input', handle.query(StorageWorkflow.echo_query, 'query-input')
      assert_equal 'update got update-input', handle.execute_update(StorageWorkflow.echo_update, 'update-input')
      handle.signal(StorageWorkflow.finish, 'signal-input')
      assert_equal 'activity got start-input signal-input', handle.result
      assert_equal 'memo-value', handle.describe.memo['memo-key']

      events = handle.fetch_history_events
      attrs = first_attrs(events, :workflow_execution_started_event_attributes)
      assert_reference attrs.input.payloads.first
      assert_reference attrs.memo.fields['memo-key']
      assert_reference first_attrs(events, :activity_task_scheduled_event_attributes).input.payloads.first
      assert_reference first_attrs(events, :activity_task_completed_event_attributes).result.payloads.first
      assert_reference first_attrs(events, :workflow_execution_signaled_event_attributes).input.payloads.first
      assert_reference first_attrs(events, :workflow_execution_update_accepted_event_attributes)
        .accepted_request.input.args.payloads.first
      assert_reference first_attrs(events, :workflow_execution_update_completed_event_attributes)
        .outcome.success.payloads.first
      assert_reference first_attrs(events, :workflow_execution_completed_event_attributes).result.payloads.first
    end
  end

  def test_client_without_storage_cannot_read_stored_result
    execute_workflow(
      StorageWorkflow, 'start-input',
      activities: [StorageActivity],
      client: client_with_storage(InMemoryStorageDriver.new),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      handle.signal(StorageWorkflow.finish, 'signal-input')
      handle.result

      assert_raises(Temporalio::Error::ExternalStorageNotConfiguredError) do
        env.client.workflow_handle(handle.id).result
      end
    end
  end

  def test_codec_encodes_payloads_before_they_are_stored
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver, payload_codec: Base64Codec.new)
    execute_workflow(
      StorageWorkflow, 'start-input',
      activities: [StorageActivity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      handle.signal(StorageWorkflow.finish, 'signal-input')
      assert_equal 'activity got start-input signal-input', handle.result

      # The reference itself is not encoded, but the payload it points at is
      reference = first_attrs(handle.fetch_history_events, :workflow_execution_started_event_attributes)
                  .input.payloads.first
      assert_reference reference
      stored = Temporalio::Api::Common::V1::Payload.decode(
        driver.stored.fetch(References.parse_reference(reference).claim_data['key'])
      )
      assert_equal 'test/base64', stored.metadata['encoding']
    end
  end

  class HeartbeatRetryActivity < Temporalio::Activity::Definition
    # Raw args take a separate decoding path from converted args
    activity_raw_args

    def execute(*raw_args)
      context = Temporalio::Activity::Context.current
      if context.info.attempt == 1
        context.heartbeat('heartbeat-detail')
        raise 'Intentional error'
      end
      input = context.payload_converter.from_payload(raw_args.first.payload)
      "#{input} #{context.info.heartbeat_details.first}"
    end
  end

  class HeartbeatRetryWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      Temporalio::Workflow.execute_activity(
        HeartbeatRetryActivity, input,
        start_to_close_timeout: 10,
        heartbeat_timeout: 5,
        retry_policy: Temporalio::RetryPolicy.new(max_attempts: 2, initial_interval: 0.1)
      )
    end
  end

  def test_activity_reads_stored_raw_args_and_heartbeat_details
    client = client_with_storage(InMemoryStorageDriver.new)
    assert_equal 'activity-input heartbeat-detail', execute_workflow(
      HeartbeatRetryWorkflow, 'activity-input',
      activities: [HeartbeatRetryActivity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  # Fails once: either the first retrieve, or the first store of a payload containing the given text
  class FailOnceStorageDriver < InMemoryStorageDriver
    def initialize(fail_retrieve: false, fail_store_containing: nil)
      super()
      @fail_retrieve = fail_retrieve
      @fail_store_containing = fail_store_containing
    end

    def store(context, payloads)
      text = @fail_store_containing
      if text && payloads.any? { |payload| payload.data.include?(text) }
        @fail_store_containing = nil
        raise 'Intentional store failure'
      end
      super
    end

    def retrieve(context, claims)
      if @fail_retrieve
        @fail_retrieve = false
        raise 'Intentional retrieve failure'
      end
      super
    end
  end

  class EchoWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      "#{input} done"
    end
  end

  class NoInputWorkflow < Temporalio::Workflow::Definition
    def execute
      'no-input result'
    end
  end

  def test_workflow_worker_stores_carry_the_worker_namespace
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    execute_workflow(
      NoInputWorkflow, client:, workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'no-input result', handle.result
    end

    # With no input, every store here is the workflow worker's, not the client's.
    refute_empty driver.store_calls
    assert_equal [client.namespace], driver.store_calls.map { |context, _size| context.namespace }.uniq
  end

  def test_worker_retrieve_failure_fails_the_task_and_is_retried
    assert_storage_failure_retried(FailOnceStorageDriver.new(fail_retrieve: true), 'Intentional retrieve failure')
  end

  def test_worker_store_failure_fails_the_task_and_is_retried
    assert_storage_failure_retried(
      FailOnceStorageDriver.new(fail_store_containing: 'done'), 'Failed encoding completion: Intentional store failure'
    )
  end

  def test_worker_without_storage_fails_the_task_on_a_reference
    execute_workflow(
      EchoWorkflow, 'start-input',
      start_workflow_client: client_with_storage(InMemoryStorageDriver.new)
    ) do |handle|
      assert_eventually do
        failure = handle.fetch_history_events.filter_map(&:workflow_task_failed_event_attributes).first
        refute_nil failure
        assert_includes failure.failure.message, 'TMPRL1105'
      end
    end
  end

  class AsyncCompletionActivity < Temporalio::Activity::Definition
    def initialize
      @task_token = Queue.new
    end

    def execute
      @task_token.push(Temporalio::Activity::Context.current.info.task_token)
      raise Temporalio::Activity::CompleteAsyncError
    end

    def wait_task_token
      @task_token.pop
    end
  end

  class AsyncCompletionWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(AsyncCompletionActivity, start_to_close_timeout: 10)
    end
  end

  def test_async_activity_completion_is_stored
    client = client_with_storage(InMemoryStorageDriver.new)
    activity = AsyncCompletionActivity.new
    execute_workflow(
      AsyncCompletionWorkflow,
      activities: [activity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      client.async_activity_handle(activity.wait_task_token).complete('async-result')

      assert_equal 'async-result', handle.result
      assert_reference first_attrs(handle.fetch_history_events, :activity_task_completed_event_attributes)
        .result.payloads.first
    end
  end

  def test_schedule_arguments_are_stored
    client = client_with_storage(InMemoryStorageDriver.new)
    handle = client.create_schedule(
      "sched-#{SecureRandom.uuid}",
      Temporalio::Client::Schedule.new(
        action: Temporalio::Client::Schedule::Action::StartWorkflow.new(
          EchoWorkflow, 'schedule-input', id: "wf-#{SecureRandom.uuid}", task_queue: "tq-#{SecureRandom.uuid}"
        ),
        spec: Temporalio::Client::Schedule::Spec.new,
        state: Temporalio::Client::Schedule::State.new(paused: true)
      )
    )
    begin
      description = handle.describe
      action = description.schedule.action #: Temporalio::Client::Schedule::Action::StartWorkflow
      assert_equal ['schedule-input'], action.args
      assert_reference description.raw_description.schedule.action.start_workflow.input.payloads.first
    ensure
      handle.delete
    end
  end

  def test_driver_store_failure_surfaces_to_the_client
    client = client_with_storage(FailOnceStorageDriver.new(fail_store_containing: 'start-input'))

    error = assert_raises(RuntimeError) do
      client.start_workflow(EchoWorkflow, 'start-input', id: "wf-#{SecureRandom.uuid}", task_queue: 'unused')
    end
    assert_equal 'Intentional store failure', error.message
  end

  class ChildWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      "child got #{input}"
    end
  end

  class ParentWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      Temporalio::Workflow.execute_child_workflow(ChildWorkflow, input)
    end
  end

  def test_child_workflow_input_and_result_are_stored
    execute_workflow(
      ParentWorkflow, 'child-input',
      more_workflows: [ChildWorkflow],
      client: client_with_storage(InMemoryStorageDriver.new),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'child got child-input', handle.result

      events = handle.fetch_history_events
      assert_reference first_attrs(events, :start_child_workflow_execution_initiated_event_attributes)
        .input.payloads.first
      assert_reference first_attrs(events, :child_workflow_execution_completed_event_attributes)
        .result.payloads.first
    end
  end

  class LocalActivityWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      Temporalio::Workflow.execute_local_activity(StorageActivity, input, start_to_close_timeout: 10)
    end
  end

  def test_local_activity_result_is_stored
    execute_workflow(
      LocalActivityWorkflow, 'local-input',
      activities: [StorageActivity],
      client: client_with_storage(InMemoryStorageDriver.new),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'activity got local-input', handle.result

      # Core records a local activity's result in the marker's details
      marker = first_attrs(handle.fetch_history_events, :marker_recorded_event_attributes)
      assert_reference marker.details['result'].payloads.first
    end
  end

  class FailingActivity < Temporalio::Activity::Definition
    def execute
      raise Temporalio::Error::ApplicationError.new('Activity failed', 'activity-detail', non_retryable: true)
    end
  end

  class ActivityFailureWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(FailingActivity, start_to_close_timeout: 10)
    rescue Temporalio::Error::ActivityError => e
      cause = e.cause #: Temporalio::Error::ApplicationError
      cause.details.first
    end
  end

  def test_activity_failure_details_are_stored
    execute_workflow(
      ActivityFailureWorkflow,
      activities: [FailingActivity],
      client: client_with_storage(InMemoryStorageDriver.new),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'activity-detail', handle.result

      failure = first_attrs(handle.fetch_history_events, :activity_task_failed_event_attributes).failure
      assert_equal 'Activity failed', failure.message
      assert_reference failure.application_failure_info.details.payloads.first
    end
  end

  class FailingWorkflow < Temporalio::Workflow::Definition
    def execute
      raise Temporalio::Error::ApplicationError.new('Workflow failed', 'workflow-detail')
    end
  end

  def test_workflow_failure_details_are_stored
    execute_workflow(
      FailingWorkflow,
      client: client_with_storage(InMemoryStorageDriver.new),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      error = assert_raises(Temporalio::Error::WorkflowFailedError) { handle.result }
      assert_equal ['workflow-detail'], error.cause.details

      failure = first_attrs(handle.fetch_history_events, :workflow_execution_failed_event_attributes).failure
      assert_reference failure.application_failure_info.details.payloads.first
    end
  end

  class NexusWorkflow < Temporalio::Workflow::Definition
    def execute(endpoint)
      client = Temporalio::Workflow.create_nexus_client(endpoint:, service: 'test-service')
      client.execute_operation('echo', 'nexus-input')
    end
  end

  exclude_from_cloud :needs_cloud_adaptation,
                     'Requires Cloud Nexus endpoint setup and a Go worker with Cloud TLS configuration.'
  def test_nexus_operation_input_is_stored
    env.with_kitchen_sink_worker(nexus: true) do |task_queue|
      execute_workflow(
        NexusWorkflow, "nexus-endpoint-#{task_queue}",
        client: client_with_storage(InMemoryStorageDriver.new),
        workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
      ) do |handle|
        # The Go handler worker has no storage, so it rejects the reference it receives and the operation fails
        error = assert_raises(Temporalio::Error::WorkflowFailedError) { handle.result }
        assert_instance_of Temporalio::Error::NexusOperationError, error.cause

        scheduled = first_attrs(handle.fetch_history_events, :nexus_operation_scheduled_event_attributes)
        assert_reference scheduled.input
      end
    end
  end

  class HandlerWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.wait_condition { false }
    end

    workflow_signal
    def notify(input); end

    workflow_update
    def change(input)
      input
    end
  end

  def test_worker_without_storage_fails_the_task_on_a_signal_reference
    execute_workflow(HandlerWorkflow) do |handle|
      client_with_storage(InMemoryStorageDriver.new).workflow_handle(handle.id)
                                                    .signal(HandlerWorkflow.notify, 'signal-input')

      assert_eventually_task_fail(handle:, message_contains: 'TMPRL1105')
    end
  end

  def test_worker_without_storage_fails_the_task_on_an_update_reference
    execute_workflow(HandlerWorkflow) do |handle|
      storage_handle = client_with_storage(InMemoryStorageDriver.new).workflow_handle(handle.id)
      # The update is never accepted, so wait for it in the background until the workflow is terminated
      run_in_background do
        storage_handle.execute_update(HandlerWorkflow.change, 'update-input')
      rescue Temporalio::Error
        nil
      end

      assert_eventually_task_fail(handle:, message_contains: 'TMPRL1105')
      handle.terminate
    end
  end

  def test_client_and_its_options_share_the_data_converter_without_a_cache
    data_converter = storage_data_converter(InMemoryStorageDriver.new)
    client = Temporalio::Client.new(**env.client.options.with(data_converter:).to_h)

    assert_nil client.options.payload_cache
    assert_same data_converter, client.data_converter
    assert_same client.options.data_converter, client.data_converter
  end

  def test_client_and_its_options_share_the_cache_bound_data_converter
    cache = RecordingPayloadCache.new
    client = client_with_cache(InMemoryStorageDriver.new, cache)

    assert_same cache, client.options.payload_cache
    assert_same client.options.data_converter, client.data_converter
    client.data_converter.to_payload('value')
    assert_equal 1, cache.stored_keys.size

    copy = Temporalio::Client.new(**client.options.to_h)
    assert_same cache, copy.options.payload_cache
    assert_same copy.options.data_converter, copy.data_converter
    copy.data_converter.to_payload('value')
    assert_equal 2, cache.stored_keys.size
  end

  def test_client_rejects_a_payload_cache_that_is_not_a_cache_or_nil
    block = proc do
      [false, Object.new].each do |payload_cache|
        err = assert_raises(ArgumentError) do
          Temporalio::Client.new(**env.client.options.with(payload_cache:).to_h)
        end
        assert_includes err.message, 'payload_cache'
      end
    end
    if defined?(SigApplicator)
      SigApplicator.suppress_errors { block.call }
    else
      block.call
    end
  end

  def test_testing_environment_honors_an_explicit_cache
    cache = RecordingPayloadCache.new
    test_env = Temporalio::Testing::WorkflowEnvironment.new(client_with_cache(InMemoryStorageDriver.new, cache))

    test_env.client.data_converter.to_payload('value')

    assert_equal 1, cache.stored_keys.size
  end

  def test_worker_records_cache_hits_for_workflow_tasks
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    client = client_with_cache(
      InMemoryStorageDriver.new, Temporalio::Converters::InMemoryPayloadCache.new, runtime: buffer_runtime(buffer)
    )
    task_queue = "tq-#{SecureRandom.uuid}"

    assert_equal 'start-input done', execute_workflow(
      EchoWorkflow, 'start-input',
      client:, task_queue:, workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )

    updates = buffer.retrieve_updates
    assert_cache_metric(updates, 'temporal_payload_cache_lookup_hit', client:, task_queue:, value: 1)
    hit_bytes = assert_cache_metric(updates, 'temporal_payload_cache_lookup_hit_bytes', client:, task_queue:)
    assert_equal 'By', hit_bytes.first&.metric&.unit
  end

  class ActivityEchoWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      Temporalio::Workflow.execute_activity(StorageActivity, input, start_to_close_timeout: 10)
    end
  end

  def test_worker_records_cache_hits_for_activity_tasks
    driver = InMemoryStorageDriver.new
    cache = Temporalio::Converters::InMemoryPayloadCache.new
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    workflow_client = client_with_cache(driver, cache)
    activity_client = client_with_cache(driver, cache, runtime: buffer_runtime(buffer))
    task_queue = "tq-#{SecureRandom.uuid}"
    workflow_worker = Temporalio::Worker.new(
      client: workflow_client, task_queue:, workflows: [ActivityEchoWorkflow],
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
    activity_worker = Temporalio::Worker.new(client: activity_client, task_queue:, activities: [StorageActivity])

    result = Temporalio::Worker.run_all(workflow_worker, activity_worker) do
      workflow_client.execute_workflow(
        ActivityEchoWorkflow, 'activity-input', id: "wf-#{SecureRandom.uuid}", task_queue:
      )
    end

    assert_equal 'activity got activity-input', result
    assert_cache_metric(
      buffer.retrieve_updates, 'temporal_payload_cache_lookup_hit', client: activity_client, task_queue:, value: 1
    )
  end

  def test_worker_cache_metrics_use_the_runtime_metric_prefix
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    client = client_with_cache(
      InMemoryStorageDriver.new, Temporalio::Converters::InMemoryPayloadCache.new,
      runtime: buffer_runtime(buffer, metric_prefix: 'custom_')
    )
    task_queue = "tq-#{SecureRandom.uuid}"

    execute_workflow(
      EchoWorkflow, 'start-input',
      client:, task_queue:, workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )

    names = buffer.retrieve_updates.map { |update| update.metric.name }.select { |name| name.include?('payload_cache') }
    assert_equal %w[custom_payload_cache_lookup_hit custom_payload_cache_lookup_hit_bytes], names.uniq.sort
  end

  def test_worker_records_declined_cache_writes
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    client = client_with_cache(
      InMemoryStorageDriver.new, Temporalio::Converters::InMemoryPayloadCache.new(max_entries: 0),
      runtime: buffer_runtime(buffer)
    )
    task_queue = "tq-#{SecureRandom.uuid}"

    assert_equal 'start-input done', execute_workflow(
      EchoWorkflow, 'start-input',
      client:, task_queue:, workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )

    updates = assert_cache_metric(buffer.retrieve_updates, 'temporal_payload_cache_rejection', client:, task_queue:)
    assert_equal(['declined'], updates.map { |update| update.attributes['reason'] }.uniq)
  end

  def test_failing_cache_records_errors_without_failing_the_workflow
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    client = client_with_cache(
      InMemoryStorageDriver.new,
      RecordingPayloadCache.new(get_error: RuntimeError.new('get failed'), set_error: RuntimeError.new('set failed')),
      runtime: buffer_runtime(buffer)
    )
    task_queue = "tq-#{SecureRandom.uuid}"

    assert_equal 'start-input done', execute_workflow(
      EchoWorkflow, 'start-input',
      client:, task_queue:, workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )

    updates = buffer.retrieve_updates
    rejections = assert_cache_metric(updates, 'temporal_payload_cache_rejection', client:, task_queue:)
    assert_equal(['error'], rejections.map { |update| update.attributes['reason'] }.uniq)
    assert_empty(updates.select { |update| update.metric.name == 'temporal_payload_cache_lookup_hit' })
  end

  def test_client_calls_record_cache_hits_tagged_with_the_namespace
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    client = client_with_cache(
      InMemoryStorageDriver.new, Temporalio::Converters::InMemoryPayloadCache.new, runtime: buffer_runtime(buffer)
    )

    stored = client.data_converter.to_payloads(%w[a b])
    assert_equal %w[a b], client.data_converter.from_payloads(stored)

    updates = buffer.retrieve_updates
    assert_cache_metric(updates, 'temporal_payload_cache_lookup_hit', client:, task_queue: nil, value: 2)
    hit_bytes = assert_cache_metric(updates, 'temporal_payload_cache_lookup_hit_bytes', client:, task_queue: nil)
    assert_equal 'By', hit_bytes.first&.metric&.unit
  end

  def test_client_calls_record_declined_cache_writes
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    client = client_with_cache(
      InMemoryStorageDriver.new, Temporalio::Converters::InMemoryPayloadCache.new(max_entries: 0),
      runtime: buffer_runtime(buffer)
    )

    client.data_converter.to_payload('value')

    updates = assert_cache_metric(
      buffer.retrieve_updates, 'temporal_payload_cache_rejection', client:, task_queue: nil, value: 1
    )
    assert_equal(['declined'], updates.map { |update| update.attributes['reason'] })
  end

  def test_client_cache_metrics_use_the_runtime_metric_prefix
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    client = client_with_cache(
      InMemoryStorageDriver.new, Temporalio::Converters::InMemoryPayloadCache.new,
      runtime: buffer_runtime(buffer, metric_prefix: 'custom_')
    )

    client.data_converter.from_payload(client.data_converter.to_payload('value'))

    names = buffer.retrieve_updates.map { |update| update.metric.name }.select { |name| name.include?('payload_cache') }
    assert_equal %w[custom_payload_cache_lookup_hit custom_payload_cache_lookup_hit_bytes], names.uniq.sort
  end

  def test_copied_client_counts_each_cache_hit_once
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    client = client_with_cache(
      InMemoryStorageDriver.new, Temporalio::Converters::InMemoryPayloadCache.new, runtime: buffer_runtime(buffer)
    )
    copy = Temporalio::Client.new(**client.options.to_h)

    copy.data_converter.from_payload(copy.data_converter.to_payload('value'))

    assert_cache_metric(
      buffer.retrieve_updates, 'temporal_payload_cache_lookup_hit', client: copy, task_queue: nil, value: 1
    )
  end

  class ActivityClientCacheActivity < Temporalio::Activity::Definition
    def execute(input)
      data_converter = Temporalio::Activity::Context.current.client.data_converter
      data_converter.from_payload(data_converter.to_payload("activity got #{input}"))
    end
  end

  class ActivityClientCacheWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      Temporalio::Workflow.execute_activity(ActivityClientCacheActivity, input, start_to_close_timeout: 10)
    end
  end

  def test_activity_client_calls_record_cache_hits_tagged_with_the_namespace
    driver = InMemoryStorageDriver.new
    cache = Temporalio::Converters::InMemoryPayloadCache.new
    buffer = Temporalio::Runtime::MetricBuffer.new(10_000)
    starter_client = client_with_cache(driver, cache)
    worker_client = client_with_cache(driver, cache, runtime: buffer_runtime(buffer))
    task_queue = "tq-#{SecureRandom.uuid}"
    worker = Temporalio::Worker.new(
      client: worker_client, task_queue:,
      workflows: [ActivityClientCacheWorkflow], activities: [ActivityClientCacheActivity],
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )

    result = worker.run do
      starter_client.execute_workflow(
        ActivityClientCacheWorkflow, 'activity-input', id: "wf-#{SecureRandom.uuid}", task_queue:
      )
    end

    assert_equal 'activity got activity-input', result
    updates = buffer.retrieve_updates
    assert_cache_metric(updates, 'temporal_payload_cache_lookup_hit', client: worker_client, task_queue: nil, value: 1)
    assert_cache_metric(updates, 'temporal_payload_cache_lookup_hit', client: worker_client, task_queue:)
  end

  def test_replayer_does_not_use_the_cache
    driver = InMemoryStorageDriver.new
    cache = RecordingPayloadCache.new
    client = client_with_cache(driver, cache)
    history = execute_workflow(
      EchoWorkflow, 'start-input',
      client:, workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      handle.result
      handle.fetch_history
    end
    lookups_before = cache.looked_up_keys.size
    retrieves_before = driver.retrieve_calls.size

    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [EchoWorkflow],
      data_converter: client.data_converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ).replay_workflow(history)

    assert_equal lookups_before, cache.looked_up_keys.size
    assert_operator driver.retrieve_calls.size, :>, retrieves_before
  end

  private

  def storage_data_converter(driver)
    Temporalio::Converters::DataConverter.new(
      external_storage: Temporalio::Converters::ExternalStorage.new(drivers: [driver], payload_size_threshold: 0)
    )
  end

  def client_with_cache(driver, payload_cache, runtime: nil)
    options = env.client.options.with(data_converter: storage_data_converter(driver), payload_cache:)
    if runtime
      connection_options = env.client.connection.options.with(runtime:)
      options = options.with(connection: Temporalio::Client::Connection.new(**connection_options.to_h))
    end
    Temporalio::Client.new(**options.to_h)
  end

  def buffer_runtime(buffer, metric_prefix: nil)
    Temporalio::Runtime.new(
      telemetry: Temporalio::Runtime::TelemetryOptions.new(
        metrics: Temporalio::Runtime::MetricsOptions.new(buffer:, metric_prefix:)
      )
    )
  end

  def assert_cache_metric(updates, name, client:, task_queue:, value: nil)
    matching = updates.select do |update|
      update.metric.name == name && update.attributes['task_queue'] == task_queue
    end
    refute_empty matching, "No #{name} metric recorded"
    matching.each { |update| assert_equal client.namespace, update.attributes['namespace'] }
    assert_equal value, matching.sum(&:value) if value
    matching
  end

  def assert_storage_failure_retried(driver, failure_message)
    execute_workflow(
      EchoWorkflow, 'start-input',
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'start-input done', handle.result
      failure = first_attrs(handle.fetch_history_events, :workflow_task_failed_event_attributes).failure
      assert_equal failure_message, failure.message
    end
  end

  def client_with_storage(driver, payload_codec: nil)
    data_converter = Temporalio::Converters::DataConverter.new(
      payload_codec:,
      external_storage: Temporalio::Converters::ExternalStorage.new(drivers: [driver], payload_size_threshold: 0)
    )
    Temporalio::Client.new(**env.client.options.with(data_converter:).to_h) # steep:ignore InsufficientKeywordArguments
  end

  def first_attrs(events, attrs_method)
    events.filter_map { |event| event.public_send(attrs_method) }.first || flunk("No event with #{attrs_method}")
  end

  def assert_reference(payload)
    assert References.reference?(payload), "Expected a reference, got metadata #{payload.metadata.to_h}"
  end
end
