# typed: true

class Temporalio::Converters::StorageDriverNexusInfo < ::Data
  sig do
    params(
      endpoint: T.nilable(String),
      service: T.nilable(String),
      operation: T.nilable(String)
    ).void
  end
  def initialize(endpoint: T.unsafe(nil), service: T.unsafe(nil), operation: T.unsafe(nil)); end

  sig { returns(T.nilable(String)) }
  def endpoint; end

  sig { returns(T.nilable(String)) }
  def service; end

  sig { returns(T.nilable(String)) }
  def operation; end

  class << self
    sig { params(args: T.untyped).returns(Temporalio::Converters::StorageDriverNexusInfo) }
    def [](*args); end

    sig { returns(T::Array[Symbol]) }
    def members; end

    sig { params(args: T.untyped).returns(Temporalio::Converters::StorageDriverNexusInfo) }
    def new(*args); end
  end
end
