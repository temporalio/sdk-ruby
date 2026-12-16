# typed: true

class Temporalio::Converters::StorageDriverSelectContext < ::Data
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
      namespace: T.nilable(String)
    ).void
  end
  def initialize(target:, cancellation:, namespace: nil); end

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

  sig { returns(T.nilable(String)) }
  def namespace; end

  class << self
    sig { params(args: T.untyped).returns(Temporalio::Converters::StorageDriverSelectContext) }
    def [](*args); end

    sig { returns(T::Array[Symbol]) }
    def members; end

    sig { params(args: T.untyped).returns(Temporalio::Converters::StorageDriverSelectContext) }
    def new(*args); end
  end
end
