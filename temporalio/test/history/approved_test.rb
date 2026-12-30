# frozen_string_literal: true

require 'history/approved'
require 'test'

class HistoryApprovedTest < Test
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
