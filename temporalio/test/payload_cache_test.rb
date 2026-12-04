# frozen_string_literal: true

require 'temporalio/api'
require 'temporalio/converters/in_memory_payload_cache'
require 'temporalio/internal/external_storage_references'
require 'test'

class PayloadCacheTest < Test
  Cache = Temporalio::Converters::InMemoryPayloadCache
  References = Temporalio::Internal::ExternalStorageReferences

  def test_get_misses_unknown_key
    assert_nil Cache.new.get('missing')
  end

  def test_get_returns_equal_but_distinct_payload
    cache = Cache.new
    original = payload('a')

    assert cache.set('k', original)
    first = cache.get('k')

    assert_equal original, first
    refute_same original, first
    refute_same first, cache.get('k')
  end

  def test_mutating_set_or_returned_payload_does_not_change_entry
    cache = Cache.new
    original = payload('a')
    cache.set('k', original)

    original.data = 'changed'
    cache.get('k')&.data = 'changed'

    assert_equal payload('a'), cache.get('k')
  end

  def test_evicts_least_recently_used_by_entries
    cache = Cache.new(max_entries: 2)
    cache.set('a', payload('a'))
    cache.set('b', payload('b'))
    cache.get('a')
    cache.set('c', payload('c'))

    assert_nil cache.get('b')
    assert_equal payload('a'), cache.get('a')
    assert_equal payload('c'), cache.get('c')
  end

  def test_evicts_least_recently_used_by_bytes
    size = payload('a').to_proto.bytesize
    cache = Cache.new(max_total_bytes: size * 2)
    cache.set('a', payload('a'))
    cache.set('b', payload('b'))
    cache.get('a')
    cache.set('c', payload('c'))

    assert_nil cache.get('b')
    assert_equal payload('a'), cache.get('a')
    assert_equal payload('c'), cache.get('c')
  end

  def test_replacing_a_key_does_not_count_its_bytes_twice
    size = payload('a').to_proto.bytesize
    cache = Cache.new(max_total_bytes: size * 2)
    cache.set('a', payload('a'))
    cache.set('a', payload('b'))
    cache.set('c', payload('c'))

    assert_equal payload('b'), cache.get('a')
    assert_equal payload('c'), cache.get('c')
  end

  def test_declines_payload_larger_than_byte_limit
    size = payload('a').to_proto.bytesize
    cache = Cache.new(max_total_bytes: size - 1)

    refute cache.set('a', payload('a'))
    assert_nil cache.get('a')
  end

  def test_zero_entries_declines_everything
    cache = Cache.new(max_entries: 0)

    refute cache.set('a', payload('a'))
    assert_nil cache.get('a')
  end

  def test_invalid_limits_rejected
    block = proc do
      [-1, 1.5, nil, '10'].each do |value|
        assert_raises(ArgumentError) { Cache.new(max_total_bytes: value) }
        assert_raises(ArgumentError) { Cache.new(max_entries: value) }
      end
    end
    if defined?(SigApplicator)
      SigApplicator.suppress_errors { block.call }
    else
      block.call
    end
  end

  def test_concurrent_use_keeps_limits
    size = payload('a').to_proto.bytesize
    cache = Cache.new(max_total_bytes: size * 5, max_entries: 3)
    threads = Array.new(8) do |thread_index|
      Thread.new do
        200.times do |i|
          key = "#{thread_index}-#{i % 10}"
          cache.set(key, payload('a'))
          cache.get(key)
        end
      end
    end
    threads.each(&:join)

    present = 8.times.sum { |thread_index| 10.times.count { |i| cache.get("#{thread_index}-#{i}") } }
    assert_operator present, :<=, 3
    assert cache.set('last', payload('a'))
    assert_equal payload('a'), cache.get('last')
  end

  def test_cache_key_format
    assert_equal 'v0/temporal/extstore/5:my-ns6:aws-s36:bucket3:abc3:key1:1',
                 cache_key('aws-s3', { 'bucket' => 'abc', 'key' => '1' })
    assert_equal 'v0/temporal/extstore/5:my-ns1:d1:k2:é', cache_key('d', { 'k' => 'é' })
    assert_equal "v0/temporal/extstore/5:my-ns1:d3:！1:a4:\u{1D11E}1:b",
                 cache_key('d', { "\u{1D11E}" => 'b', '！' => 'a' })
  end

  def test_cache_key_does_not_depend_on_claim_order
    first = cache_key('s3', { 'bucket' => 'abc', 'key' => '1' })

    assert_equal first, cache_key('s3', { 'key' => '1', 'bucket' => 'abc' })
    refute_equal first, cache_key('gcs', { 'bucket' => 'abc', 'key' => '1' })
    refute_equal first, cache_key('s3', { 'bucket' => 'abc', 'key' => '2' })
    refute_equal cache_key('s3', { 'a' => '1:b1:2' }), cache_key('s3', { 'a' => '1', 'b' => '2' })
  end

  def test_cache_key_depends_on_namespace
    refute_equal References.cache_key(namespace: 'ns-a', driver_name: 's3', claim_data: { 'key' => '1' }),
                 References.cache_key(namespace: 'ns-b', driver_name: 's3', claim_data: { 'key' => '1' })
  end

  private

  def cache_key(driver_name, claim_data)
    References.cache_key(namespace: 'my-ns', driver_name:, claim_data:)
  end

  def payload(value)
    Temporalio::Api::Common::V1::Payload.new(metadata: { 'encoding' => 'json/plain' }, data: "\"#{value}\"")
  end
end
