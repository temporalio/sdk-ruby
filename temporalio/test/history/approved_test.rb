# frozen_string_literal: true

require 'history/approved'
require 'test'
require 'yaml'

class HistoryApprovedTest < Test
  def test_workflow_pin_steps_propagate_failure_without_emitting_a_checkout_ref
    # @type var workflows: Hash[String, [String, String]]
    workflows = {
      '.github/workflows/ci.yml' => %w[history-replay corpus],
      '.github/workflows/release-publish.yml' => %w[history_cases history]
    }
    Dir.mktmpdir do |directory|
      ruby = File.join(directory, 'ruby')
      File.write(ruby, "#!/bin/sh\nexit 23\n")
      File.chmod(0o755, ruby)
      workflows.each do |path, (job, step)|
        config = YAML.load_file(File.join(HistoryCorpus::ROOT, path))
        script = config.fetch('jobs').fetch(job).fetch('steps').find { |entry| entry['id'] == step }.fetch('run')
        output = File.join(directory, job)
        env = { 'GITHUB_OUTPUT' => output, 'PATH' => "#{directory}:#{ENV.fetch('PATH')}" }
        _, _, status = Open3.capture3(env, 'bash', '-euo', 'pipefail', '-c', script,
                                      chdir: HistoryCorpus::ROOT)
        refute status.success?
        assert !File.exist?(output) || File.empty?(output)
      end
    end
  end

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
