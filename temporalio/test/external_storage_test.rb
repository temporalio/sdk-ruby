# frozen_string_literal: true

require 'base64'
require 'base64_codec'
require 'in_memory_storage_driver'
require 'recording_storage_driver_limiter'
require 'securerandom'
require 'temporalio/cancellation'
require 'temporalio/converters/data_converter'
require 'temporalio/converters/external_storage'
require 'temporalio/converters/external_storage_concurrency'
require 'temporalio/converters/storage_driver_activity_info'
require 'temporalio/converters/storage_driver_claim'
require 'temporalio/converters/storage_driver_retrieve_context'
require 'temporalio/converters/storage_driver_select_context'
require 'temporalio/converters/storage_driver_store_context'
require 'temporalio/converters/storage_driver_workflow_info'
require 'temporalio/error'
require 'temporalio/internal/external_storage_references'
require 'temporalio/internal/external_storage_runner'
require 'test'

class ExternalStorageTest < Test
  References = Temporalio::Internal::ExternalStorageReferences

  def test_reference_payload_round_trips
    payload = References.create_reference_payload(
      driver_name: 'mem', claim_data: { 'key' => 'k' }, original_size_bytes: 385
    )

    assert References.reference?(payload)
    assert_equal 'json/protobuf', payload.metadata['encoding']
    assert_equal 'temporal.api.sdk.v1.ExternalStorageReference', payload.metadata['messageType']
    assert_equal 385, payload.external_payloads.first.size_bytes

    reference = References.parse_reference(payload)
    assert_equal 'mem', reference.driver_name
    assert_equal({ 'key' => 'k' }, reference.claim_data.to_h)
  end

  def test_ordinary_payload_is_not_a_reference
    payload = Temporalio::Api::Common::V1::Payload.new(metadata: { 'encoding' => 'json/plain' }, data: '{}')

    refute References.reference?(payload)
    assert_nil References.parse_reference(payload)
  end

  def test_reference_with_unknown_field_parses
    # A newer SDK may add fields to the reference before this one knows about them.
    payload = Temporalio::Api::Common::V1::Payload.new(
      metadata: { 'encoding' => References::ENCODING, 'messageType' => References::MESSAGE_TYPE },
      data: '{"driverName":"mem","claimData":{"k":"v"},"fieldFromANewerSdk":42}'
    )

    reference = References.parse_reference(payload)

    assert_equal 'mem', reference.driver_name
    assert_equal({ 'k' => 'v' }, reference.claim_data.to_h)
  end

  def test_reference_from_another_sdk_parses
    # Verbatim from the Go SDK's TestClaimDeserialization_OtherSdk_ProtoJSON fixture: compact and differently ordered
    # JSON, which is what another SDK actually puts on the wire.
    data = Base64.decode64(
      'eyJjbGFpbURhdGEiOnsiYnVja2V0IjoidGVzdC1idWNrZXQiLCJoYXNoX2FsZ29yaXRobSI6InNoYTI1NiIsImhhc2hfdmFsdWUi' \
      'OiI2Y2EyMmMzNDU2MGNmMzVhYzI0NDI3ZGM3NjE5YzlhYjQ3MmE4MmNmMThmMjg2ZjI3ODcxNjQ5YTJiNTYwOGM4Iiwia2V5Ijoi' \
      'djAvbnMvZGVmYXVsdC93dC9MYXJnZUlPV29ya2Zsb3cvd2kvZjFkMmE0YWMtZjhjYi00NWQzLTkwOGMtOTNhMGYzM2FiMjQ1L3Jp' \
      'L251bGwvZC9zaGEyNTYvNmNhMjJjMzQ1NjBjZjM1YWMyNDQyN2RjNzYxOWM5YWI0NzJhODJjZjE4ZjI4NmYyNzg3MTY0OWEyYjU2' \
      'MDhjOCJ9LCJkcml2ZXJOYW1lIjoiYXdzLnMzZHJpdmVyIn0='
    )
    payload = Temporalio::Api::Common::V1::Payload.new(
      metadata: { 'encoding' => 'json/protobuf', 'messageType' => References::MESSAGE_TYPE },
      data:
    )

    reference = References.parse_reference(payload)

    assert_equal 'aws.s3driver', reference.driver_name
    assert_equal 'test-bucket', reference.claim_data['bucket']
    assert_equal 4, reference.claim_data.size
  end

  def test_single_driver_synthesizes_selector
    driver = InMemoryStorageDriver.new
    storage = Temporalio::Converters::ExternalStorage.new(drivers: [driver])

    assert_equal 256 * 1024, storage.payload_size_threshold
    assert_same driver, storage.driver_selector.call(select_context, payload('x'))
    assert_same driver, storage.driver('mem')
    assert_nil storage.driver('missing')
  end

  def test_mutating_the_given_driver_array_does_not_affect_storage
    driver = InMemoryStorageDriver.new
    drivers = [driver]
    storage = Temporalio::Converters::ExternalStorage.new(drivers:)

    drivers << InMemoryStorageDriver.new(name: 'added')
    drivers.clear

    assert_same driver, storage.drivers.first
    assert_same driver, storage.driver_selector.call(select_context, payload('x'))
    assert_nil storage.driver('added')
  end

  def test_drivers_is_frozen
    storage = Temporalio::Converters::ExternalStorage.new(drivers: [InMemoryStorageDriver.new])

    assert_predicate storage.drivers, :frozen?
    assert_raises(FrozenError) { storage.drivers << InMemoryStorageDriver.new(name: 'added') }
  end

  def test_no_drivers_rejected
    err = assert_raises(ArgumentError) { Temporalio::Converters::ExternalStorage.new(drivers: []) }
    assert_includes err.message, 'At least one driver'
  end

  def test_empty_driver_name_rejected
    err = assert_raises(ArgumentError) do
      Temporalio::Converters::ExternalStorage.new(drivers: [InMemoryStorageDriver.new(name: '')])
    end
    assert_includes err.message, 'must be a non-empty String'
  end

  def test_symbol_driver_name_rejected
    # A Symbol passes a bare empty? check but cannot be looked up by String or written to the proto.
    err = assert_raises(ArgumentError) do
      Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new(name: :mem)] # steep:ignore ArgumentTypeMismatch
      )
    end
    assert_includes err.message, 'must be a non-empty String'
  end

  def test_driver_without_type_rejected
    driver_class = Class.new(Temporalio::Converters::StorageDriver) do
      def name = 'untyped'
    end
    err = assert_raises(NotImplementedError) do
      Temporalio::Converters::ExternalStorage.new(drivers: [driver_class.new])
    end
    assert_includes err.message, 'must implement #type'
  end

  def test_non_string_driver_type_rejected
    err = assert_raises(ArgumentError) do
      Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new(type: nil)] # steep:ignore ArgumentTypeMismatch
      )
    end
    assert_includes err.message, "Driver 'mem' type must be a String"
  end

  def test_duplicate_driver_names_rejected
    err = assert_raises(ArgumentError) do
      Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new(name: 'dup'), InMemoryStorageDriver.new(name: 'dup')],
        driver_selector: ->(_context, _payload) {}
      )
    end
    assert_includes err.message, "name 'dup'"
  end

  def test_multiple_drivers_require_selector
    err = assert_raises(ArgumentError) do
      Temporalio::Converters::ExternalStorage.new(
        drivers: [InMemoryStorageDriver.new(name: 'a'), InMemoryStorageDriver.new(name: 'b')]
      )
    end
    assert_includes err.message, 'driver_selector is required'
  end

  def test_negative_threshold_rejected
    err = assert_raises(ArgumentError) do
      Temporalio::Converters::ExternalStorage.new(drivers: [InMemoryStorageDriver.new], payload_size_threshold: -1)
    end
    assert_includes err.message, 'non-negative Integer'
  end

  def test_non_integer_threshold_rejected
    block = proc do
      [nil, '256', 256.0].each do |value|
        err = assert_raises(ArgumentError) do
          Temporalio::Converters::ExternalStorage.new(
            drivers: [InMemoryStorageDriver.new], payload_size_threshold: value # steep:ignore
          )
        end
        assert_includes err.message, 'non-negative Integer'
      end
    end
    # Passing the wrong type is the point of this test, so the runtime signature check must not record it.
    if defined?(SigApplicator)
      SigApplicator.suppress_errors { block.call }
    else
      block.call
    end
  end

  def test_default_concurrency_matches_the_other_sdks
    concurrency = Temporalio::Converters::ExternalStorageConcurrency.new

    assert_equal 64, concurrency.max_driver_operations
    assert_equal 8, concurrency.max_operations_per_message
  end

  def test_concurrency_budgets_must_be_positive
    block = proc do
      [0, -1, nil, '8', 8.0].each do |value|
        assert_raises(ArgumentError) do
          Temporalio::Converters::ExternalStorageConcurrency.new(max_driver_operations: value) # steep:ignore
        end
        assert_raises(ArgumentError) do
          Temporalio::Converters::ExternalStorageConcurrency.new(max_operations_per_message: value) # steep:ignore
        end
      end
    end
    # Passing the wrong type is the point of this test, so the runtime signature check must not record it.
    if defined?(SigApplicator)
      SigApplicator.suppress_errors { block.call }
    else
      block.call
    end
  end

  def test_limiter_holds_a_permit_around_the_block_and_records_the_item
    recording = RecordingStorageDriverLimiter.new
    item = payload('x')

    result = recording.permit(item) { :done }

    assert_equal :done, result
    assert_equal [item], recording.items
  end

  def test_contexts_built_without_a_limiter_grant_every_permit
    store_context = Temporalio::Converters::StorageDriverStoreContext.new(target: nil, cancellation:)
    retrieve_context = Temporalio::Converters::StorageDriverRetrieveContext.new(cancellation:)
    claim = Temporalio::Converters::StorageDriverClaim.new(claim_data: {})

    assert_equal :stored, store_context.limiter.permit(payload('x')) { :stored }
    assert_equal :retrieved, retrieve_context.limiter.permit(claim) { :retrieved }
  end

  def test_zero_threshold_allowed
    # Zero offloads every payload rather than disabling offload.
    storage = Temporalio::Converters::ExternalStorage.new(
      drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
    )

    assert_equal 0, storage.payload_size_threshold
  end

  def test_selector_may_decline
    storage = Temporalio::Converters::ExternalStorage.new(
      drivers: [InMemoryStorageDriver.new], driver_selector: ->(_context, _payload) {}
    )

    assert_nil storage.driver_selector.call(select_context, payload('x'))
  end

  def test_driver_store_and_retrieve_round_trip
    driver = InMemoryStorageDriver.new
    payloads = [payload('one'), payload('two')]

    claims = driver.store(store_context, payloads)
    retrieve_context = Temporalio::Converters::StorageDriverRetrieveContext.new(cancellation:, limiter:)
    restored = driver.retrieve(retrieve_context, claims)

    assert_equal 2, claims.size
    assert_equal payloads, restored
  end

  def test_claims_with_equal_content_are_equal
    first = Temporalio::Converters::StorageDriverClaim.new(claim_data: { 'a' => '1', 'b' => '2' })
    second = Temporalio::Converters::StorageDriverClaim.new(claim_data: { 'b' => '2', 'a' => '1' })

    assert_equal first, second
    assert_equal first.hash, second.hash
    assert first.eql?(second)
  end

  def test_mutating_the_given_claim_data_does_not_affect_the_claim
    value = +'my-bucket'
    claim = Temporalio::Converters::StorageDriverClaim.new(claim_data: { 'bucket' => value })
    hash_before = claim.hash

    value << '-tampered'

    assert_equal 'my-bucket', claim.claim_data.fetch('bucket')
    assert_equal hash_before, claim.hash
    assert_predicate claim.claim_data, :frozen?
    assert_raises(FrozenError) { claim.claim_data.fetch('bucket') << 'x' }
  end

  def test_claims_with_different_content_are_not_equal
    claim = Temporalio::Converters::StorageDriverClaim.new(claim_data: { 'key' => 'k' })

    refute_equal claim, Temporalio::Converters::StorageDriverClaim.new(claim_data: { 'key' => 'other' })
    refute_equal claim, Temporalio::Converters::StorageDriverClaim.new(claim_data: { 'another' => 'k' })
    refute_equal claim, Temporalio::Converters::StorageDriverClaim.new(claim_data: { 'key' => 'k', 'x' => 'y' })
    refute_equal claim, 'not a claim'
  end

  def test_target_info_shapes
    workflow = Temporalio::Converters::StorageDriverWorkflowInfo.new(namespace: 'ns', id: 'wf', run_id: 'r',
                                                                     type: 'T')
    activity = Temporalio::Converters::StorageDriverActivityInfo.new(namespace: 'ns')

    assert_equal %w[ns wf r T], [workflow.namespace, workflow.id, workflow.run_id, workflow.type]
    assert_equal 'ns', activity.namespace
    assert_nil activity.id
    assert_nil activity.run_id
    assert_nil activity.type
  end

  def test_not_configured_error_names_its_code
    err = Temporalio::Error::ExternalStorageNotConfiguredError.new

    assert_includes err.message, 'TMPRL1105'
  end

  def test_decode_references_decodes_marked_reference_and_keeps_its_size
    reference = References.create_reference_payload(
      driver_name: 'mem', claim_data: { 'key' => 'k' }, original_size_bytes: 385
    )
    ordinary = payload('"ordinary"')

    decoded = References.decode_references(
      [encoded_reference(reference), ordinary], payload_codec: Base64Codec.new
    )

    assert_equal reference, decoded[0]
    assert_same ordinary, decoded[1]
  end

  def test_decode_references_raises_when_marked_payload_decodes_to_something_else
    assert_raises(Temporalio::Error::ExternalStorageReferenceDecodeError) do
      References.decode_references(
        [encoded_reference(payload('"not a reference"'))], payload_codec: Base64Codec.new
      )
    end
  end

  def test_decode_references_keeps_marked_reference_the_codec_passes_through
    reference = References.create_reference_payload(
      driver_name: 'mem', claim_data: { 'key' => 'k' }, original_size_bytes: 385
    )
    reference.metadata[References::MARKER_KEY] = 'true'
    ordinary = payload('"ordinary"')

    decoded = References.decode_references(
      [reference, ordinary], payload_codec: Base64Codec.new(pass_through_other_encodings: true)
    )

    assert_equal reference, decoded[0]
    assert_same ordinary, decoded[1]
  end

  def test_decode_references_without_codec_returns_payloads_unchanged
    encoded = encoded_reference(
      References.create_reference_payload(driver_name: 'mem', claim_data: {}, original_size_bytes: 1)
    )

    assert_same encoded, References.decode_references([encoded], payload_codec: nil).first
  end

  def test_data_converter_reads_encoded_reference
    driver = InMemoryStorageDriver.new
    storage = Temporalio::Converters::ExternalStorage.new(drivers: [driver], payload_size_threshold: 0)
    codec = Base64Codec.new
    stored = Temporalio::Converters::DataConverter.new(payload_codec: codec).to_payload('stored-value')
    reference = Temporalio::Internal::ExternalStorageRunner.new(storage, namespace: nil, payload_cache: nil)
                                                           .store([stored]).first
    converter = Temporalio::Converters::DataConverter.new(payload_codec: codec, external_storage: storage)

    assert_equal 'stored-value', converter.from_payload(encoded_reference(reference))
    assert_equal ['stored-value'], converter.from_payloads(
      Temporalio::Api::Common::V1::Payloads.new(payloads: [encoded_reference(reference)])
    )
  end

  def test_encode_references_encodes_and_marks_reference_and_keeps_its_size
    reference = References.create_reference_payload(
      driver_name: 'mem', claim_data: { 'key' => 'k' }, original_size_bytes: 385
    )
    ordinary = payload('"ordinary"')

    encoded = References.encode_references([reference, ordinary], payload_codec: Base64Codec.new)

    assert References.marked_reference?(encoded[0])
    assert_equal 'test/base64', encoded[0].metadata['encoding']
    assert_equal reference.external_payloads.to_a, encoded[0].external_payloads.to_a
    assert_same ordinary, encoded[1]
    assert_equal [reference], References.decode_references([encoded[0]], payload_codec: Base64Codec.new)
  end

  def test_encode_references_without_codec_only_marks_references
    reference = References.create_reference_payload(
      driver_name: 'mem', claim_data: { 'key' => 'k' }, original_size_bytes: 385
    )

    marked = References.encode_references([reference], payload_codec: nil).first

    assert References.marked_reference?(marked)
    assert References.reference?(marked)
    assert_equal reference.data, marked.data
    assert_equal reference.external_payloads.to_a, marked.external_payloads.to_a
    refute References.marked_reference?(reference)
  end

  def test_encode_references_leaves_marked_references_alone
    marked = References.encode_references(
      [References.create_reference_payload(driver_name: 'mem', claim_data: {}, original_size_bytes: 1)],
      payload_codec: nil
    ).first

    assert_same marked, References.encode_references([marked], payload_codec: Base64Codec.new).first
  end

  def test_encode_references_fails_as_a_codec_error_when_codec_returns_other_than_one_payload
    duplicating = Class.new(Temporalio::Converters::PayloadCodec) do
      def encode(payloads) = payloads + payloads
      def decode(payloads) = payloads
    end.new
    reference = References.create_reference_payload(driver_name: 'mem', claim_data: {}, original_size_bytes: 1)

    err = assert_raises(RuntimeError) { References.encode_references([reference], payload_codec: duplicating) }
    refute_kind_of Temporalio::Error::ExternalStorageError, err
  end

  def test_data_converter_writes_plain_references_when_disabled
    storage = Temporalio::Converters::ExternalStorage.new(drivers: [InMemoryStorageDriver.new],
                                                          payload_size_threshold: 0)
    storage._encode_references = false
    converter = Temporalio::Converters::DataConverter.new(payload_codec: Base64Codec.new, external_storage: storage)

    reference = converter.to_payload('stored-value')

    assert References.reference?(reference)
    refute References.marked_reference?(reference)
    assert_equal 'stored-value', converter.from_payload(reference)
  end

  def test_data_converter_writes_encoded_references_by_default
    storage = Temporalio::Converters::ExternalStorage.new(drivers: [InMemoryStorageDriver.new],
                                                          payload_size_threshold: 0)
    converter = Temporalio::Converters::DataConverter.new(payload_codec: Base64Codec.new, external_storage: storage)

    single = converter.to_payload('single')
    multiple = converter.to_payloads(%w[first second]).payloads.to_a
    stored_encoded = converter._store_encoded([Base64Codec.new.encode([payload('"pre-encoded"')]).first])

    [single, *multiple, *stored_encoded].each do |encoded|
      assert References.marked_reference?(encoded)
      refute References.reference?(encoded)
    end
    assert_equal 'single', converter.from_payload(single)
    assert_equal %w[first second],
                 converter.from_payloads(Temporalio::Api::Common::V1::Payloads.new(payloads: multiple))
  end

  private

  # Encodes the payload without its size and marks it, so decoding must restore the size from the outer payload
  def encoded_reference(reference)
    without_size = Temporalio::Api::Common::V1::Payload.decode(reference.to_proto)
    without_size.external_payloads.clear
    encoded = Base64Codec.new.encode([without_size]).first
    encoded.metadata[References::MARKER_KEY] = 'true'
    encoded.external_payloads.push(*reference.external_payloads.map(&:dup))
    encoded
  end

  def cancellation
    Temporalio::Cancellation.new
  end

  def limiter
    RecordingStorageDriverLimiter.new
  end

  def select_context
    Temporalio::Converters::StorageDriverSelectContext.new(target: nil, cancellation:)
  end

  def store_context
    Temporalio::Converters::StorageDriverStoreContext.new(target: nil, cancellation:, limiter:)
  end

  def payload(data)
    Temporalio::Api::Common::V1::Payload.new(metadata: { 'encoding' => 'json/plain' }, data:)
  end
end
