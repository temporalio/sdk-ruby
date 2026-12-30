# frozen_string_literal: true

require 'history/fresh'
require 'test'

class HistoryFreshTest < Test
  def with_capture
    Dir.mktmpdir do |work|
      id = 'HistoryFixture#test_example'
      revision = 'a' * 40
      inventory = { 'selected_test_instances' => [id] }
      identity = { 'native_sha256' => 'b' * 64 }
      manifest = {
        'schema_version' => 1, 'sdk_version' => 'test', 'workflow_environment' => 'local',
        'source_revision' => revision, 'test_id' => id, 'replay_factory' => 'HistoryFixture.replay_example',
        'runtime' => identity.merge('sdk_checkout_revision' => nil, 'sdk_release_revision' => revision,
                                    'sdk_package_sha256' => 'c' * 64)
      }
      bytes = '{"events":[{"workflowTaskCompletedEventAttributes":{}}]}'
      path = HistoryCorpus.write_case(File.join(work, 'fresh'), manifest, bytes)
      HistoryCorpus::Release.write(File.join(work, 'inventory.json'), inventory)
      HistoryCorpus::Release.write(File.join(work, 'runtime-identity.json'), identity)
      File.write(File.join(work, 'capture.log'), "1 runs, 2 assertions, 0 failures, 0 errors, 0 skips\n")
      yield work, path, inventory
    end
  end

  def verify_capture(work)
    HistoryCorpus::Fresh.verify(work, version: 'test', revision: 'a' * 40, package_sha256: 'c' * 64)
  end

  def test_complete_selection_counts_and_runtime
    with_capture do |work, _, _|
      summary = verify_capture(work)
      assert_equal 1, summary.fetch('histories')
      assert_equal 1, summary.fetch('test_instances')
      assert_equal 2, summary.fetch('assertions')
    end
  end

  def test_shared_clean_revision_allows_dependencies_but_scoped_source_guard_rejects_new_tests
    Dir.mktmpdir do |directory|
      _, error, status = Open3.capture3('git', 'init', '--quiet', directory)
      assert status.success?, error
      corpus = File.join(directory, 'temporalio/test/history/corpus.rb')
      FileUtils.mkdir_p(File.dirname(corpus))
      FileUtils.cp(File.join(HistoryCorpus::ROOT, 'temporalio/test/history/corpus.rb'), corpus)
      HistoryCorpus.git('add', '.', repository: directory)
      HistoryCorpus.git('-c', 'user.name=History Fixture', '-c', 'user.email=fixture@example.invalid',
                        'commit', '--quiet', '-m', 'Fixture source', repository: directory)
      revision = HistoryCorpus::Release.clean_revision(repository: directory)
      cache = File.join(directory, 'temporalio/vendor/bundle/ruby/gems/dependency/lib')
      source = File.join(directory, 'temporalio/test/new_history_test.rb')
      FileUtils.mkdir_p(cache)
      File.write(File.join(cache, 'dependency.rb'), '# Installed by setup-ruby bundler-cache')
      assert_equal revision, HistoryCorpus::Release.clean_revision(repository: directory)
      environment = { 'TEMPORAL_HISTORY_REPOSITORY' => directory, 'TEMPORAL_HISTORY_SOURCE_REVISION' => revision }
      command = [RbConfig.ruby, '-r', corpus, '-e', 'HistoryCorpus.source_revision']
      _, error, status = Open3.capture3(environment, *command)
      assert status.success?, error
      File.write(source, '# New source must still be committed before capture')
      _, error, status = Open3.capture3(environment, *command)
      refute status.success?
      assert_includes error, 'Source archive contains unrecorded files'
      File.write(corpus, '# Tracked source edit must also be committed')
      error = assert_raises(RuntimeError) { HistoryCorpus::Release.clean_revision(repository: directory) }
      assert_includes error.message, 'temporalio/test/history/corpus.rb'
    end
  end

  def test_empty_export_fails_even_when_tests_pass
    with_capture do |work, path, _|
      FileUtils.rm_rf(path)
      error = assert_raises(RuntimeError) { verify_capture(work) }
      assert_includes error.message, 'must contain durable histories'
    end
  end

  def test_a_passing_test_need_not_export_a_case
    with_capture do |work, _, inventory|
      inventory.fetch('selected_test_instances') << 'HistoryFixture#test_without_history'
      HistoryCorpus::Release.write(File.join(work, 'inventory.json'), inventory)
      File.write(File.join(work, 'capture.log'), "2 runs, 3 assertions, 0 failures, 0 errors, 0 skips\n")
      summary = verify_capture(work)
      assert_equal 2, summary.fetch('test_instances')
      assert_equal 1, summary.fetch('histories')
    end
  end

  def test_exported_case_must_come_from_a_selected_test
    with_capture do |work, _, inventory|
      inventory['selected_test_instances'] = ['HistoryFixture#test_other']
      HistoryCorpus::Release.write(File.join(work, 'inventory.json'), inventory)
      error = assert_raises(RuntimeError) { verify_capture(work) }
      assert_includes error.message, 'does not belong to a selected test'
    end
  end

  def test_skips_incomplete_counts_and_runtime_substitution_fail
    with_capture do |work, path, _|
      capture = File.join(work, 'capture.log')
      File.write(capture, "1 runs, 2 assertions, 0 failures, 0 errors, 1 skips\n")
      assert_raises(RuntimeError) { verify_capture(work) }
      File.write(capture, "1 runs, 2 assertions, 0 failures, 1 errors, 0 skips\n")
      assert_raises(RuntimeError) { verify_capture(work) }
      File.write(capture, "0 runs, 0 assertions, 0 failures, 0 errors, 0 skips\n")
      assert_raises(RuntimeError) { verify_capture(work) }
      File.write(capture, "1 runs, 2 assertions, 0 failures, 0 errors, 0 skips\n")
      manifest_path = File.join(path, 'manifest.json')
      manifest = JSON.parse(File.read(manifest_path))
      manifest.fetch('runtime')['native_sha256'] = 'c' * 64
      HistoryCorpus::Release.write(manifest_path, manifest)
      error = assert_raises(RuntimeError) { verify_capture(work) }
      assert_includes error.message, 'different SDK/source/native runtime'
    end
  end
end
