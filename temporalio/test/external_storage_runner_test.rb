# frozen_string_literal: true

require 'in_memory_storage_driver'
require 'recording_payload_cache'
require 'temporalio/converters/external_storage'
require 'temporalio/converters/in_memory_payload_cache'
require 'temporalio/error'
require 'temporalio/internal/external_storage_references'
require 'temporalio/internal/external_storage_runner'
require 'test'

class ExternalStorageRunnerTest < Test
  Runner = Temporalio::Internal::ExternalStorageRunner
  References = Temporalio::Internal::ExternalStorageReferences

  def test_store_replaces_only_payloads_at_or_above_threshold
    driver = InMemoryStorageDriver.new
    small = payload('a')
    at_threshold = payload('bb')
    threshold = at_threshold.to_proto.bytesize
    runner = Runner.new(storage(driver, payload_size_threshold: threshold), namespace: nil, payload_cache: nil)

    stored = runner.store([small, at_threshold])

    assert_same small, stored[0]
    assert References.reference?(stored[1])
    assert_equal threshold, stored[1].external_payloads.first.size_bytes
    assert_equal 'mem', References.parse_reference(stored[1]).driver_name
  end

  def test_store_then_retrieve_returns_original_payloads_in_one_batch
    driver = InMemoryStorageDriver.new
    runner = Runner.new(storage(driver), namespace: nil, payload_cache: nil)
    originals = [payload('a'), payload('b'), payload('c')]

    stored = runner.store(originals)
    retrieved = runner.retrieve(stored)

    assert_equal originals, retrieved
    assert_equal([3], driver.store_calls.map { |_, count| count })
    assert_equal [3], driver.retrieve_calls
  end

  def test_store_sends_one_batch_to_each_selected_driver
    one = InMemoryStorageDriver.new(name: 'one')
    two = InMemoryStorageDriver.new(name: 'two')
    runner = Runner.new(Temporalio::Converters::ExternalStorage.new(
                          drivers: [one, two],
                          driver_selector: ->(_context, payload) { payload.data == '"a"' ? one : two },
                          payload_size_threshold: 0
                        ), namespace: nil, payload_cache: nil)

    stored = runner.store([payload('a'), payload('b'), payload('c')])

    assert_equal(%w[one two two], stored.map { |p| References.parse_reference(p).driver_name })
    assert_equal([1], one.store_calls.map { |_, count| count })
    assert_equal([2], two.store_calls.map { |_, count| count })
  end

  def test_store_gives_selector_and_driver_the_namespace
    driver = InMemoryStorageDriver.new
    select_contexts = []
    runner = Runner.new(Temporalio::Converters::ExternalStorage.new(
                          drivers: [driver],
                          driver_selector: lambda { |context, _payload|
                            select_contexts << context
                            driver
                          },
                          payload_size_threshold: 0
                        ), namespace: 'my-namespace', payload_cache: nil)

    runner.store([payload('a')])

    assert_equal ['my-namespace'], select_contexts.map(&:namespace)
    assert_equal(['my-namespace'], driver.store_calls.map { |context, _size| context.namespace })
  end

  def test_store_keeps_payload_inline_when_selector_returns_nil
    driver = InMemoryStorageDriver.new
    runner = Runner.new(Temporalio::Converters::ExternalStorage.new(
                          drivers: [driver], driver_selector: ->(_context, _payload) {}, payload_size_threshold: 0
                        ), namespace: nil, payload_cache: nil)
    original = payload('a')

    assert_same original, runner.store([original]).first
    assert_empty driver.store_calls
  end

  def test_store_raises_when_selector_returns_unregistered_driver
    lookalike = InMemoryStorageDriver.new
    runner = Runner.new(Temporalio::Converters::ExternalStorage.new(
                          drivers: [InMemoryStorageDriver.new],
                          driver_selector: ->(_context, _payload) { lookalike },
                          payload_size_threshold: 0
                        ), namespace: nil, payload_cache: nil)

    err = assert_raises(Temporalio::Error) { runner.store([payload('a')]) }
    assert_includes err.message, 'not registered'
  end

  def test_retrieve_raises_when_reference_names_unregistered_driver
    reference = References.create_reference_payload(
      driver_name: 'missing', claim_data: { 'key' => 'k' }, original_size_bytes: 1
    )

    err = assert_raises(Temporalio::Error) { Runner.new(storage(InMemoryStorageDriver.new), namespace: nil, payload_cache: nil).retrieve([reference]) }
    assert_includes err.message, "'missing'"
  end

  def test_store_raises_when_driver_returns_wrong_number_of_claims
    driver = InMemoryStorageDriver.new
    driver.define_singleton_method(:store) { |_context, _payloads| [] }

    err = assert_raises(Temporalio::Error) { Runner.new(storage(driver), namespace: nil, payload_cache: nil).store([payload('a')]) }
    assert_includes err.message, 'given 1 item(s) but returned 0'
  end

  def test_without_storage_store_and_retrieve_leave_payloads_unchanged
    original = payload('a')
    runner = Runner.new(nil, namespace: nil, payload_cache: nil)

    assert_same original, runner.store([original]).first
    assert_same original, runner.retrieve([original]).first
  end

  def test_without_storage_retrieve_raises_on_reference
    reference = References.create_reference_payload(
      driver_name: 'mem', claim_data: { 'key' => 'k' }, original_size_bytes: 1
    )

    assert_raises(Temporalio::Error::ExternalStorageNotConfiguredError) { Runner.new(nil, namespace: nil, payload_cache: nil).retrieve([reference]) }
  end

  def test_store_writes_a_copy_of_each_stored_payload_to_the_cache
    cache = RecordingPayloadCache.new
    original = payload('a')

    stored = Runner.new(storage(InMemoryStorageDriver.new), namespace: nil, payload_cache: cache).store([original])

    key = cache_key(stored.first)
    assert_equal [key], cache.stored_keys
    kept = cache.entries.fetch(key)
    assert_equal original, kept
    refute_same original, kept
    original.data = 'changed'
    assert_equal payload('a'), cache.entries.fetch(key)
  end

  def test_retrieve_hit_skips_the_driver
    driver = InMemoryStorageDriver.new
    runner = Runner.new(storage(driver), namespace: nil, payload_cache: Temporalio::Converters::InMemoryPayloadCache.new)
    stored = runner.store([payload('a')])

    assert_equal [payload('a')], runner.retrieve(stored)
    assert_empty driver.retrieve_calls
  end

  def test_retrieve_miss_downloads_and_writes_a_copy_to_the_cache
    driver = InMemoryStorageDriver.new
    stored = Runner.new(storage(driver), namespace: nil, payload_cache: nil).store([payload('a')])
    cache = RecordingPayloadCache.new

    retrieved = Runner.new(storage(driver), namespace: nil, payload_cache: cache).retrieve(stored)

    assert_equal [payload('a')], retrieved
    assert_equal [1], driver.retrieve_calls
    key = cache_key(stored.first)
    assert_equal [key], cache.looked_up_keys
    assert_equal [key], cache.stored_keys
    retrieved.first.data = 'changed'
    assert_equal payload('a'), cache.entries.fetch(key)
  end

  def test_retrieve_partial_hit_downloads_only_misses
    driver = InMemoryStorageDriver.new
    stored = Runner.new(storage(driver), namespace: nil, payload_cache: nil).store([payload('a'), payload('b')])
    cache = Temporalio::Converters::InMemoryPayloadCache.new
    cache.set(cache_key(stored[0]), payload('a'))

    retrieved = Runner.new(storage(driver), namespace: nil, payload_cache: cache).retrieve(stored)

    assert_equal [payload('a'), payload('b')], retrieved
    assert_equal [1], driver.retrieve_calls
  end

  class LooseClaimStorageDriver < InMemoryStorageDriver
    def store(context, payloads)
      super.map do |claim|
        Temporalio::Converters::StorageDriverClaim.new(
          claim_data: { key: claim.claim_data.fetch('key'), 'note' => 'café'.encode('ISO-8859-1') } # steep:ignore
        )
      end
    end
  end

  def test_store_and_retrieve_use_the_same_key_for_loosely_typed_claims
    driver = LooseClaimStorageDriver.new
    runner = Runner.new(storage(driver), namespace: nil, payload_cache: Temporalio::Converters::InMemoryPayloadCache.new)
    block = proc do
      stored = runner.store([payload('a')])

      assert_equal [payload('a')], runner.retrieve(stored)
      assert_empty driver.retrieve_calls
    end
    if defined?(SigApplicator)
      SigApplicator.suppress_errors { block.call }
    else
      block.call
    end
  end

  def test_failing_cache_does_not_fail_store_or_retrieve
    driver = InMemoryStorageDriver.new
    cache = RecordingPayloadCache.new(
      get_error: RuntimeError.new('get failed'), set_error: RuntimeError.new('set failed')
    )
    runner = Runner.new(storage(driver), namespace: nil, payload_cache: cache)

    stored = runner.store([payload('a')])

    assert_equal [payload('a')], runner.retrieve(stored)
    assert_equal [1], driver.retrieve_calls
    assert_equal 2, cache.stored_keys.size
    assert_equal 1, cache.looked_up_keys.size
  end

  def test_cache_does_not_swallow_cancellation_or_interrupts
    driver = InMemoryStorageDriver.new
    stored = Runner.new(storage(driver), namespace: nil, payload_cache: nil).store([payload('a')])
    [Temporalio::Error::CanceledError.new('canceled'), Interrupt.new].each do |error|
      assert_raises(error.class) do
        Runner.new(storage(driver), namespace: nil, payload_cache: RecordingPayloadCache.new(get_error: error))
              .retrieve(stored)
      end
      assert_raises(error.class) do
        Runner.new(storage(driver), namespace: nil, payload_cache: RecordingPayloadCache.new(set_error: error))
              .store([payload('a')])
      end
    end
    assert_empty driver.retrieve_calls
  end

  private

  def cache_key(reference_payload)
    reference = References.parse_reference(reference_payload) || raise('Not a reference')
    References.cache_key(driver_name: reference.driver_name, claim_data: reference.claim_data.to_h)
  end

  def storage(driver, payload_size_threshold: 0)
    Temporalio::Converters::ExternalStorage.new(drivers: [driver], payload_size_threshold:)
  end

  def payload(value)
    Temporalio::Api::Common::V1::Payload.new(metadata: { 'encoding' => 'json/plain' }, data: "\"#{value}\"")
  end
end
