# frozen_string_literal: true

require 'base64'
require 'base64_codec'
require 'in_memory_storage_driver'
require 'one_shot_barrier'
require 'recording_payload_cache'
require 'securerandom'
require 'temporalio/client'
require 'temporalio/converters/external_storage'
require 'temporalio/converters/external_storage_concurrency'
require 'temporalio/converters/in_memory_payload_cache'
require 'temporalio/converters/storage_driver_activity_info'
require 'temporalio/converters/storage_driver_nexus_info'
require 'temporalio/converters/storage_driver_workflow_info'
require 'temporalio/error'
require 'temporalio/internal/external_storage_references'
require 'temporalio/internal/external_storage_runner'
require 'temporalio/internal/worker/activity_worker'
require 'temporalio/testing'
require 'temporalio/worker'
require 'temporalio/worker/workflow_replayer'
require 'temporalio/workflow'
require 'test'

class WorkerExternalStorageTest < Test
  References = Temporalio::Internal::ExternalStorageReferences
  WorkflowTarget = Temporalio::Converters::StorageDriverWorkflowInfo
  ActivityTarget = Temporalio::Converters::StorageDriverActivityInfo
  NexusTarget = Temporalio::Converters::StorageDriverNexusInfo
  NexusContext = Temporalio::Api::Nexus::V1::PropagatedSerializationContext
  GATED_TEXT = 'gated-'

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

  def self.replay_workflow_payloads_are_stored_as_references_in_history
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [StorageWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  history_test :test_workflow_payloads_are_stored_as_references_in_history,
               replay: :replay_workflow_payloads_are_stored_as_references_in_history do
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

  def self.replay_codec_encodes_payloads_before_they_are_stored
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: Base64Codec.new,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [StorageWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_worker_reads_encoded_reference
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: Base64Codec.new,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [EchoWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_async_activity_completion_is_stored
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [AsyncCompletionWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_child_workflow_input_and_result_are_stored
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ParentWorkflow, ChildWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_workflow_failure_details_are_stored
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [FailingWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_workflow_result_is_stored_for_the_workflow
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [EchoWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_child_input_is_stored_for_the_child_and_its_result_for_the_parent
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [TargetParentWorkflow, ChildWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_child_signal_is_stored_for_the_child
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [SignalChildWorkflow, HandlerWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_client_workflow_payloads_are_stored_for_the_workflow
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ClientTargetWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_activity_reads_stored_raw_args_and_heartbeat_details
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [HeartbeatRetryWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_async_activity_cancellation_by_id_is_stored_for_the_workflow
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [AsyncCancellationWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_local_activity_result_is_stored
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [LocalActivityWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_nexus_operation_input_is_stored_for_the_operation
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [NexusWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_workflow_activity_payloads_are_stored_for_the_workflow
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ScheduleActivityWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_external_signal_is_stored_for_the_signaled_workflow
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [HandlerWorkflow, SignalExternalWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_result_of_a_child_that_continued_as_new_is_stored_for_the_child
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ContinuingChildParentWorkflow, ContinuingChildWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_workflow_worker_stores_carry_the_worker_namespace
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [NoInputWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_activity_failure_details_are_stored
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ActivityFailureWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def self.replay_continue_as_new_input_is_stored_for_the_next_run
    converter = Temporalio::Converters::DataConverter.new(
      payload_codec: nil,
      external_storage: Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
      )
    )
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [ContinueAsNewWorkflow, EchoWorkflow],
      namespace: 'default',
      data_converter: converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
  end

  def test_workflow_payloads_are_stored_as_encoded_references
    client = client_with_storage(InMemoryStorageDriver.new, payload_codec: Base64Codec.new)
    execute_workflow(
      StorageWorkflow, 'start-input',
      activities: [StorageActivity],
      memo: { 'memo-key' => 'memo-value' },
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'update got update-input', handle.execute_update(StorageWorkflow.echo_update, 'update-input')
      handle.signal(StorageWorkflow.finish, 'signal-input')
      assert_equal 'activity got start-input signal-input', handle.result
      assert_equal 'memo-value', handle.describe.memo['memo-key']

      events = handle.fetch_history_events
      attrs = first_attrs(events, :workflow_execution_started_event_attributes)
      assert_encoded_reference attrs.input.payloads.first
      assert_encoded_reference attrs.memo.fields['memo-key']
      assert_encoded_reference first_attrs(events, :activity_task_scheduled_event_attributes).input.payloads.first
      assert_encoded_reference first_attrs(events, :activity_task_completed_event_attributes).result.payloads.first
      assert_encoded_reference first_attrs(events, :workflow_execution_signaled_event_attributes).input.payloads.first
      assert_encoded_reference first_attrs(events, :workflow_execution_update_accepted_event_attributes)
        .accepted_request.input.args.payloads.first
      assert_encoded_reference first_attrs(events, :workflow_execution_update_completed_event_attributes)
        .outcome.success.payloads.first
      assert_encoded_reference first_attrs(events, :workflow_execution_completed_event_attributes)
        .result.payloads.first
    end
  end

  # Counts the references it is handed, so a test can check that plain references never reach it
  class ReferenceCountingCodec < Temporalio::Converters::PayloadCodec
    def initialize
      super
      @codec = Base64Codec.new
      @mutex = Mutex.new
      @references_seen = 0
    end

    def references_seen
      @mutex.synchronize { @references_seen }
    end

    def encode(payloads)
      count_references(payloads)
      @codec.encode(payloads)
    end

    def decode(payloads)
      count_references(payloads)
      @codec.decode(payloads)
    end

    private

    def count_references(payloads)
      count = payloads.count { |p| References.reference?(p) || References.marked_reference?(p) }
      @mutex.synchronize { @references_seen += count }
    end
  end

  # Histories written before references were encoded hold plain references, and must stay readable
  def test_plain_references_are_resolved
    codec = ReferenceCountingCodec.new
    client = client_with_storage(InMemoryStorageDriver.new, payload_codec: codec, plain_references: true)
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
      assert_plain_reference attrs.input.payloads.first
      assert_plain_reference attrs.memo.fields['memo-key']
      assert_plain_reference first_attrs(events, :activity_task_scheduled_event_attributes).input.payloads.first
      assert_plain_reference first_attrs(events, :activity_task_completed_event_attributes).result.payloads.first
      assert_plain_reference first_attrs(events, :workflow_execution_signaled_event_attributes).input.payloads.first
      assert_plain_reference first_attrs(events, :workflow_execution_update_accepted_event_attributes)
        .accepted_request.input.args.payloads.first
      assert_plain_reference first_attrs(events, :workflow_execution_update_completed_event_attributes)
        .outcome.success.payloads.first
      assert_plain_reference first_attrs(events, :workflow_execution_completed_event_attributes)
        .result.payloads.first

      Temporalio::Worker::WorkflowReplayer.new(
        workflows: [StorageWorkflow], data_converter: client.data_converter,
        workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
      ).replay_workflow(handle.fetch_history)
      assert_equal 0, codec.references_seen
    end
  end

  history_test :test_client_without_storage_cannot_read_stored_result,
               replay: :replay_workflow_payloads_are_stored_as_references_in_history do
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

  history_test :test_codec_encodes_payloads_before_they_are_stored,
               replay: :replay_codec_encodes_payloads_before_they_are_stored do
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

      history_reference = first_attrs(handle.fetch_history_events, :workflow_execution_started_event_attributes)
                          .input.payloads.first
      assert_encoded_reference history_reference
      reference = Base64Codec.new.decode([history_reference]).first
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

  history_test :test_activity_reads_stored_raw_args_and_heartbeat_details,
               replay: :replay_activity_reads_stored_raw_args_and_heartbeat_details do
    driver = InMemoryStorageDriver.new
    execute_workflow(
      HeartbeatRetryWorkflow, 'activity-input',
      activities: [HeartbeatRetryActivity],
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'activity-input heartbeat-detail', handle.result
      assert_equal [workflow_target(handle)], targets_of(driver, 'heartbeat-detail')
    end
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

  history_test :test_workflow_worker_stores_carry_the_worker_namespace,
               replay: :replay_workflow_worker_stores_carry_the_worker_namespace do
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
    assert_storage_failure_retried(
      FailOnceStorageDriver.new(fail_retrieve: true),
      "External storage driver 'mem' failed to retrieve payloads: Intentional retrieve failure"
    )
  end

  def test_worker_store_failure_fails_the_task_and_is_retried
    assert_storage_failure_retried(
      FailOnceStorageDriver.new(fail_store_containing: 'done'),
      "Failed encoding completion: External storage driver 'mem' failed to store payloads: Intentional store failure"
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
        assert_equal :WORKFLOW_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE, failure.cause
      end
    end
  end

  history_test :test_worker_reads_encoded_reference, replay: :replay_worker_reads_encoded_reference do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver, payload_codec: Base64Codec.new)
    # Written as another SDK would, so reading does not depend on how this SDK writes references
    execute_workflow(
      EchoWorkflow, Temporalio::Converters::RawValue.new(encoded_reference(driver, 'start-input')),
      client:,
      start_workflow_client: env.client,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'start-input done', client.workflow_handle(handle.id).result
    end
  end

  def test_worker_without_the_writing_codec_fails_the_task_on_an_encoded_reference
    driver = InMemoryStorageDriver.new
    execute_workflow(
      EchoWorkflow, Temporalio::Converters::RawValue.new(encoded_reference(driver, 'start-input')),
      client: client_with_storage(driver),
      start_workflow_client: env.client,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_eventually do
        failure = handle.fetch_history_events.filter_map(&:workflow_task_failed_event_attributes).first
        refute_nil failure
        assert_includes failure.failure.message, 'TMPRL1106'
        assert_equal :WORKFLOW_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE, failure.cause
      end
    end
  end

  def test_worker_without_storage_or_codec_fails_the_task_on_an_encoded_reference
    execute_workflow(
      EchoWorkflow, Temporalio::Converters::RawValue.new(encoded_reference(InMemoryStorageDriver.new, 'start-input'))
    ) do |handle|
      assert_eventually_task_fail(handle:, message_contains: 'TMPRL1105')
    end
  end

  def test_activity_reads_encoded_reference_input
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver, payload_codec: Base64Codec.new)
    worker = Temporalio::Worker.new(
      client:, task_queue: "tq-#{SecureRandom.uuid}", activities: [HeartbeatRetryActivity]
    )
    worker.run do
      # Started with a plain client so the raw input reaches history as another SDK would write it
      handle = env.client.start_activity(
        HeartbeatRetryActivity, Temporalio::Converters::RawValue.new(encoded_reference(driver, 'activity-input')),
        id: "act-#{SecureRandom.uuid}", task_queue: worker.task_queue, start_to_close_timeout: 10,
        retry_policy: Temporalio::RetryPolicy.new(max_attempts: 2, initial_interval: 0.1)
      )
      assert_equal 'activity-input heartbeat-detail', client.activity_handle(handle.id).result
    end
  end

  # Heartbeats through a client without codec or storage, so the details reach the server as written
  class EncodedHeartbeatActivity < Temporalio::Activity::Definition
    def initialize(plain_client, encoded_detail)
      @plain_client = plain_client
      @encoded_detail = encoded_detail
    end

    def execute
      info = Temporalio::Activity::Context.current.info
      if info.attempt == 1
        @plain_client.async_activity_handle(info.task_token)
                     .heartbeat(Temporalio::Converters::RawValue.new(@encoded_detail))
        raise 'Intentional error'
      end
      info.heartbeat_details.first
    end
  end

  def test_activity_reads_encoded_reference_heartbeat_details
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver, payload_codec: Base64Codec.new)
    activity = EncodedHeartbeatActivity.new(env.client, encoded_reference(driver, 'heartbeat-detail'))
    worker = Temporalio::Worker.new(client:, task_queue: "tq-#{SecureRandom.uuid}", activities: [activity])
    worker.run do
      handle = client.start_activity(
        EncodedHeartbeatActivity,
        id: "act-#{SecureRandom.uuid}", task_queue: worker.task_queue, start_to_close_timeout: 10,
        retry_policy: Temporalio::RetryPolicy.new(max_attempts: 2, initial_interval: 0.1)
      )
      assert_equal 'heartbeat-detail', handle.result
    end
  end

  class AsyncCompletionActivity < Temporalio::Activity::Definition
    def initialize
      @info = Queue.new
    end

    def execute
      @info.push(Temporalio::Activity::Context.current.info)
      raise Temporalio::Activity::CompleteAsyncError
    end

    def wait_info
      @info.pop
    end
  end

  class AsyncCompletionWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(AsyncCompletionActivity, start_to_close_timeout: 10)
    end
  end

  class AsyncCancellationWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(
        AsyncCompletionActivity,
        start_to_close_timeout: 10,
        cancellation_type: Temporalio::Workflow::ActivityCancellationType::WAIT_CANCELLATION_COMPLETED
      )
    end
  end

  history_test :test_async_activity_completion_is_stored, replay: :replay_async_activity_completion_is_stored do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    activity = AsyncCompletionActivity.new
    execute_workflow(
      AsyncCompletionWorkflow,
      activities: [activity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      client.async_activity_handle(activity.wait_info.task_token).complete('async-result')

      assert_equal 'async-result', handle.result
      assert_reference first_attrs(handle.fetch_history_events, :activity_task_completed_event_attributes)
        .result.payloads.first
      assert_equal [nil, workflow_target(handle)], targets_of(driver, 'async-result')
      assert_equal [client.namespace, client.namespace],
                   driver.namespaces_of_payloads_with_data('async-result'.to_json)
    end
  end

  history_test :test_async_activity_completion_by_id_is_stored_for_the_workflow,
               replay: :replay_async_activity_completion_is_stored do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    activity = AsyncCompletionActivity.new
    execute_workflow(
      AsyncCompletionWorkflow,
      activities: [activity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      activity_handle = async_activity_handle_by_id(client, handle, activity.wait_info)
      activity_handle.heartbeat('async-by-id-heartbeat')
      activity_handle.complete('async-by-id-result')

      assert_equal 'async-by-id-result', handle.result
      workflow_run_target = WorkflowTarget.new(namespace: client.namespace, id: handle.id, run_id: handle.result_run_id)
      assert_equal [workflow_run_target], targets_of(driver, 'async-by-id-heartbeat')
      assert_equal [workflow_run_target, workflow_target(handle)], targets_of(driver, 'async-by-id-result')
    end
  end

  history_test :test_async_activity_failure_by_id_is_stored_for_the_workflow,
               replay: :replay_async_activity_completion_is_stored do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    activity = AsyncCompletionActivity.new
    execute_workflow(
      AsyncCompletionWorkflow,
      activities: [activity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      async_activity_handle_by_id(client, handle, activity.wait_info).fail(
        Temporalio::Error::ApplicationError.new('async failure', 'async-by-id-failure-detail', non_retryable: true),
        last_heartbeat_details: ['async-by-id-last-heartbeat']
      )

      assert_raises(Temporalio::Error::WorkflowFailedError) { handle.result }
      workflow_run_target = WorkflowTarget.new(namespace: client.namespace, id: handle.id, run_id: handle.result_run_id)
      assert_equal [workflow_run_target, workflow_target(handle)], targets_of(driver, 'async-by-id-failure-detail')
      assert_equal [workflow_run_target], targets_of(driver, 'async-by-id-last-heartbeat')
    end
  end

  history_test :test_async_activity_cancellation_by_id_is_stored_for_the_workflow,
               replay: :replay_async_activity_cancellation_by_id_is_stored_for_the_workflow do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    activity = AsyncCompletionActivity.new
    execute_workflow(
      AsyncCancellationWorkflow,
      activities: [activity],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      activity_handle = async_activity_handle_by_id(client, handle, activity.wait_info)
      handle.cancel
      wait_until_cancellation_requested(activity_handle)
      activity_handle.report_cancellation('async-by-id-cancellation')

      assert_raises(Temporalio::Error::WorkflowFailedError) { handle.result }
      workflow_run_target = WorkflowTarget.new(namespace: client.namespace, id: handle.id, run_id: handle.result_run_id)
      assert_equal [workflow_run_target], targets_of(driver, 'async-by-id-cancellation')
    end
  end

  def test_standalone_async_activity_is_stored_for_the_activity
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    activity = AsyncCompletionActivity.new
    worker = Temporalio::Worker.new(client:, task_queue: "tq-#{SecureRandom.uuid}", activities: [activity])
    worker.run do
      handle = client.start_activity(
        AsyncCompletionActivity, id: "act-#{SecureRandom.uuid}", task_queue: worker.task_queue,
                                 start_to_close_timeout: 10
      )
      activity.wait_info
      activity_handle = client.async_activity_handle(
        Temporalio::Client::ActivityIDReference.for_standalone(activity_id: handle.id, activity_run_id: handle.run_id)
      )
      activity_handle.heartbeat('standalone-async-heartbeat')
      activity_handle.complete('standalone-async-result')

      assert_equal 'standalone-async-result', handle.result
      activity_run_target = ActivityTarget.new(namespace: client.namespace, id: handle.id, run_id: handle.run_id)
      assert_equal [activity_run_target], targets_of(driver, 'standalone-async-heartbeat')
      assert_equal [activity_run_target], targets_of(driver, 'standalone-async-result')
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

    error = assert_raises(Temporalio::Error::ExternalStorageError) do
      client.start_workflow(EchoWorkflow, 'start-input', id: "wf-#{SecureRandom.uuid}", task_queue: 'unused')
    end
    assert_equal 'Intentional store failure', error.cause&.message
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

  history_test :test_child_workflow_input_and_result_are_stored,
               replay: :replay_child_workflow_input_and_result_are_stored do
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

  history_test :test_local_activity_result_is_stored, replay: :replay_local_activity_result_is_stored do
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

  history_test :test_activity_failure_details_are_stored, replay: :replay_activity_failure_details_are_stored do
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

  def test_activity_result_store_failure_fails_with_storage_cause_and_is_retried
    driver = FailOnceStorageDriver.new(fail_store_containing: 'activity got')
    result, completions = execute_workflow_capturing_activity_completions(
      ScheduleActivityWorkflow, activities: [StorageActivity], driver:
    )

    assert_equal 'activity got scheduled-input', result
    failed_result = first_failed_result(completions)
    assert_equal :ACTIVITY_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE, failed_result.cause
    assert_equal "External storage driver 'mem' failed to store payloads: Intentional store failure",
                 failed_result.failure.message
  end

  def test_activity_failure_store_failure_is_reported_without_storing
    driver = FailOnceStorageDriver.new(fail_store_containing: 'activity-detail')
    result, completions = execute_workflow_capturing_activity_completions(
      ActivityFailureWorkflow, activities: [FailingActivity], driver:
    )

    assert_equal 'activity-detail', result
    failed_result = first_failed_result(completions)
    assert_equal :ACTIVITY_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE, failed_result.cause
    activity_failure = failed_result.failure.cause&.cause or flunk('No activity failure in the cause chain')
    assert_equal 'Activity failed', activity_failure.message
    refute References.reference?(activity_failure.application_failure_info.details.payloads.first)
  end

  class HeartbeatStoreFailureActivity < Temporalio::Activity::Definition
    def execute
      Temporalio::Activity::Context.current.heartbeat('failing-heartbeat')
      raise 'Heartbeat did not raise'
    end
  end

  class HeartbeatStoreFailureWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(
        HeartbeatStoreFailureActivity,
        start_to_close_timeout: 5, retry_policy: Temporalio::RetryPolicy.new(max_attempts: 1)
      )
    rescue Temporalio::Error::ActivityError => e
      e.cause&.message
    end
  end

  def test_heartbeat_store_failure_raises_from_heartbeat_and_fails_with_storage_cause
    driver = FailOnceStorageDriver.new(fail_store_containing: 'failing-heartbeat')
    result, completions = execute_workflow_capturing_activity_completions(
      HeartbeatStoreFailureWorkflow, activities: [HeartbeatStoreFailureActivity], driver:
    )

    message = "External storage driver 'mem' failed to store payloads: Intentional store failure"
    assert_equal message, result
    failed_result = first_failed_result(completions)
    assert_equal :ACTIVITY_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE, failed_result.cause
    assert_equal message, failed_result.failure.message
  end

  def test_activity_input_retrieve_failure_fails_with_storage_cause_and_is_retried
    driver = FailOnceStorageDriver.new(fail_retrieve: true)
    result, completions = execute_workflow_capturing_activity_completions(
      ScheduleActivityWorkflow, activities: [StorageActivity], driver:
    )

    assert_equal 'activity got scheduled-input', result
    failed_result = first_failed_result(completions)
    assert_equal :ACTIVITY_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE, failed_result.cause
    assert_equal "External storage driver 'mem' failed to retrieve payloads: Intentional retrieve failure",
                 failed_result.failure.message
  end

  class CancelOnSignalWorkflow < Temporalio::Workflow::Definition
    def execute(activity)
      cancellation, cancel_proc = Temporalio::Cancellation.new
      Temporalio::Workflow::Future.new do
        Temporalio::Workflow.wait_condition { @cancel }
        cancel_proc.call
      end
      Temporalio::Workflow.execute_activity(
        activity,
        start_to_close_timeout: 10, heartbeat_timeout: 1, cancellation:,
        cancellation_type: Temporalio::Workflow::ActivityCancellationType::WAIT_CANCELLATION_COMPLETED,
        retry_policy: Temporalio::RetryPolicy.new(max_attempts: 1)
      )
    rescue Temporalio::Error::ActivityError => e
      e.cause.is_a?(Temporalio::Error::CanceledError) ? 'canceled' : e.cause&.message
    end

    workflow_signal
    def cancel
      @cancel = true
    end
  end

  class BlockOnceStorageDriver < InMemoryStorageDriver
    attr_reader :blocked

    def initialize(block_store_containing:)
      super()
      @block_store_containing = block_store_containing
      @blocked = Queue.new
    end

    def store(context, payloads)
      block_text = @block_store_containing
      if block_text && payloads.any? { |payload| payload.data.include?(block_text) }
        @block_store_containing = nil
        @blocked << true
        sleep(5)
      end
      super
    end
  end

  class HeartbeatStoreBlockedActivity < Temporalio::Activity::Definition
    def execute
      context = Temporalio::Activity::Context.current
      heartbeater = Thread.new do
        loop do
          context.heartbeat('background-heartbeat')
          sleep(0.1)
        end
      end
      begin
        context.heartbeat('blocked-heartbeat')
        raise 'Activity was not canceled'
      ensure
        heartbeater.kill
      end
    end
  end

  def test_cancel_while_storing_a_heartbeat_is_reported_as_canceled
    driver = BlockOnceStorageDriver.new(block_store_containing: 'blocked-heartbeat')
    result, completions = execute_workflow_capturing_activity_completions(
      CancelOnSignalWorkflow, 'HeartbeatStoreBlockedActivity',
      activities: [HeartbeatStoreBlockedActivity], driver:
    ) do |handle|
      driver.blocked.pop(timeout: 10) or flunk('Heartbeat store never started')
      handle.signal(CancelOnSignalWorkflow.cancel)
    end

    assert_equal 'canceled', result
    refute completions.any? { |completion| completion.result.failed }, 'Expected no failed completion'
    canceled_result = first_canceled_result(completions)
    assert_equal 'Activity canceled', canceled_result.failure.message
  end

  class FailingWorkflow < Temporalio::Workflow::Definition
    def execute
      raise Temporalio::Error::ApplicationError.new('Workflow failed', 'workflow-detail')
    end
  end

  history_test :test_workflow_failure_details_are_stored, replay: :replay_workflow_failure_details_are_stored do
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
      client.execute_operation(
        'echo', 'nexus-input',
        summary: 'nexus-summary',
        event_groups: [Temporalio::Workflow.create_event_group('nexus', label: 'nexus-label')]
      )
    end
  end

  exclude_from_cloud :needs_cloud_adaptation,
                     'Requires Cloud Nexus endpoint setup and a Go worker with Cloud TLS configuration.'

  history_test :test_nexus_operation_input_is_stored_for_the_operation,
               replay: :replay_nexus_operation_input_is_stored_for_the_operation do
    driver = InMemoryStorageDriver.new
    env.with_kitchen_sink_worker(nexus: true) do |task_queue|
      endpoint = "nexus-endpoint-#{task_queue}"
      execute_workflow(
        NexusWorkflow, endpoint,
        client: client_with_storage(driver),
        workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
      ) do |handle|
        # The Go handler worker has no storage, so it rejects the reference it receives and the operation fails
        error = assert_raises(Temporalio::Error::WorkflowFailedError) { handle.result }
        assert_instance_of Temporalio::Error::NexusOperationError, error.cause

        scheduled = first_attrs(handle.fetch_history_events, :nexus_operation_scheduled_event_attributes)
        assert_reference scheduled.input
        assert_equal [NexusTarget.new(endpoint:, service: 'test-service', operation: 'echo')],
                     targets_of(driver, 'nexus-input')
        # Only the calling workflow's history keeps the summary and the label
        assert_equal [workflow_target(handle)], targets_of(driver, 'nexus-summary')
        assert_equal [workflow_target(handle)], targets_of(driver, 'nexus-label')
      end
    end
  end

  class SystemNexusWorkflow < Temporalio::Workflow::Definition
    def execute
      client = Temporalio::Workflow.create_nexus_client(endpoint: '__temporal_system', service: 'system-service')
      client.execute_operation('system-operation', 'system-nexus-input')
    end
  end

  def test_system_nexus_operation_input_is_stored_for_this_run
    driver = InMemoryStorageDriver.new
    execute_workflow(
      SystemNexusWorkflow,
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_eventually { refute_empty targets_of(driver, 'system-nexus-input') }
      # The server rejects the unknown system service, so each retried task stores the input again
      assert_equal [workflow_target(handle)], targets_of(driver, 'system-nexus-input').uniq
      terminate_if_running(handle.id)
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

  def test_workflow_task_completions_report_storage_metrics
    driver = InMemoryStorageDriver.new
    completions = run_echo_workflow_capturing_completions(driver)

    # The first task retrieves the input and stores the result
    first = completions.first or flunk('No completions')
    stored_sizes = driver.stored.values.map(&:bytesize).sort
    download = first.payload_download_metrics or flunk('No download metrics')
    upload = first.payload_upload_metrics or flunk('No upload metrics')
    assert_equal 1, download.payload_count
    assert_equal 1, upload.payload_count
    assert_equal stored_sizes, [download.total_size_bytes, upload.total_size_bytes].sort
    assert_equal ['mem'], download.driver_names.to_a
    assert_equal ['mem'], upload.driver_names.to_a
  end

  def test_failed_store_still_reports_download_metrics
    completions = run_echo_workflow_capturing_completions(FailOnceStorageDriver.new(fail_store_containing: 'done'))

    failed = completions.find(&:failed) or flunk('No failed completion')
    download = failed.payload_download_metrics or flunk('No download metrics')
    assert_equal 1, download.payload_count
    assert_equal ['mem'], download.driver_names.to_a
    assert_nil failed.payload_upload_metrics
  end

  history_test :test_workflow_result_is_stored_for_the_workflow,
               replay: :replay_workflow_result_is_stored_for_the_workflow do
    driver = InMemoryStorageDriver.new
    execute_workflow(
      EchoWorkflow, 'start-input',
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'start-input done', handle.result
      assert_equal [workflow_target(handle)], targets_of(driver, 'start-input done')
      assert_equal [env.client.namespace], driver.namespaces_of_payloads_with_data('start-input done'.to_json)
    end
  end

  class ScheduleActivityWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(StorageActivity, 'scheduled-input', start_to_close_timeout: 10)
    end
  end

  history_test :test_workflow_activity_payloads_are_stored_for_the_workflow,
               replay: :replay_workflow_activity_payloads_are_stored_for_the_workflow do
    driver = InMemoryStorageDriver.new
    execute_workflow(
      ScheduleActivityWorkflow,
      activities: [StorageActivity],
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'activity got scheduled-input', handle.result
      workflow = workflow_target(handle)
      assert_equal [workflow], targets_of(driver, 'scheduled-input')
      stored_as_activity_result_then_workflow_result = [workflow, workflow]
      assert_equal stored_as_activity_result_then_workflow_result, targets_of(driver, 'activity got scheduled-input')
    end
  end

  def test_standalone_activity_result_is_stored_for_the_activity
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    worker = Temporalio::Worker.new(client:, task_queue: "tq-#{SecureRandom.uuid}", activities: [StorageActivity])
    worker.run do
      handle = client.start_activity(
        StorageActivity, 'standalone-input',
        id: "act-#{SecureRandom.uuid}", task_queue: worker.task_queue, start_to_close_timeout: 10
      )
      assert_equal 'activity got standalone-input', handle.result
      activity_type = Temporalio::Activity::Definition::Info.from_activity(StorageActivity).name.to_s
      activity_run_target = ActivityTarget.new(
        namespace: client.namespace, id: handle.id, run_id: handle.run_id, type: activity_type
      )
      assert_equal [activity_run_target], targets_of(driver, 'activity got standalone-input')
      assert_equal [client.namespace], driver.namespaces_of_payloads_with_data('activity got standalone-input'.to_json)
      activity_start_target = ActivityTarget.new(namespace: client.namespace, id: handle.id, type: activity_type)
      assert_equal [activity_start_target], targets_of(driver, 'standalone-input')
    end
  end

  class TargetParentWorkflow < Temporalio::Workflow::Definition
    def execute
      child_result = Temporalio::Workflow.execute_child_workflow(
        ChildWorkflow, 'to-child', id: "#{Temporalio::Workflow.info.workflow_id}-child"
      )
      "parent got #{child_result}"
    end
  end

  history_test :test_child_input_is_stored_for_the_child_and_its_result_for_the_parent,
               replay: :replay_child_input_is_stored_for_the_child_and_its_result_for_the_parent do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    execute_workflow(
      TargetParentWorkflow,
      more_workflows: [ChildWorkflow],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'parent got child got to-child', handle.result

      child = WorkflowTarget.new(
        namespace: client.namespace, id: "#{handle.id}-child",
        type: Temporalio::Workflow::Definition::Info.from_class(ChildWorkflow).name
      )
      assert_equal [child], targets_of(driver, 'to-child')
      parent = WorkflowTarget.new(namespace: client.namespace, id: handle.id, run_id: handle.result_run_id)
      assert_equal [parent], targets_of(driver, 'child got to-child')
    end
  end

  class SignalExternalWorkflow < Temporalio::Workflow::Definition
    def execute(workflow_id, run_id)
      Temporalio::Workflow.external_workflow_handle(workflow_id, run_id:)
                          .signal(HandlerWorkflow.notify, 'external-signal')
    end
  end

  history_test :test_external_signal_is_stored_for_the_signaled_workflow,
               replay: :replay_external_signal_is_stored_for_the_signaled_workflow do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    execute_workflow(
      HandlerWorkflow,
      more_workflows: [SignalExternalWorkflow],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle, worker|
      client.execute_workflow(
        SignalExternalWorkflow, handle.id, handle.result_run_id,
        id: "wf-#{SecureRandom.uuid}", task_queue: worker.task_queue
      )

      expected = WorkflowTarget.new(namespace: client.namespace, id: handle.id, run_id: handle.result_run_id)
      assert_equal [expected], targets_of(driver, 'external-signal')
      handle.terminate
    end
  end

  class ContinueAsNewWorkflow < Temporalio::Workflow::Definition
    def execute(stage)
      case stage
      when 'start' then raise Temporalio::Workflow::ContinueAsNewError, 'same-type'
      when 'same-type' then raise Temporalio::Workflow::ContinueAsNewError.new('new-type', workflow: EchoWorkflow)
      else raise "Unexpected stage #{stage}"
      end
    end
  end

  history_test :test_continue_as_new_input_is_stored_for_the_next_run,
               replay: :replay_continue_as_new_input_is_stored_for_the_next_run do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    execute_workflow(
      ContinueAsNewWorkflow, 'start',
      more_workflows: [EchoWorkflow],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'new-type done', handle.result

      next_run_same_type = WorkflowTarget.new(
        namespace: client.namespace, id: handle.id,
        type: Temporalio::Workflow::Definition::Info.from_class(ContinueAsNewWorkflow).name
      )
      assert_equal [next_run_same_type], targets_of(driver, 'same-type')
      next_run_new_type = WorkflowTarget.new(
        namespace: client.namespace, id: handle.id,
        type: Temporalio::Workflow::Definition::Info.from_class(EchoWorkflow).name
      )
      assert_equal [next_run_new_type], targets_of(driver, 'new-type')
    end
  end

  def test_failure_of_a_run_with_no_instance_is_stored_for_the_workflow
    driver = InMemoryStorageDriver.new
    client = client_storing_failure_messages(driver)
    worker = Temporalio::Worker.new(
      client:, task_queue: "tq-#{SecureRandom.uuid}", workflows: [EchoWorkflow],
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
    worker.run do
      handle = client.start_workflow(
        'UnregisteredWorkflow', id: "wf-#{SecureRandom.uuid}", task_queue: worker.task_queue
      )
      assert_eventually_task_fail(handle:)

      expected = WorkflowTarget.new(
        namespace: client.namespace, id: handle.id, run_id: handle.result_run_id, type: 'UnregisteredWorkflow'
      )
      refute_empty driver.store_calls
      driver.store_calls.map(&:first).each do |context|
        assert_equal expected, context.target
        assert_equal client.namespace, context.namespace
      end
      handle.terminate
    end
  end

  def test_failure_of_an_activity_that_cannot_start_is_stored_for_the_activity
    driver = InMemoryStorageDriver.new
    client = client_storing_failure_messages(driver)
    worker = Temporalio::Worker.new(client:, task_queue: "tq-#{SecureRandom.uuid}", activities: [StorageActivity])
    worker.run do
      handle = client.start_activity(
        'UnregisteredActivity',
        id: "act-#{SecureRandom.uuid}", task_queue: worker.task_queue, start_to_close_timeout: 10,
        retry_policy: Temporalio::RetryPolicy.new(max_attempts: 1)
      )
      assert_raises(Temporalio::Error::ActivityFailedError) { handle.result }

      expected = ActivityTarget.new(
        namespace: client.namespace, id: handle.id, run_id: handle.run_id, type: 'UnregisteredActivity'
      )
      refute_empty driver.store_calls
      driver.store_calls.map(&:first).each do |context|
        assert_equal expected, context.target
        assert_equal client.namespace, context.namespace
      end
    end
  end

  class SignalChildWorkflow < Temporalio::Workflow::Definition
    def execute
      child = Temporalio::Workflow.start_child_workflow(
        HandlerWorkflow, id: "#{Temporalio::Workflow.info.workflow_id}-child"
      )
      child.signal(HandlerWorkflow.notify, 'child-signal')
    end
  end

  history_test :test_child_signal_is_stored_for_the_child, replay: :replay_child_signal_is_stored_for_the_child do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    execute_workflow(
      SignalChildWorkflow,
      more_workflows: [HandlerWorkflow],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      handle.result

      child_without_run_id = WorkflowTarget.new(namespace: client.namespace, id: "#{handle.id}-child")
      assert_equal [child_without_run_id], targets_of(driver, 'child-signal')
    end
  end

  class ContinuingChildWorkflow < Temporalio::Workflow::Definition
    def execute(stage)
      raise Temporalio::Workflow::ContinueAsNewError, 'continued-child' if stage == 'start'

      "child finished #{stage}"
    end
  end

  class ContinuingChildParentWorkflow < Temporalio::Workflow::Definition
    def execute
      child_result = Temporalio::Workflow.execute_child_workflow(
        ContinuingChildWorkflow, 'start', id: "#{Temporalio::Workflow.info.workflow_id}-child"
      )
      "parent got #{child_result}"
    end
  end

  history_test :test_result_of_a_child_that_continued_as_new_is_stored_for_the_child,
               replay: :replay_result_of_a_child_that_continued_as_new_is_stored_for_the_child do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    execute_workflow(
      ContinuingChildParentWorkflow,
      more_workflows: [ContinuingChildWorkflow],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'parent got child finished continued-child', handle.result

      child_description = client.workflow_handle("#{handle.id}-child").describe
      continued_child_run = WorkflowTarget.new(
        namespace: client.namespace, id: child_description.id, run_id: child_description.run_id,
        type: child_description.workflow_type
      )
      assert_equal [continued_child_run], targets_of(driver, 'child finished continued-child')
    end
  end

  # Core adding a command, or a field beside a command, fails this until someone decides where its payloads go
  def test_every_part_of_a_workflow_command_has_a_decided_storage_target
    commands_with_their_own_target = %w[
      complete_workflow_execution continue_as_new_workflow_execution fail_workflow_execution schedule_nexus_operation
      signal_external_workflow_execution start_child_workflow_execution update_response
    ]
    commands_stored_for_the_run = %w[
      cancel_child_workflow_execution cancel_signal_workflow cancel_timer cancel_workflow_execution
      modify_workflow_properties request_cancel_activity request_cancel_external_workflow_execution
      request_cancel_local_activity request_cancel_nexus_operation respond_to_query schedule_activity
      schedule_local_activity set_patch_marker start_timer upsert_workflow_search_attributes
    ]
    descriptor = Temporalio::Internal::Bridge::Api::WorkflowCommands::WorkflowCommand.descriptor
    commands = descriptor.lookup_oneof('variant').map(&:name)
    assert_equal (commands_with_their_own_target + commands_stored_for_the_run).sort, commands.sort
    assert_equal %w[event_group_markers user_metadata], (descriptor.map(&:name) - commands).sort
  end

  class CommandMetadataWorkflow < Temporalio::Workflow::Definition
    def execute(signaled_workflow_id)
      return 'done' if Temporalio::Workflow.info.continued_run_id

      Temporalio::Workflow.execute_child_workflow(
        ChildWorkflow, 'metadata-child-input',
        id: "#{Temporalio::Workflow.info.workflow_id}-child", static_summary: 'child-summary',
        event_groups: [Temporalio::Workflow.create_event_group('child', label: 'child-label')]
      )
      Temporalio::Workflow.external_workflow_handle(signaled_workflow_id).signal(
        HandlerWorkflow.notify, 'metadata-signal-input',
        event_groups: [Temporalio::Workflow.create_event_group('signal', label: 'signal-label')]
      )
      raise Temporalio::Workflow::ContinueAsNewError.new(
        signaled_workflow_id,
        event_groups: [Temporalio::Workflow.create_event_group('continue', label: 'continue-label')]
      )
    end
  end

  def test_summaries_and_event_group_labels_stay_with_this_run_except_a_child_starts_summary
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    execute_workflow(
      HandlerWorkflow,
      more_workflows: [CommandMetadataWorkflow, ChildWorkflow],
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |signaled, worker|
      handle = client.start_workflow(
        CommandMetadataWorkflow, signaled.id, id: "wf-#{SecureRandom.uuid}", task_queue: worker.task_queue
      )
      assert_equal 'done', handle.result

      child = WorkflowTarget.new(
        namespace: client.namespace, id: "#{handle.id}-child",
        type: Temporalio::Workflow::Definition::Info.from_class(ChildWorkflow).name
      )
      assert_equal [child], targets_of(driver, 'metadata-child-input')
      assert_equal [child], targets_of(driver, 'child-summary')
      this_run = workflow_target(handle)
      assert_equal [this_run], targets_of(driver, 'child-label')
      assert_equal [this_run], targets_of(driver, 'signal-label')
      assert_equal [this_run], targets_of(driver, 'continue-label')
      signaled.terminate
    end
  end

  class NexusStartedWorkflow < Temporalio::Workflow::Definition
    def execute(outcome)
      Temporalio::Workflow.wait_condition { @finished }
      raise Temporalio::Error::ApplicationError.new('Failed', "#{outcome}-run-failure") if outcome == 'fail'

      "#{outcome}-run-result"
    end

    workflow_update
    def change(input)
      @finished = true if input.end_with?('finish')
      "changed #{input}"
    end
  end

  def test_results_of_a_run_and_an_update_started_by_a_nexus_operation_are_stored_for_the_operation
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    { 'complete' => 'complete-run-result', 'fail' => 'fail-run-failure' }.each do |outcome, result|
      execute_workflow(
        NexusStartedWorkflow, outcome,
        client:,
        workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
      ) do |handle|
        handle.execute_update(NexusStartedWorkflow.change, "#{outcome}-from-nexus", id: 'update-from-nexus')
        handle.execute_update(NexusStartedWorkflow.change, "#{outcome}-finish")
        begin
          handle.result
        rescue Temporalio::Error::WorkflowFailedError
          nil
        end
        values = [result, "changed #{outcome}-from-nexus", "changed #{outcome}-finish"]
        live = values.to_h { |value| [value, targets_of(driver, value)] }
        assert(live.values.all? { |targets| targets == [workflow_target(handle)] })

        replay_as_started_by_nexus(
          client, handle.fetch_history,
          run_caller: NexusContext.new(endpoint: 'caller-endpoint', service: 'caller-service', operation: 'start-run'),
          update_caller: NexusContext.new(service: 'caller-service', operation: 'send-update'),
          update_id: 'update-from-nexus'
        )

        replayed = values.to_h { |value| [value, targets_of(driver, value).drop(1)] }
        assert_equal(
          {
            result => [NexusTarget.new(endpoint: 'caller-endpoint', service: 'caller-service', operation: 'start-run')],
            "changed #{outcome}-from-nexus" => [NexusTarget.new(service: 'caller-service', operation: 'send-update')],
            "changed #{outcome}-finish" => [workflow_target(handle)]
          },
          replayed
        )
      end
    end
  end

  # The dev server does not record a Nexus caller, so the history is rewritten as if one started the run and sent an
  # update, then replayed through storage
  def replay_as_started_by_nexus(client, history, run_caller:, update_caller:, update_id:)
    history.events.each do |event|
      event.workflow_execution_started_event_attributes&.propagated_nexus_serialization_context = run_caller
      request = event.workflow_execution_update_accepted_event_attributes&.accepted_request
      request.propagated_nexus_serialization_context = update_caller if request&.meta&.update_id == update_id
    end
    Temporalio::Worker::WorkflowReplayer.new(
      workflows: [NexusStartedWorkflow], namespace: client.namespace, data_converter: client.data_converter,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ).replay_workflow(history)
  end

  class NexusStartedActivity < Temporalio::Activity::Definition
    def execute(outcome)
      Temporalio::Activity::Context.current.heartbeat("#{outcome}-heartbeat")
      raise Temporalio::Error::ApplicationError.new('Failed', 'activity-failure') if outcome == 'fail'

      'activity-result'
    end
  end

  def test_result_of_an_activity_started_by_a_nexus_operation_is_stored_for_the_operation
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    worker = Temporalio::Worker.new(client:, task_queue: "tq-#{SecureRandom.uuid}", activities: [NexusStartedActivity])
    # The dev server does not give an activity the Nexus operation that started it, so the task is handed to the
    # activity worker directly and its completion is caught before it reaches core
    bridge_worker = worker._bridge_worker
    completions = Queue.new
    %i[complete_activity_task complete_activity_task_in_background].each do |name|
      bridge_worker.define_singleton_method(name) { |completion| completions << completion }
    end
    bridge_worker.define_singleton_method(:record_activity_heartbeat) { |_heartbeat| nil }
    activity_worker = Temporalio::Internal::Worker::ActivityWorker.new(worker:, bridge_worker:)
    caller = NexusTarget.new(endpoint: 'caller-endpoint', service: 'caller-service', operation: 'start-activity')
    activity = ActivityTarget.new(
      namespace: client.namespace, id: 'act-id', run_id: 'act-run', type: 'NexusStartedActivity'
    )
    now = Google::Protobuf::Timestamp.from_time(Time.now)
    { 'complete' => 'activity-result', 'fail' => 'activity-failure' }.each do |outcome, result|
      activity_worker.handle_task(
        Temporalio::Internal::Bridge::Api::ActivityTask::ActivityTask.new(
          task_token: "token-#{outcome}",
          start: Temporalio::Internal::Bridge::Api::ActivityTask::Start.new(
            workflow_execution: Temporalio::Api::Common::V1::WorkflowExecution.new,
            activity_id: 'act-id', run_id: 'act-run', activity_type: 'NexusStartedActivity',
            scheduled_time: now, current_attempt_scheduled_time: now, started_time: now,
            input: [Temporalio::Converters::DataConverter.default.to_payload(outcome)],
            propagated_nexus_serialization_context: NexusContext.new(
              endpoint: caller.endpoint, service: caller.service, operation: caller.operation
            )
          )
        )
      )
      refute_nil completions.pop(timeout: 10)

      assert_equal [caller], targets_of(driver, result)
      assert_equal [activity], targets_of(driver, "#{outcome}-heartbeat")
    end
  end

  class ClientTargetWorkflow < Temporalio::Workflow::Definition
    def execute(_input)
      Temporalio::Workflow.wait_condition { false }
    end

    workflow_signal
    def notify(input); end

    workflow_query
    def echo_query(input)
      "query got #{input}"
    end

    workflow_update
    def echo_update(input)
      "update got #{input}"
    end
  end

  history_test :test_client_workflow_payloads_are_stored_for_the_workflow,
               replay: :replay_client_workflow_payloads_are_stored_for_the_workflow do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    execute_workflow(
      ClientTargetWorkflow, 'client-start',
      memo: { 'memo-key' => 'client-memo' },
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      run_handle = client.workflow_handle(handle.id, run_id: handle.result_run_id)
      run_handle.signal(ClientTargetWorkflow.notify, 'client-signal')
      assert_equal 'query got client-query', run_handle.query(ClientTargetWorkflow.echo_query, 'client-query')
      assert_equal 'update got client-update',
                   run_handle.execute_update(ClientTargetWorkflow.echo_update, 'client-update')
      run_handle.terminate(details: ['client-terminate'])

      workflow_start_target = WorkflowTarget.new(
        namespace: client.namespace, id: handle.id,
        type: Temporalio::Workflow::Definition::Info.from_class(ClientTargetWorkflow).name
      )
      assert_equal [workflow_start_target], targets_of(driver, 'client-start')
      assert_equal [workflow_start_target], targets_of(driver, 'client-memo')
      workflow_run_target = WorkflowTarget.new(namespace: client.namespace, id: handle.id, run_id: handle.result_run_id)
      %w[client-signal client-query client-update client-terminate].each do |value|
        assert_equal [workflow_run_target], targets_of(driver, value), value
      end
    end
  end

  history_test :test_with_start_payloads_are_stored_for_the_workflow,
               replay: :replay_client_workflow_payloads_are_stored_for_the_workflow do
    driver = InMemoryStorageDriver.new
    client = client_with_storage(driver)
    worker = Temporalio::Worker.new(
      client:, task_queue: "tq-#{SecureRandom.uuid}", workflows: [ClientTargetWorkflow],
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
    signal_start = Temporalio::Client::WithStartWorkflowOperation.new(
      ClientTargetWorkflow, 'signal-start-input', id: "wf-#{SecureRandom.uuid}", task_queue: worker.task_queue
    )
    update_start = Temporalio::Client::WithStartWorkflowOperation.new(
      ClientTargetWorkflow, 'update-start-input',
      id: "wf-#{SecureRandom.uuid}", task_queue: worker.task_queue,
      id_conflict_policy: Temporalio::WorkflowIDConflictPolicy::FAIL
    )
    worker.run do
      client.signal_with_start_workflow(
        ClientTargetWorkflow.notify, 'with-start-signal', start_workflow_operation: signal_start
      )
      client.execute_update_with_start_workflow(
        ClientTargetWorkflow.echo_update, 'with-start-update', start_workflow_operation: update_start
      )

      workflow_type = Temporalio::Workflow::Definition::Info.from_class(ClientTargetWorkflow).name
      signal_target = WorkflowTarget.new(namespace: client.namespace, id: signal_start.options.id, type: workflow_type)
      assert_equal [signal_target], targets_of(driver, 'signal-start-input')
      assert_equal [signal_target], targets_of(driver, 'with-start-signal')
      update_target = WorkflowTarget.new(namespace: client.namespace, id: update_start.options.id, type: workflow_type)
      assert_equal [update_target], targets_of(driver, 'update-start-input')
      assert_equal [update_target], targets_of(driver, 'with-start-update')
    end
  ensure
    [signal_start, update_start].compact.each { |operation| terminate_if_running(operation.options.id) }
  end

  class HeaderInterceptor
    include Temporalio::Client::Interceptor

    def intercept_client(next_interceptor)
      Outbound.new(next_interceptor)
    end

    class Outbound < Temporalio::Client::Interceptor::Outbound
      def start_workflow(input)
        input.headers['header-key'] = 'start-header'
        super
      end

      def signal_workflow(input)
        input.headers['header-key'] = 'signal-header'
        super
      end

      def query_workflow(input)
        input.headers['header-key'] = 'query-header'
        super
      end

      def start_workflow_update(input)
        input.headers['header-key'] = 'update-header'
        super
      end
    end
  end

  history_test :test_client_headers_are_stored_for_the_call,
               replay: :replay_client_workflow_payloads_are_stored_for_the_workflow do
    driver = InMemoryStorageDriver.new
    client = Temporalio::Client.new(
      **client_with_storage(driver).options.with(interceptors: [HeaderInterceptor.new]).to_h
    )
    execute_workflow(
      ClientTargetWorkflow, 'header-start',
      client:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      run_handle = client.workflow_handle(handle.id, run_id: handle.result_run_id)
      run_handle.signal(ClientTargetWorkflow.notify, 'header-signal')
      run_handle.query(ClientTargetWorkflow.echo_query, 'header-query')
      run_handle.execute_update(ClientTargetWorkflow.echo_update, 'header-update')
      run_handle.terminate

      workflow_start_target = WorkflowTarget.new(
        namespace: client.namespace, id: handle.id,
        type: Temporalio::Workflow::Definition::Info.from_class(ClientTargetWorkflow).name
      )
      assert_equal [workflow_start_target], targets_of(driver, 'start-header')
      workflow_run_target = WorkflowTarget.new(namespace: client.namespace, id: handle.id, run_id: handle.result_run_id)
      %w[signal-header query-header update-header].each do |value|
        assert_equal [workflow_run_target], targets_of(driver, value), value
      end
    end
  end

  # Holds back each store, or each retrieve, of a payload containing GATED_TEXT until a given number are in flight at
  # once, so a test can see how many the worker runs together
  class GatedStorageDriver < InMemoryStorageDriver
    attr_reader :barrier

    def initialize(parties:, gated_operation:)
      super()
      @barrier = OneShotBarrier.new(parties:)
      @gated_operation = gated_operation
    end

    def store(context, payloads)
      return super unless @gated_operation == :store && payloads.any? { |payload| gated?(payload) }

      @barrier.pass { super }
    end

    def retrieve(context, claims)
      gated = @gated_operation == :retrieve && claims.any? do |claim|
        gated?(Temporalio::Api::Common::V1::Payload.decode(stored.fetch(claim.claim_data.fetch('key'))))
      end
      return super unless gated

      @barrier.pass { super }
    end

    private

    def gated?(payload)
      data = payload.metadata['encoding'] == 'test/base64' ? Base64.strict_decode64(payload.data) : payload.data
      data.include?(GATED_TEXT)
    end
  end

  # Fails the first store of a payload containing the given text once the given number of other stores of gated
  # payloads are in flight, which it holds until their cancellation is canceled. Every store after that failure,
  # including those of the retried task, passes through.
  class FailingWithSiblingsStorageDriver < InMemoryStorageDriver
    def initialize(fail_containing:, sibling_count:)
      super()
      @fail_containing = fail_containing
      @sibling_count = sibling_count
      @siblings_started = Queue.new
      @canceled_siblings = Queue.new
      @failed = false
    end

    def canceled_sibling_count
      @canceled_siblings.size
    end

    def store(context, payloads)
      return super if @failed || payloads.none? { |payload| payload.data.include?(GATED_TEXT) }
      return fail_store if payloads.any? { |payload| payload.data.include?(@fail_containing) }

      canceled = Queue.new
      context.cancellation.add_cancel_callback { canceled << true }
      @siblings_started << true
      canceled.pop(timeout: 5) or raise 'Never canceled'
      @canceled_siblings << true
      raise Temporalio::Error::CanceledError, 'Canceled'
    end

    private

    def fail_store
      # Waits less than the task timeout, so that when the other stores never start the task fails on this rather
      # than timing out
      @sibling_count.times { @siblings_started.pop(timeout: 5) or raise 'Other stores never started' }
      raise 'Intentional store failure'
    ensure
      @failed = true
    end
  end

  # Base64 codec that records the fiber of each encode given a payload containing GATED_TEXT
  class FiberRecordingCodec < Base64Codec
    def initialize
      super
      @mutex = Mutex.new
      @gated_encode_fibers = []
    end

    def gated_encode_fibers
      @mutex.synchronize { @gated_encode_fibers.dup }
    end

    def encode(payloads)
      if payloads.any? { |payload| payload.data.include?(GATED_TEXT) }
        @mutex.synchronize { @gated_encode_fibers << Fiber.current }
      end
      super
    end
  end

  class LengthActivity < Temporalio::Activity::Definition
    def execute(input)
      input.size
    end
  end

  class GatedChildWorkflow < Temporalio::Workflow::Definition
    def execute(input)
      input.size
    end
  end

  # Sends a command per activity and one for a child, in one completion, each with a gated argument
  class ManyGatedCommandsWorkflow < Temporalio::Workflow::Definition
    def execute(activity_count)
      futures = Array.new(activity_count) do |index|
        Temporalio::Workflow::Future.new do
          Temporalio::Workflow.execute_activity(
            LengthActivity, "#{GATED_TEXT}activity-#{index}", start_to_close_timeout: 10
          )
        end
      end
      futures << Temporalio::Workflow::Future.new do
        Temporalio::Workflow.execute_child_workflow(
          GatedChildWorkflow, "#{GATED_TEXT}child", id: "#{Temporalio::Workflow.info.workflow_id}-child"
        )
      end
      Temporalio::Workflow::Future.all_of(*futures).wait
      futures.sum(&:result)
    end
  end

  class MemoCountWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.memo.size
    end
  end

  def test_workflow_task_stores_fields_of_different_commands_at_once_up_to_the_limit
    limit = Temporalio::Converters::ExternalStorageConcurrency::DEFAULT_MAX_OPERATIONS_PER_MESSAGE
    driver = GatedStorageDriver.new(parties: limit, gated_operation: :store)
    # One more field than the limit, each in its own command
    execute_workflow(
      ManyGatedCommandsWorkflow, limit,
      activities: [LengthActivity],
      more_workflows: [GatedChildWorkflow],
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal gated_lengths(limit), handle.result
      refute driver.barrier.timed_out?, 'Stores of different commands did not run at once'
      assert_equal limit, driver.barrier.peak

      assert_equal [workflow_target(handle)], targets_of(driver, "#{GATED_TEXT}activity-0")
      child_target = WorkflowTarget.new(
        namespace: env.client.namespace, id: "#{handle.id}-child",
        type: Temporalio::Workflow::Definition::Info.from_class(GatedChildWorkflow).name
      )
      assert_equal [child_target], targets_of(driver, "#{GATED_TEXT}child")
    end
  end

  def test_codec_encodes_one_field_at_a_time_while_stores_run_at_once
    limit = Temporalio::Converters::ExternalStorageConcurrency::DEFAULT_MAX_OPERATIONS_PER_MESSAGE
    driver = GatedStorageDriver.new(parties: limit, gated_operation: :store)
    codec = FiberRecordingCodec.new
    execute_workflow(
      ManyGatedCommandsWorkflow, limit,
      activities: [LengthActivity],
      more_workflows: [GatedChildWorkflow],
      client: client_with_storage(driver, payload_codec: codec),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal gated_lengths(limit), handle.result
      refute driver.barrier.timed_out?, 'Stores did not run at once'
      # Stores ran on several threads, so a codec called alongside them would have been too
      assert_equal limit + 1, codec.gated_encode_fibers.size
      assert_equal 1, codec.gated_encode_fibers.uniq.size
    end
  end

  def test_workflow_activation_retrieves_fields_at_once_up_to_the_limit
    limit = Temporalio::Converters::ExternalStorageConcurrency::DEFAULT_MAX_OPERATIONS_PER_MESSAGE
    driver = GatedStorageDriver.new(parties: limit, gated_operation: :retrieve)
    # Each memo value is its own field
    memo = Array.new(limit + 1) { |index| ["key-#{index}", "#{GATED_TEXT}memo-#{index}"] }.to_h
    execute_workflow(
      MemoCountWorkflow,
      memo:,
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal limit + 1, handle.result
      refute driver.barrier.timed_out?, 'Retrieves did not run at once'
      assert_equal limit, driver.barrier.peak
    end
  end

  def test_store_failure_cancels_the_other_stores_of_the_task
    driver = FailingWithSiblingsStorageDriver.new(fail_containing: "#{GATED_TEXT}activity-0", sibling_count: 3)
    execute_workflow(
      ManyGatedCommandsWorkflow, 3,
      activities: [LengthActivity],
      more_workflows: [GatedChildWorkflow],
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal gated_lengths(3), handle.result
      task_failed_attrs = first_attrs(handle.fetch_history_events, :workflow_task_failed_event_attributes)
      assert_equal "Failed encoding completion: External storage driver 'mem' failed to store payloads: " \
                   'Intentional store failure', task_failed_attrs.failure.message
      assert_equal :WORKFLOW_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE, task_failed_attrs.cause
      assert_equal 3, driver.canceled_sibling_count
    end
  end

  private

  def gated_lengths(activity_count)
    Array.new(activity_count) { |index| "#{GATED_TEXT}activity-#{index}".size }.sum + "#{GATED_TEXT}child".size
  end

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

  def run_echo_workflow_capturing_completions(driver)
    client = client_with_storage(driver)
    worker = Temporalio::Worker.new(
      client:,
      task_queue: "tq-#{SecureRandom.uuid}",
      workflows: [EchoWorkflow],
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
    completions = Queue.new
    bridge_worker = worker._bridge_worker
    complete = bridge_worker.method(:async_complete_workflow_activation)
    bridge_worker.define_singleton_method(:async_complete_workflow_activation) do |run_id, proto, queue|
      completions << Temporalio::Internal::Bridge::Api::WorkflowCompletion::WorkflowActivationCompletion.decode(proto)
      complete.call(run_id, proto, queue)
    end
    worker.run do
      result = client.execute_workflow(
        EchoWorkflow, 'start-input', id: "wf-#{SecureRandom.uuid}", task_queue: worker.task_queue
      )
      assert_equal 'start-input done', result
    end
    Array.new(completions.size) { completions.pop }
  end

  def execute_workflow_capturing_activity_completions(workflow, *args, activities:, driver:)
    client = client_with_storage(driver)
    worker = Temporalio::Worker.new(
      client:,
      task_queue: "tq-#{SecureRandom.uuid}",
      workflows: [workflow],
      activities:,
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    )
    completions = Queue.new
    bridge_worker = worker._bridge_worker
    original_complete_activity_task = bridge_worker.method(:async_complete_activity_task)
    bridge_worker.define_singleton_method(:async_complete_activity_task) do |proto, queue|
      completions << Temporalio::Internal::Bridge::Api::CoreInterface::ActivityTaskCompletion.decode(proto)
      original_complete_activity_task.call(proto, queue)
    end
    result = nil
    worker.run do
      handle = client.start_workflow(workflow, *args, id: "wf-#{SecureRandom.uuid}", task_queue: worker.task_queue)
      yield handle if block_given?
      result = handle.result
    end
    [result, Array.new(completions.size) { completions.pop }]
  end

  def assert_storage_failure_retried(driver, failure_message)
    execute_workflow(
      EchoWorkflow, 'start-input',
      client: client_with_storage(driver),
      workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
    ) do |handle|
      assert_equal 'start-input done', handle.result
      task_failed_attrs = first_attrs(handle.fetch_history_events, :workflow_task_failed_event_attributes)
      assert_equal failure_message, task_failed_attrs.failure.message
      assert_equal :WORKFLOW_TASK_FAILED_CAUSE_EXTERNAL_STORAGE_FAILURE, task_failed_attrs.cause
    end
  end

  def client_with_storage(
    driver,
    payload_codec: nil,
    failure_converter: Temporalio::Converters::FailureConverter.default,
    plain_references: false
  )
    external_storage = Temporalio::Converters::ExternalStorage.new(drivers: [driver], payload_size_threshold: 0)
    external_storage._encode_references = false if plain_references
    data_converter = Temporalio::Converters::DataConverter.new(failure_converter:, payload_codec:, external_storage:)
    Temporalio::Client.new(**env.client.options.with(data_converter:).to_h) # steep:ignore InsufficientKeywordArguments
  end

  # Stores the value encoded with Base64Codec, then encodes and marks its reference
  def encoded_reference(driver, value)
    codec = Base64Codec.new
    storage = Temporalio::Converters::ExternalStorage.new(drivers: [driver], payload_size_threshold: 0)
    stored = Temporalio::Converters::DataConverter.new(payload_codec: codec).to_payload(value)
    reference = Temporalio::Internal::ExternalStorageRunner.new(storage, namespace: nil, payload_cache: nil)
                                                           .store([stored]).first
    encoded = codec.encode([reference]).first
    encoded.metadata[References::MARKER_KEY] = 'true'
    encoded.external_payloads.push(*reference.external_payloads.map(&:dup))
    encoded
  end

  def workflow_target(handle)
    WorkflowTarget.new(
      namespace: env.client.namespace, id: handle.id, run_id: handle.result_run_id,
      type: handle.describe.workflow_type
    )
  end

  def client_storing_failure_messages(driver)
    client_with_storage(
      driver, failure_converter: Temporalio::Converters::FailureConverter.new(encode_common_attributes: true)
    )
  end

  def targets_of(driver, value)
    driver.targets_of_payloads_with_data(value.to_json)
  end

  def terminate_if_running(workflow_id)
    env.client.workflow_handle(workflow_id).terminate
  rescue Temporalio::Error::RPCError
    nil
  end

  def wait_until_cancellation_requested(activity_handle)
    assert_eventually do
      assert_raises(Temporalio::Error::AsyncActivityCanceledError) { activity_handle.heartbeat }
    end
  end

  def async_activity_handle_by_id(client, workflow_handle, activity_info)
    client.async_activity_handle(
      Temporalio::Client::ActivityIDReference.new(
        workflow_id: workflow_handle.id, run_id: activity_info.workflow_run_id, activity_id: activity_info.activity_id
      )
    )
  end

  def first_failed_result(activity_completions)
    activity_completions.filter_map { |completion| completion.result.failed }.first || flunk('No failed completion')
  end

  def first_canceled_result(activity_completions)
    activity_completions.filter_map { |completion| completion.result.cancelled }.first || flunk('Not canceled')
  end

  def first_attrs(events, attrs_method)
    events.filter_map { |event| event.public_send(attrs_method) }.first || flunk("No event with #{attrs_method}")
  end

  def assert_reference(payload)
    assert References.reference?(payload), "Expected a reference, got metadata #{payload.metadata.to_h}"
  end

  def assert_plain_reference(payload)
    assert_reference payload
    refute References.marked_reference?(payload), "Expected no marker, got metadata #{payload.metadata.to_h}"
  end

  def assert_encoded_reference(payload)
    assert References.marked_reference?(payload), "Expected a marked reference, got metadata #{payload.metadata.to_h}"
    assert_equal 'test/base64', payload.metadata['encoding']
    refute_empty payload.external_payloads
    assert_reference Base64Codec.new.decode([payload]).first
  end
end
