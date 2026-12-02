# frozen_string_literal: true

require 'temporalio/converters/payload_cache'
require 'temporalio/error'

module Temporalio
  module Internal
    # Payload cache that records hit and rejection metrics for a client or worker before delegating to the cache it
    # wraps.
    #
    # @!visibility private
    class MetricsPayloadCache < Converters::PayloadCache
      # @param cache [Converters::PayloadCache] Cache to delegate to.
      # @param metric_meter [Metric::Meter] Meter to record on.
      # @param metric_prefix [String] Prefix for metric names, the same one Core puts on the metrics it defines.
      def initialize(cache, metric_meter:, metric_prefix:)
        super()
        @cache = cache
        @lookup_hit_counter = metric_meter.create_metric(
          :counter, "#{metric_prefix}payload_cache_lookup_hit",
          description: 'Payload cache lookups that returned a payload'
        )
        @lookup_hit_bytes_counter = metric_meter.create_metric(
          :counter, "#{metric_prefix}payload_cache_lookup_hit_bytes",
          description: 'Total payload bytes returned by cache lookups', unit: 'By'
        )
        @rejection_counter = metric_meter.create_metric(
          :counter, "#{metric_prefix}payload_cache_rejection",
          description: 'Payloads the cache declined to store, tagged by reason'
        )
      end

      # (see Converters::PayloadCache#get)
      def get(key)
        payload = @cache.get(key)
        if payload
          @lookup_hit_counter.record(1)
          @lookup_hit_bytes_counter.record(payload.to_proto.bytesize)
        end
        payload
      end

      # (see Converters::PayloadCache#set)
      def set(key, payload)
        accepted = @cache.set(key, payload)
        @rejection_counter.record(1, additional_attributes: { reason: 'declined' }) unless accepted
        accepted
      rescue Error::CanceledError
        raise
      rescue StandardError
        @rejection_counter.record(1, additional_attributes: { reason: 'error' })
        raise
      end
    end
  end
end
