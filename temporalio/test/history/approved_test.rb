# frozen_string_literal: true

require 'history/approved'
require 'test'

class HistoryApprovedTest < Test
  def test_pin_is_immutable_and_fail_closed_until_corpus_import
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'pin.json')
      [nil, 'main', 'v1', '0' * 39].each do |revision|
        File.write(path, JSON.generate('repository' => 'temporalio/sdk-history-corpus',
                                       'revision' => revision, 'language_directory' => 'ruby'))
        assert_raises(RuntimeError) { HistoryCorpus::Approved.pin(path) }
      end
      File.write(path, JSON.generate('repository' => 'temporalio/sdk-history-corpus',
                                     'revision' => 'a' * 40, 'language_directory' => 'ruby'))
      assert_equal 'a' * 40, HistoryCorpus::Approved.pin(path).fetch('revision')
    end
  end

  def test_unindexed_files_and_checksum_changes_fail
    Dir.mktmpdir do |directory|
      FileUtils.mkdir_p(File.join(directory, '1.13.0'))
      index = {
        'schema_version' => 1, 'case_count' => 1, 'producing_sdk_version' => '1.13.0',
        'sdk_release_revision' => 'a' * 40, 'files' => {}
      }
      path = File.join(directory, 'index.json')
      File.write(path, JSON.generate(index))
      assert_raises(RuntimeError) { HistoryCorpus::Approved.check(directory) }
      File.write(File.join(directory, '1.13.0/extra.json'), '{}')
      assert_raises(RuntimeError) { HistoryCorpus::Approved.check(directory) }
      index['files'] = { '../outside' => 'b' * 64 }
      File.write(path, JSON.generate(index))
      assert_raises(RuntimeError) { HistoryCorpus::Approved.check(directory) }
    end
  end
end
