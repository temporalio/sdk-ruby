# typed: true

class Temporalio::Internal::ExternalStorageRunner
  extend T::Sig

  sig do
    params(
      storage: T.nilable(Temporalio::Converters::ExternalStorage),
      namespace: T.nilable(String),
      payload_cache: T.nilable(Temporalio::Converters::PayloadCache)
    ).void
  end
  def initialize(storage, namespace:, payload_cache:); end

  sig do
    params(payloads: T::Array[Temporalio::Api::Common::V1::Payload])
      .returns(T::Array[Temporalio::Api::Common::V1::Payload])
  end
  def store(payloads); end

  sig do
    params(payloads: T::Array[Temporalio::Api::Common::V1::Payload])
      .returns(T::Array[Temporalio::Api::Common::V1::Payload])
  end
  def retrieve(payloads); end
end
