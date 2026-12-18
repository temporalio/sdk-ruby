# frozen_string_literal: true

require 'digest'
require 'recording_storage_driver_limiter'
require 'temporalio/cancellation'
require 'temporalio/contrib/aws/s3_driver'
require 'temporalio/converters/storage_driver_activity_info'
require 'temporalio/converters/storage_driver_claim'
require 'temporalio/converters/storage_driver_limiter'
require 'temporalio/converters/storage_driver_nexus_info'
require 'temporalio/converters/storage_driver_retrieve_context'
require 'temporalio/converters/storage_driver_store_context'
require 'temporalio/converters/storage_driver_workflow_info'
require 'test'

module Contrib
  module Aws
    module S3Driver
      class S3StorageDriverTest < Test
        S3StorageDriver = Temporalio::Contrib::Aws::S3Driver::S3StorageDriver

        class FakeS3Client < Temporalio::Contrib::Aws::S3Driver::S3StorageDriverClient
          attr_reader :objects

          def initialize
            super
            @mutex = Mutex.new
            @objects = {}
            @put_count = 0
          end

          def put_count
            @mutex.synchronize { @put_count }
          end

          def put_object(bucket:, key:, data:)
            @mutex.synchronize do
              @put_count += 1
              @objects[[bucket, key]] = data
            end
          end

          def object_exists?(bucket:, key:)
            @mutex.synchronize { @objects.key?([bucket, key]) }
          end

          def get_object(bucket:, key:)
            @mutex.synchronize { @objects.fetch([bucket, key]) }
          end

          def describe
            { 'client_region' => 'us-east-1' }
          end
        end

        class FailingS3Client < Temporalio::Contrib::Aws::S3Driver::S3StorageDriverClient
          def initialize
            super
            @mutex = Mutex.new
            @request_count = 0
          end

          def request_count
            @mutex.synchronize { @request_count }
          end

          def object_exists?(**)
            @mutex.synchronize { @request_count += 1 }
            raise 'access denied'
          end

          def get_object(**)
            @mutex.synchronize { @request_count += 1 }
            raise 'access denied'
          end
        end

        # Holds every request until the thread that made the first one has finished, so the driver has fully
        # handled the first request's outcome before any other request starts
        class FirstRequestFirstLimiter < Temporalio::Converters::StorageDriverLimiter
          def initialize
            super
            @mutex = Mutex.new
            @first_thread = nil
          end

          def permit(_item)
            first_thread = @mutex.synchronize { @first_thread ||= Thread.current }
            first_thread.join unless first_thread == Thread.current
            yield
          end
        end

        def test_round_trip
          client = FakeS3Client.new
          driver = S3StorageDriver.new(client:, bucket: 'my-bucket')
          payloads = [payload('one'), payload('two')]

          claims = driver.store(store_context(target: workflow_target), payloads)

          assert_equal payloads, driver.retrieve(retrieve_context, claims)
        end

        def test_claim_data
          driver = S3StorageDriver.new(client: FakeS3Client.new, bucket: 'my-bucket')
          stored = payload('one')

          claim = driver.store(store_context(target: workflow_target), [stored]).first

          hash_value = Digest::SHA256.hexdigest(stored.to_proto)
          assert_equal(
            {
              'bucket' => 'my-bucket',
              'key' => "v0/ns/my-ns/wt/MyWorkflow/wi/my-workflow-id/ri/my-run-id/d/sha256/#{hash_value}",
              'hash_algorithm' => 'sha256',
              'hash_value' => hash_value
            },
            claim.claim_data
          )
        end

        def test_name_and_type
          assert_equal 'aws.s3driver', S3StorageDriver.new(client: FakeS3Client.new, bucket: 'b').name
          driver = S3StorageDriver.new(client: FakeS3Client.new, bucket: 'b', driver_name: 'other')
          assert_equal 'other', driver.name
          assert_equal 'aws.s3driver', driver.type
        end

        def test_workflow_key_is_percent_encoded
          target = Temporalio::Converters::StorageDriverWorkflowInfo.new(
            namespace: 'payments prod', id: 'order+123=abc', run_id: '3f1d6c7a-8b2e-4f7a-9d0a-87a6f95e4d31',
            type: 'ChargeWorkflow'
          )

          assert_equal(
            'v0/ns/payments%20prod/wt/ChargeWorkflow/wi/order%2B123%3Dabc/ri/3f1d6c7a-8b2e-4f7a-9d0a-87a6f95e4d31' \
            "/d/sha256/#{hash_of('one')}",
            store_key(target, 'one')
          )
        end

        def test_activity_key_is_percent_encoded
          target = Temporalio::Converters::StorageDriverActivityInfo.new(
            namespace: 'payments prod', id: 'activity id+42', run_id: '9e1d1fd9-2f8a-4c40-93e2-731f31b9268b',
            type: 'Capture/Charge'
          )

          assert_equal(
            'v0/ns/payments%20prod/at/Capture%2FCharge/ai/activity%20id%2B42/ri/9e1d1fd9-2f8a-4c40-93e2-731f31b9268b' \
            "/d/sha256/#{hash_of('one')}",
            store_key(target, 'one')
          )
        end

        def test_nexus_key_is_scoped_by_the_endpoint_instead_of_a_namespace
          target = Temporalio::Converters::StorageDriverNexusInfo.new(
            endpoint: 'payments endpoint', service: 'Payments/v1', operation: 'charge'
          )

          assert_equal(
            "v0/ep/payments%20endpoint/sv/Payments%2Fv1/op/charge/d/sha256/#{hash_of('one')}",
            store_key(target, 'one', namespace: 'my-ns')
          )
        end

        def test_nexus_target_without_an_endpoint_uses_the_context_namespace
          [nil, ''].each do |endpoint|
            target = Temporalio::Converters::StorageDriverNexusInfo.new(
              endpoint:, service: 'Payments', operation: 'charge'
            )

            assert_equal "v0/ns/my-ns/d/sha256/#{hash_of('one')}", store_key(target, 'one', namespace: 'my-ns')
          end
        end

        def test_key_keeps_safe_characters_and_escapes_the_rest
          target = Temporalio::Converters::StorageDriverWorkflowInfo.new(
            namespace: "AZaz09!-_.*'()", id: '~é', run_id: 'run-1', type: 'MyWorkflow'
          )

          assert_equal(
            "v0/ns/AZaz09!-_.*'()/wt/MyWorkflow/wi/%7E%C3%A9/ri/run-1/d/sha256/#{hash_of('one')}",
            store_key(target, 'one')
          )
        end

        def test_missing_target_values_become_null
          target = Temporalio::Converters::StorageDriverWorkflowInfo.new(namespace: '', id: nil, run_id: '')

          assert_equal "v0/ns/null/wt/null/wi/null/ri/null/d/sha256/#{hash_of('one')}", store_key(target, 'one')
        end

        def test_no_target_or_namespace_writes_null_namespace
          assert_equal "v0/ns/null/d/sha256/#{hash_of('one')}", store_key(nil, 'one')
        end

        def test_no_target_uses_context_namespace
          assert_equal "v0/ns/my%20ns/d/sha256/#{hash_of('one')}", store_key(nil, 'one', namespace: 'my ns')
        end

        def test_target_namespace_overrides_context_namespace
          target = Temporalio::Converters::StorageDriverWorkflowInfo.new(
            namespace: 'target-ns', id: 'wf', run_id: 'run', type: 'WF'
          )

          assert store_key(target, 'one', namespace: 'other').start_with?('v0/ns/target-ns/wt/')
        end

        def test_key_at_the_limit_is_kept_and_one_byte_more_keeps_only_the_namespace
          prefix = 'v0/ns/my-ns/wt/MyWorkflow/wi/'
          suffix = "/ri/run-1/d/sha256/#{hash_of('one')}"
          id = 'x' * (1024 - prefix.bytesize - suffix.bytesize)
          at_limit = Temporalio::Converters::StorageDriverWorkflowInfo.new(
            namespace: 'my-ns', id:, run_id: 'run-1', type: 'MyWorkflow'
          )
          over_limit = Temporalio::Converters::StorageDriverWorkflowInfo.new(
            namespace: 'my-ns', id: "#{id}x", run_id: 'run-1', type: 'MyWorkflow'
          )

          key = store_key(at_limit, 'one')

          assert_equal prefix + id + suffix, key
          assert_equal 1024, key.bytesize
          assert_equal "v0/ns/my-ns/d/sha256/#{hash_of('one')}", store_key(over_limit, 'one')
        end

        def test_workflow_or_activity_key_over_the_limit_once_escaped_keeps_only_the_target_namespace
          # Each 'é' escapes to six bytes, so these values only exceed the limit once escaped
          value = 'é' * 60
          targets = [
            Temporalio::Converters::StorageDriverWorkflowInfo.new(
              namespace: 'my/ns', id: value, run_id: value, type: value
            ),
            Temporalio::Converters::StorageDriverActivityInfo.new(
              namespace: 'my/ns', id: value, run_id: value, type: value
            )
          ]

          targets.each do |target|
            assert_equal "v0/ns/my%2Fns/d/sha256/#{hash_of('one')}", store_key(target, 'one', namespace: 'caller-ns')
          end
        end

        def test_nexus_key_over_the_limit_keeps_only_the_endpoint
          value = 'x' * 600
          target = Temporalio::Converters::StorageDriverNexusInfo.new(
            endpoint: 'my endpoint', service: value, operation: value
          )

          assert_equal(
            "v0/ep/my%20endpoint/d/sha256/#{hash_of('one')}",
            store_key(target, 'one', namespace: 'caller-ns')
          )
        end

        def test_namespace_over_the_limit_is_kept_in_the_key
          namespace = 'x' * 1024
          target = Temporalio::Converters::StorageDriverWorkflowInfo.new(
            namespace:, id: 'wf', run_id: 'run', type: 'WF'
          )

          assert_equal "v0/ns/#{namespace}/d/sha256/#{hash_of('one')}", store_key(nil, 'one', namespace:)
          assert_equal "v0/ns/#{namespace}/d/sha256/#{hash_of('one')}", store_key(target, 'one')
        end

        def test_identical_payloads_in_batch_upload_once
          client = FakeS3Client.new
          driver = S3StorageDriver.new(client:, bucket: 'my-bucket')

          claims = driver.store(store_context(target: workflow_target), [payload('same'), payload('same')])

          assert_equal 1, client.put_count
          assert_equal claims.first, claims.last
        end

        def test_existing_object_is_not_uploaded_again
          client = FakeS3Client.new
          driver = S3StorageDriver.new(client:, bucket: 'my-bucket')

          driver.store(store_context(target: workflow_target), [payload('same')])
          driver.store(store_context(target: workflow_target), [payload('same')])

          assert_equal 1, client.put_count
        end

        def test_bucket_selector_is_called_per_payload
          client = FakeS3Client.new
          bucket = ->(_context, payload) { "bucket-#{payload.data}" }
          driver = S3StorageDriver.new(client:, bucket:)

          claims = driver.store(store_context(target: workflow_target), [payload('a'), payload('b')])

          assert_equal(%w[bucket-a bucket-b], claims.map { |claim| claim.claim_data['bucket'] })
          assert_equal(%w[bucket-a bucket-b], client.objects.keys.map(&:first).sort)
        end

        def test_takes_one_permit_per_request
          driver = S3StorageDriver.new(client: FakeS3Client.new, bucket: 'my-bucket')
          payloads = [payload('one'), payload('two'), payload('one')]
          store_limiter = RecordingStorageDriverLimiter.new
          retrieve_limiter = RecordingStorageDriverLimiter.new

          claims = driver.store(store_context(target: workflow_target, limiter: store_limiter), payloads)
          driver.retrieve(retrieve_context(limiter: retrieve_limiter), claims)

          assert_equal [payload('one'), payload('two')].sort_by(&:data), store_limiter.items.sort_by(&:data)
          assert_equal claims.size, retrieve_limiter.items.size
        end

        def test_max_payload_size
          stored = payload('one')
          size = stored.to_proto.bytesize
          at_limit = S3StorageDriver.new(client: FakeS3Client.new, bucket: 'b', max_payload_size: size)
          below_limit = S3StorageDriver.new(client: FakeS3Client.new, bucket: 'b', max_payload_size: size - 1)

          at_limit.store(store_context, [stored])
          err = assert_raises(ArgumentError) { below_limit.store(store_context, [stored]) }
          assert_includes err.message, 'exceeds the configured max_payload_size'
        end

        def test_store_failure_is_wrapped_with_location_and_client_info
          client = FailingS3Client.new
          client.define_singleton_method(:describe) { { 'client_region' => 'us-west-2' } }
          driver = S3StorageDriver.new(client:, bucket: 'my-bucket')

          err = assert_raises(RuntimeError) { driver.store(store_context, [payload('one')]) }

          assert_equal(
            "S3StorageDriver store failed [bucket=my-bucket, key=v0/ns/null/d/sha256/#{hash_of('one')}, " \
            'client_region=us-west-2]',
            err.message
          )
          assert_equal 'access denied', err.cause&.message
        end

        def test_retrieve_failure_is_wrapped
          driver = S3StorageDriver.new(client: FailingS3Client.new, bucket: 'my-bucket')

          err = assert_raises(RuntimeError) { driver.retrieve(retrieve_context, [claim]) }

          assert_equal 'S3StorageDriver retrieve failed [bucket=my-bucket, key=my-key]', err.message
          assert_equal 'access denied', err.cause&.message
        end

        def test_failure_stops_requests_not_yet_started
          client = FailingS3Client.new
          driver = S3StorageDriver.new(client:, bucket: 'my-bucket')
          context = store_context(limiter: FirstRequestFirstLimiter.new)

          assert_raises(RuntimeError) { driver.store(context, [payload('one'), payload('two'), payload('three')]) }
          assert_equal 1, client.request_count
        end

        def test_integrity_check_failure
          client = FakeS3Client.new
          driver = S3StorageDriver.new(client:, bucket: 'my-bucket')
          stored_claim = driver.store(store_context, [payload('one')]).first
          client.objects[['my-bucket', stored_claim.claim_data['key']]] = payload('tampered').to_proto

          err = assert_raises(RuntimeError) { driver.retrieve(retrieve_context, [stored_claim]) }

          assert_includes err.message, 'S3StorageDriver integrity check failed'
          refute_includes err.message, Digest::SHA256.hexdigest(payload('tampered').to_proto)
        end

        def test_invalid_claims_are_rejected_before_any_request
          client = FailingS3Client.new
          driver = S3StorageDriver.new(client:, bucket: 'my-bucket')
          invalid_claims = [
            claim(bucket: nil),
            claim(key: ''),
            claim(hash_algorithm: nil),
            claim(hash_value: nil),
            claim(hash_algorithm: 'md5')
          ]

          invalid_claims.each do |invalid_claim|
            assert_raises(ArgumentError) { driver.retrieve(retrieve_context, [claim, invalid_claim]) }
          end
          assert_equal 0, client.request_count
        end

        private

        def workflow_target
          Temporalio::Converters::StorageDriverWorkflowInfo.new(
            namespace: 'my-ns', id: 'my-workflow-id', run_id: 'my-run-id', type: 'MyWorkflow'
          )
        end

        def store_context(target: nil, limiter: RecordingStorageDriverLimiter.new, namespace: nil)
          Temporalio::Converters::StorageDriverStoreContext.new(
            target:, cancellation: Temporalio::Cancellation.new, limiter:, namespace:
          )
        end

        def retrieve_context(limiter: RecordingStorageDriverLimiter.new)
          Temporalio::Converters::StorageDriverRetrieveContext.new(cancellation: Temporalio::Cancellation.new, limiter:)
        end

        def payload(data)
          Temporalio::Api::Common::V1::Payload.new(metadata: { 'encoding' => 'json/plain' }, data:)
        end

        def hash_of(data)
          Digest::SHA256.hexdigest(payload(data).to_proto)
        end

        def store_key(target, data, namespace: nil)
          driver = S3StorageDriver.new(client: FakeS3Client.new, bucket: 'my-bucket')
          driver.store(store_context(target:, namespace:), [payload(data)]).first.claim_data['key']
        end

        def claim(bucket: 'my-bucket', key: 'my-key', hash_algorithm: 'sha256', hash_value: 'abc')
          claim_data = {
            'bucket' => bucket, 'key' => key, 'hash_algorithm' => hash_algorithm, 'hash_value' => hash_value
          }
          Temporalio::Converters::StorageDriverClaim.new(claim_data: claim_data.compact)
        end
      end
    end
  end
end
