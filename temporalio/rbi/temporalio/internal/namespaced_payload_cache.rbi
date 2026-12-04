# typed: true

class Temporalio::Internal::NamespacedPayloadCache < Data
  sig { returns(Temporalio::Converters::PayloadCache) }
  def cache; end

  sig { returns(String) }
  def namespace; end

  class << self
    sig { params(args: T.untyped).returns(Temporalio::Internal::NamespacedPayloadCache) }
    def new(*args); end
  end
end
