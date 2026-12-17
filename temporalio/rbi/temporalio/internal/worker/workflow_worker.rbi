# typed: true

class Temporalio::Internal::Worker::WorkflowWorker
  extend T::Sig

  sig do
    params(
      workflows: T::Array[T.any(T.class_of(Temporalio::Workflow::Definition), Temporalio::Workflow::Definition::Info)],
      should_enforce_versioning_behavior: T::Boolean
    ).returns(T::Hash[T.nilable(String), Temporalio::Workflow::Definition::Info])
  end
  def self.workflow_definitions(workflows, should_enforce_versioning_behavior:); end

  sig do
    params(
      workflow_failure_exception_types: T::Array[T.class_of(Exception)],
      workflow_definitions: T::Hash[T.nilable(String), Temporalio::Workflow::Definition::Info]
    ).returns([T::Boolean, T::Array[String]])
  end
  def self.bridge_workflow_failure_exception_type_options(workflow_failure_exception_types:, workflow_definitions:); end

  sig do
    params(
      bridge_worker: Temporalio::Internal::Bridge::Worker,
      namespace: String,
      task_queue: String,
      workflow_definitions: T::Hash[T.nilable(String), Temporalio::Workflow::Definition::Info],
      workflow_executor: Temporalio::Worker::WorkflowExecutor,
      logger: Logger,
      data_converter: Temporalio::Converters::DataConverter,
      payload_cache: T.nilable(Temporalio::Internal::NamespacedPayloadCache),
      metric_meter: Temporalio::Metric::Meter,
      workflow_interceptors: T::Array[Temporalio::Worker::Interceptor::Workflow],
      disable_eager_activity_execution: T::Boolean,
      illegal_workflow_calls: T.nilable(T::Hash[String, Object]),
      workflow_failure_exception_types: T::Array[T.class_of(Exception)],
      workflow_payload_codec_thread_pool: T.nilable(Temporalio::Worker::ThreadPool),
      unsafe_workflow_io_enabled: T::Boolean,
      patch_activation_callback: T.nilable(T.proc.params(input: Temporalio::Worker::PatchActivationInput).returns(T::Boolean)),
      debug_mode: T::Boolean,
      assert_valid_local_activity: T.proc.params(arg0: String).void,
      on_eviction: T.nilable(T.proc.params(arg0: String, arg1: Object).void)
    ).void
  end
  def initialize(
    bridge_worker:,
    namespace:,
    task_queue:,
    workflow_definitions:,
    workflow_executor:,
    logger:,
    data_converter:,
    payload_cache:,
    metric_meter:,
    workflow_interceptors:,
    disable_eager_activity_execution:,
    illegal_workflow_calls:,
    workflow_failure_exception_types:,
    workflow_payload_codec_thread_pool:,
    unsafe_workflow_io_enabled:,
    patch_activation_callback:,
    debug_mode:,
    assert_valid_local_activity:,
    on_eviction: T.unsafe(nil)
  ); end

  sig do
    params(
      runner: Temporalio::Internal::Worker::MultiRunner,
      activation: Object,
      decoded: T::Boolean
    ).void
  end
  def handle_activation(runner:, activation:, decoded:); end

  sig do
    params(
      runner: Temporalio::Internal::Worker::MultiRunner,
      activation_completion: Object,
      encoded: T::Boolean,
      completion_complete_queue: Queue
    ).returns(T::Boolean)
  end
  def handle_activation_complete(runner:, activation_completion:, encoded:, completion_complete_queue:); end

  sig { void }
  def on_shutdown_complete; end

  private

  sig { params(runner: Temporalio::Internal::Worker::MultiRunner, activation: Object).void }
  def decode_activation(runner, activation); end

  sig { params(runner: Temporalio::Internal::Worker::MultiRunner, activation_completion: Object).void }
  def encode_activation_completion(runner, activation_completion); end

  sig { params(activation: Object).void }
  def remember_initial_target(activation); end

  sig { params(activation: Object).void }
  def remember_nexus_callers(activation); end

  sig do
    params(
      activation_completion: Object,
      metrics: T.nilable(Temporalio::Internal::StorageOperationMetrics),
      initial_target: T.nilable(Temporalio::Converters::StorageDriverWorkflowInfo)
    ).void
  end
  def encode_completion_payloads(activation_completion, metrics, initial_target); end

  sig { params(workflow_info: Temporalio::Workflow::Info).returns(Temporalio::Converters::StorageDriverWorkflowInfo) }
  def storage_target_for_workflow(workflow_info); end

  sig { params(error: Exception).returns(Symbol) }
  def task_failed_cause(error); end

  sig { params(encoding_error: Exception, activation_completion: Object).returns(Symbol) }
  def encoding_failure_cause(encoding_error, activation_completion); end

  sig do
    params(
      command: Object,
      variant_target: T.nilable(
        T.any(Temporalio::Converters::StorageDriverWorkflowInfo, Temporalio::Converters::StorageDriverNexusInfo)
      ),
      current_workflow_target: T.nilable(Temporalio::Converters::StorageDriverWorkflowInfo),
      fields: T::Array[Object],
      targets: T::Array[
        T.nilable(T.any(Temporalio::Converters::StorageDriverWorkflowInfo, Temporalio::Converters::StorageDriverNexusInfo))
      ]
    ).void
  end
  def gather_command_payload_fields(command, variant_target, current_workflow_target, fields, targets); end

  sig do
    params(
      command: Object,
      run_id: String,
      workflow_info: T.nilable(Temporalio::Workflow::Info),
      current_workflow_target: T.nilable(Temporalio::Converters::StorageDriverWorkflowInfo)
    ).returns(
      T.nilable(T.any(Temporalio::Converters::StorageDriverWorkflowInfo, Temporalio::Converters::StorageDriverNexusInfo))
    )
  end
  def storage_target_for_command(command, run_id, workflow_info, current_workflow_target); end

  sig { params(run_id: String).returns(T.nilable(Temporalio::Converters::StorageDriverNexusInfo)) }
  def run_nexus_caller(run_id); end

  sig { params(run_id: String, response: Object).returns(T.nilable(Temporalio::Converters::StorageDriverNexusInfo)) }
  def update_nexus_caller(run_id, response); end

  sig { params(operation: Object).returns(Temporalio::Converters::StorageDriverNexusInfo) }
  def storage_target_for_nexus_operation(operation); end

  sig do
    params(
      signal: Object,
      workflow_info: Temporalio::Workflow::Info
    ).returns(T.nilable(Temporalio::Converters::StorageDriverWorkflowInfo))
  end
  def storage_target_for_signaled_workflow(signal, workflow_info); end

  sig do
    params(
      workflow_info: Temporalio::Workflow::Info,
      current_workflow_target: T.nilable(Temporalio::Converters::StorageDriverWorkflowInfo)
    ).returns(T.nilable(Temporalio::Converters::StorageDriverWorkflowInfo))
  end
  def storage_target_for_result(workflow_info, current_workflow_target); end

  sig do
    params(
      message: Object,
      target: T.nilable(T.any(Temporalio::Converters::StorageDriverWorkflowInfo, Temporalio::Converters::StorageDriverNexusInfo)),
      fields: T::Array[Object],
      targets: T::Array[
        T.nilable(T.any(Temporalio::Converters::StorageDriverWorkflowInfo, Temporalio::Converters::StorageDriverNexusInfo))
      ]
    ).void
  end
  def gather_payload_fields(message, target, fields, targets); end

  sig do
    params(
      fields: T::Array[Object],
      targets: T::Array[
        T.nilable(T.any(Temporalio::Converters::StorageDriverWorkflowInfo, Temporalio::Converters::StorageDriverNexusInfo))
      ],
      metrics: T.nilable(Temporalio::Internal::StorageOperationMetrics)
    ).void
  end
  def encode_payload_fields(fields, targets, metrics); end

  sig { params(fields: T::Array[Object], metrics: T.nilable(Temporalio::Internal::StorageOperationMetrics)).void }
  def decode_payload_fields(fields, metrics); end

  sig do
    params(
      count: Integer,
      operation: T.proc.params(index: Integer, cancellation: Temporalio::Cancellation)
        .returns(T::Array[Temporalio::Api::Common::V1::Payload])
    ).returns(T::Array[T::Array[Temporalio::Api::Common::V1::Payload]])
  end
  def run_storage_operations(count, &operation); end

  sig { params(block: T.proc.void).void }
  def run_in_background(&block); end

  sig { params(field: Object).returns(T::Enumerable[Temporalio::Api::Common::V1::Payload]) }
  def field_payloads(field); end

  sig { params(field: Object, payloads: T::Enumerable[Temporalio::Api::Common::V1::Payload]).void }
  def replace_field_payloads(field, payloads); end
end

class Temporalio::Internal::Worker::WorkflowWorker::State
  extend T::Sig

  sig { returns(T::Hash[T.nilable(String), Temporalio::Workflow::Definition::Info]) }
  attr_reader :workflow_definitions

  sig { returns(Temporalio::Internal::Bridge::Worker) }
  attr_reader :bridge_worker

  sig { returns(Logger) }
  attr_reader :logger

  sig { returns(Temporalio::Metric::Meter) }
  attr_reader :metric_meter

  sig { returns(Temporalio::Converters::DataConverter) }
  attr_reader :data_converter

  sig { returns(T.nilable(Float)) }
  attr_reader :deadlock_timeout

  sig { returns(T::Hash[String, Object]) }
  attr_reader :illegal_calls

  sig { returns(String) }
  attr_reader :namespace

  sig { returns(String) }
  attr_reader :task_queue

  sig { returns(T::Boolean) }
  attr_reader :disable_eager_activity_execution

  sig { returns(T::Array[Temporalio::Worker::Interceptor::Workflow]) }
  attr_reader :workflow_interceptors

  sig { returns(T::Array[T.class_of(Exception)]) }
  attr_reader :workflow_failure_exception_types

  sig { returns(T::Boolean) }
  attr_reader :unsafe_workflow_io_enabled

  sig { returns(T.nilable(T.proc.params(input: Temporalio::Worker::PatchActivationInput).returns(T::Boolean))) }
  attr_reader :patch_activation_callback

  sig { returns(T.proc.params(arg0: String).void) }
  attr_reader :assert_valid_local_activity

  sig { params(on_eviction: T.proc.params(arg0: String, arg1: Object).void).returns(T.proc.params(arg0: String, arg1: Object).void) }
  attr_writer :on_eviction

  sig do
    params(
      workflow_definitions: T::Hash[T.nilable(String), Temporalio::Workflow::Definition::Info],
      bridge_worker: Temporalio::Internal::Bridge::Worker,
      logger: Logger,
      metric_meter: Temporalio::Metric::Meter,
      data_converter: Temporalio::Converters::DataConverter,
      deadlock_timeout: T.nilable(Float),
      illegal_calls: T::Hash[String, Object],
      namespace: String,
      task_queue: String,
      disable_eager_activity_execution: T::Boolean,
      workflow_interceptors: T::Array[Temporalio::Worker::Interceptor::Workflow],
      workflow_failure_exception_types: T::Array[T.class_of(Exception)],
      unsafe_workflow_io_enabled: T::Boolean,
      patch_activation_callback: T.nilable(T.proc.params(input: Temporalio::Worker::PatchActivationInput).returns(T::Boolean)),
      assert_valid_local_activity: T.proc.params(arg0: String).void
    ).void
  end
  def initialize(
    workflow_definitions:,
    bridge_worker:,
    logger:,
    metric_meter:,
    data_converter:,
    deadlock_timeout:,
    illegal_calls:,
    namespace:,
    task_queue:,
    disable_eager_activity_execution:,
    workflow_interceptors:,
    workflow_failure_exception_types:,
    unsafe_workflow_io_enabled:,
    patch_activation_callback:,
    assert_valid_local_activity:
  ); end

  sig do
    type_parameters(:T)
      .params(run_id: String, block: T.proc.returns(T.type_parameter(:T)))
      .returns(T.type_parameter(:T))
  end
  def get_or_create_running_workflow(run_id, &block); end

  sig { params(run_id: String).returns(T.nilable(Temporalio::Workflow::Info)) }
  def running_workflow_info(run_id); end

  sig { params(run_id: String, cache_remove_job: Object).void }
  def evict_running_workflow(run_id, cache_remove_job); end

  sig { void }
  def evict_all; end
end
