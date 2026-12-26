# frozen_string_literal: true

require 'history/corpus'
require 'history/dedup'
require 'history/replay'
require 'test'

class HistoryCorpusTest < Test
  def test_empty_replay_fails_and_dedup_keeps_sdk_control_data
    Dir.mktmpdir do |directory|
      assert_raises(RuntimeError) { HistoryCorpus::Replay.run(directory) }
    end
    flags = { 'flags' => [3, 1], 'marker' => { 'data' => 'payload', 'metadata' => { 'encoding' => 'json/plain' } } }
    reordered = { 'marker' => flags.fetch('marker'), 'flags' => [3, 1] }
    assert_equal HistoryCorpus::Dedup.canonical(flags), HistoryCorpus::Dedup.canonical(reordered)
    refute_equal HistoryCorpus::Dedup.canonical(flags),
                 HistoryCorpus::Dedup.canonical(flags.merge('flags' => [3, 1, 2]))
    refute_equal HistoryCorpus::Dedup.canonical(flags),
                 HistoryCorpus::Dedup.canonical(flags.merge('marker' => { 'data' => 'other' }))
  end

  def test_immutable_original_history
    Dir.mktmpdir do |directory|
      bytes = '{"events":[{"workflowTaskCompletedEventAttributes":{},"sdkMetadata":{"langUsedFlags":[3,1]}}]}'
      manifest = {
        'schema_version' => 1, 'sdk_version' => 'test', 'workflow_environment' => 'local',
        'source_revision' => 'a' * 40, 'test_id' => 'test', 'replay_factory' => 'HistoryFactories.test'
      }
      first = HistoryCorpus.write_case(directory, manifest, bytes)
      assert_equal bytes, File.binread(File.join(first, 'history.json'))
      assert_equal first, HistoryCorpus.write_case(directory, manifest, bytes)
      assert_equal 1, Dir.glob("#{directory}/**/manifest.json").size
      assert HistoryCorpus.replayable?(JSON.parse(bytes))
      refute HistoryCorpus.replayable?({ 'events' => [] })
      HistoryCorpus.validate_manifest!(JSON.parse(File.read(File.join(first, 'manifest.json'))), bytes)
      assert_raises(RuntimeError) do
        HistoryCorpus.validate_manifest!(manifest.merge('history_sha256' => 'wrong'), bytes)
      end
      second = HistoryCorpus.write_case(directory, manifest, bytes.sub('[3,1]', '[3,1,9]'))
      refute_equal first, second
    end
  end
end
