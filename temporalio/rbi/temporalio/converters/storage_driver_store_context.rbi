# typed: true

class Temporalio::Converters::StorageDriverStoreContext < ::Data
  sig do
    params(
      target: T.nilable(
        T.any(
          Temporalio::Converters::StorageDriverWorkflowInfo,
          Temporalio::Converters::StorageDriverActivityInfo,
          Temporalio::Converters::StorageDriverNexusInfo
        )
      ),
      cancellation: Temporalio::Cancellation,
      limiter: Temporalio::Converters::StorageDriverLimiter,
      namespace: T.nilable(String)
    ).void
  end
  def initialize(target:, cancellation:, limiter: T.unsafe(nil), namespace: nil); end

  sig do
    returns(
      T.nilable(
        T.any(
          Temporalio::Converters::StorageDriverWorkflowInfo,
          Temporalio::Converters::StorageDriverActivityInfo,
          Temporalio::Converters::StorageDriverNexusInfo
        )
      )
    )
  end
  def target; end

  sig { returns(Temporalio::Cancellation) }
  def cancellation; end

  sig { returns(Temporalio::Converters::StorageDriverLimiter) }
  def limiter; end

  sig { returns(T.nilable(String)) }
  def namespace; end

  class << self
    sig { params(args: T.untyped).returns(Temporalio::Converters::StorageDriverStoreContext) }
    def [](*args); end

    sig { returns(T::Array[Symbol]) }
    def members; end

    sig { params(args: T.untyped).returns(Temporalio::Converters::StorageDriverStoreContext) }
    def new(*args); end
  end
end
