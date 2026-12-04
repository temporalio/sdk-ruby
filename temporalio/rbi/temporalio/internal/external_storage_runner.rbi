# typed: true

class Temporalio::Internal::ExternalStorageRunner
  extend T::Sig

  sig do
    params(
      storage: T.nilable(Temporalio::Converters::ExternalStorage),
      namespace: T.nilable(String),
      payload_cache: T.nilable(Temporalio::Internal::NamespacedPayloadCache),
      clock: T.proc.returns(Float)
    ).void
  end
  def initialize(storage, namespace:, payload_cache:, clock: T.unsafe(nil)); end

  sig do
    params(
      payloads: T::Array[Temporalio::Api::Common::V1::Payload],
      target: T.nilable(
        T.any(
          Temporalio::Converters::StorageDriverWorkflowInfo,
          Temporalio::Converters::StorageDriverActivityInfo,
          Temporalio::Converters::StorageDriverNexusInfo
        )
      ),
      metrics: T.nilable(Temporalio::Internal::StorageOperationMetrics),
      cancellation: Temporalio::Cancellation
    ).returns(T::Array[Temporalio::Api::Common::V1::Payload])
  end
  def store(payloads, target: nil, metrics: nil, cancellation: T.unsafe(nil)); end

  sig do
    params(
      payloads: T::Array[Temporalio::Api::Common::V1::Payload],
      metrics: T.nilable(Temporalio::Internal::StorageOperationMetrics),
      cancellation: Temporalio::Cancellation
    ).returns(T::Array[Temporalio::Api::Common::V1::Payload])
  end
  def retrieve(payloads, metrics: nil, cancellation: T.unsafe(nil)); end
end
