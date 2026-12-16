# typed: true

class Temporalio::Converters::DataConverter
  extend T::Sig

  sig { returns(Temporalio::Converters::PayloadConverter) }
  attr_reader :payload_converter

  sig { returns(Temporalio::Converters::FailureConverter) }
  attr_reader :failure_converter

  sig { returns(T.nilable(Temporalio::Converters::PayloadCodec)) }
  attr_reader :payload_codec

  sig { returns(T.nilable(Temporalio::Converters::ExternalStorage)) }
  attr_reader :external_storage

  sig { returns(Temporalio::Converters::DataConverter) }
  def self.default; end

  sig do
    params(
      payload_converter: Temporalio::Converters::PayloadConverter,
      failure_converter: Temporalio::Converters::FailureConverter,
      payload_codec: T.nilable(Temporalio::Converters::PayloadCodec),
      external_storage: T.nilable(Temporalio::Converters::ExternalStorage)
    ).void
  end
  def initialize(
    payload_converter: T.unsafe(nil),
    failure_converter: T.unsafe(nil),
    payload_codec: T.unsafe(nil),
    external_storage: T.unsafe(nil)
  ); end

  sig do
    params(
      namespace: T.nilable(String),
      target: T.nilable(
        T.any(
          Temporalio::Converters::StorageDriverWorkflowInfo,
          Temporalio::Converters::StorageDriverActivityInfo,
          Temporalio::Converters::StorageDriverNexusInfo
        )
      )
    ).returns(Temporalio::Converters::DataConverter)
  end
  def _with_storage_target(namespace:, target:); end

  sig { returns(Temporalio::Converters::DataConverter) }
  def _without_storage; end

  sig do
    params(payloads: T::Array[Temporalio::Api::Common::V1::Payload])
      .returns(T::Array[Temporalio::Api::Common::V1::Payload])
  end
  def _store_encoded(payloads); end

  sig { params(value: T.nilable(Object), hint: T.nilable(Object)).returns(Temporalio::Api::Common::V1::Payload) }
  def to_payload(value, hint: T.unsafe(nil)); end

  sig { params(values: T::Array[T.nilable(Object)], hints: T.nilable(T::Array[Object])).returns(Temporalio::Api::Common::V1::Payloads) }
  def to_payloads(values, hints: T.unsafe(nil)); end

  sig { params(payload: Temporalio::Api::Common::V1::Payload, hint: T.nilable(Object)).returns(T.nilable(Object)) }
  def from_payload(payload, hint: T.unsafe(nil)); end

  sig { params(payloads: T.nilable(Temporalio::Api::Common::V1::Payloads), hints: T.nilable(T::Array[Object])).returns(T::Array[T.nilable(Object)]) }
  def from_payloads(payloads, hints: T.unsafe(nil)); end

  sig { params(error: Exception).returns(Temporalio::Api::Failure::V1::Failure) }
  def to_failure(error); end

  sig { params(failure: Temporalio::Api::Failure::V1::Failure).returns(Exception) }
  def from_failure(failure); end

  private

  sig do
    params(
      external_storage: T.nilable(Temporalio::Converters::ExternalStorage),
      namespace: T.nilable(String),
      target: T.nilable(
        T.any(
          Temporalio::Converters::StorageDriverWorkflowInfo,
          Temporalio::Converters::StorageDriverActivityInfo,
          Temporalio::Converters::StorageDriverNexusInfo
        )
      )
    ).void
  end
  def set_storage(external_storage, namespace:, target:); end

  sig do
    params(payloads: T::Array[Temporalio::Api::Common::V1::Payload])
      .returns(T::Array[Temporalio::Api::Common::V1::Payload])
  end
  def encode_references(payloads); end
end
