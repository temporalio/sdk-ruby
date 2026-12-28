# frozen_string_literal: true

require 'history/storage'
require 'in_memory_storage_driver'
require 'test'

class HistoryStorageTest < Test
  def test_driver_tracking_does_not_attach_prior_test_instances
    require 'history/plugin'
    original = HistoryCorpus.active
    driver_class = Class.new(InMemoryStorageDriver) { prepend HistoryCorpus::Storage::DriverHook }
    HistoryCorpus.active = nil
    prior = driver_class.new
    collector = HistoryCorpus::Collector.new('current-test', 'HistoryFixture.replay_test')
    HistoryCorpus.active = collector
    current = driver_class.new
    assert_equal [current], collector.instance_variable_get(:@storage_drivers)
    refute_includes collector.instance_variable_get(:@storage_drivers), prior
  ensure
    HistoryCorpus.active = original
  end

  def test_exact_claim_snapshot_restore_and_checksum
    driver = InMemoryStorageDriver.new
    payload = Temporalio::Api::Common::V1::Payload.new(metadata: { 'encoding' => 'json/plain' }, data: '"original"')
    context = Struct.new(:target, :namespace).new(nil, 'default')
    claim = driver.store(context, [payload]).first
    index, payloads = HistoryCorpus::Storage.snapshot([driver])
    manifest = {
      'schema_version' => 1, 'sdk_version' => 'unit', 'source_revision' => 'a' * 40,
      'test_id' => 'storage', 'replay_factory' => 'HistoryFixture.replay_test', 'workflow_environment' => 'local',
      'in_memory_storage' => index
    }
    Dir.mktmpdir do |directory|
      path = HistoryCorpus.write_case(directory, manifest, '{"events":[]}', payloads:)
      saved = JSON.parse(File.read(File.join(path, 'manifest.json')))
      HistoryCorpus.validate_manifest!(saved, '{"events":[]}', case_directory: path)
      replacement = InMemoryStorageDriver.new
      configuration = Struct.new(:external_storage).new(
        Temporalio::Converters::ExternalStorage.new(drivers: [replacement], payload_size_threshold: 0)
      )
      replayer = Struct.new(:options).new(Struct.new(:data_converter).new(configuration))
      HistoryCorpus::Storage.restore!(replayer, saved, path)
      assert_equal payload, replacement.retrieve(context, [claim]).first
      replacement.store(context, [payload])
      assert_equal 2, replacement.stored.size
      HistoryCorpus::Storage.restore!(replayer, saved, path)
      assert_equal 1, replacement.stored.size
      relative = index.fetch('mem').fetch('claims').values.first.fetch('file')
      File.binwrite(File.join(path, relative), 'corrupt')
      assert_raises(RuntimeError) { HistoryCorpus::Storage.restore!(replayer, saved, path) }
    end
  end
end
