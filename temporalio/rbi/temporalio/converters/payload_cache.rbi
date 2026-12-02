# typed: true

class Temporalio::Converters::PayloadCache
  extend T::Sig

  sig { params(key: String).returns(T.nilable(Temporalio::Api::Common::V1::Payload)) }
  def get(key); end

  sig { params(key: String, payload: Temporalio::Api::Common::V1::Payload).returns(T::Boolean) }
  def set(key, payload); end
end
