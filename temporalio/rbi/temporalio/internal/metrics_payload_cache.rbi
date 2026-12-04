# typed: true

class Temporalio::Internal::MetricsPayloadCache < Temporalio::Converters::PayloadCache
  extend T::Sig

  sig do
    params(
      cache: Temporalio::Converters::PayloadCache,
      metric_meter: Temporalio::Metric::Meter,
      metric_prefix: String
    ).void
  end
  def initialize(cache, metric_meter:, metric_prefix:); end
end
