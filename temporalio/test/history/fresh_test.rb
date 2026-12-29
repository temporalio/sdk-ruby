# frozen_string_literal: true

require 'history/fresh'
require 'test'

class HistoryFreshTest < Test
  def with_capture
    Dir.mktmpdir do |work|
      id = 'HistoryFixture#test_example'
      revision = 'a' * 40
      inventory = { 'selected_test_instances' => [id], 'non_producers' => {} }
      report = { 'histories' => 1, 'tests' => [{ 'test_id' => id, 'histories' => 1 }] }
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
      HistoryCorpus::Release.write(File.join(work, 'fresh/export-report.json'), report)
      HistoryCorpus::Release.write(File.join(work, 'runtime-identity.json'), identity)
      File.write(File.join(work, 'capture.log'), "1 runs, 2 assertions, 0 failures, 0 errors, 0 skips\n")
      yield work, path, inventory, report
    end
  end

  def verify_capture(work)
    HistoryCorpus::Fresh.verify(work, version: 'test', revision: 'a' * 40, package_sha256: 'c' * 64)
  end

  def test_complete_selection_counts_and_runtime
    with_capture do |work, _, _, _|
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

  def test_empty_and_unexpectedly_missing_producers_fail_closed
    with_capture do |work, path, _, report|
      FileUtils.rm_rf(path)
      error = assert_raises(RuntimeError) { verify_capture(work) }
      assert_includes error.message, 'must contain durable histories'
      report['histories'] = 0
      report.fetch('tests').first['histories'] = 0
      HistoryCorpus::Release.write(File.join(work, 'fresh/export-report.json'), report)
      error = assert_raises(RuntimeError) { verify_capture(work) }
      assert_includes error.message, 'Expected history producers'
    end
  end

  def test_explicit_non_producers_still_run_and_do_not_suppress_available_histories
    with_capture do |work, _, inventory, report|
      id = 'HistoryFixture#test_non_producer'
      inventory.fetch('selected_test_instances') << id
      inventory.fetch('non_producers')[id] = 'Rejects the start before an execution exists'
      report.fetch('tests') << { 'test_id' => id, 'histories' => 0 }
      HistoryCorpus::Release.write(File.join(work, 'inventory.json'), inventory)
      HistoryCorpus::Release.write(File.join(work, 'fresh/export-report.json'), report)
      File.write(File.join(work, 'capture.log'), "2 runs, 3 assertions, 0 failures, 0 errors, 0 skips\n")
      assert_equal 2, verify_capture(work).fetch('test_instances')
      inventory.fetch('non_producers')['HistoryFixture#test_example'] = 'May complete a task before cancellation'
      HistoryCorpus::Release.write(File.join(work, 'inventory.json'), inventory)
      assert_equal 1, verify_capture(work).fetch('histories')
      report.fetch('tests').pop
      HistoryCorpus::Release.write(File.join(work, 'fresh/export-report.json'), report)
      assert_raises(RuntimeError) { verify_capture(work) }
    end
  end

  def test_skips_incomplete_counts_and_runtime_substitution_fail
    with_capture do |work, path, _, report|
      capture = File.join(work, 'capture.log')
      File.write(capture, "1 runs, 2 assertions, 0 failures, 0 errors, 1 skips\n")
      assert_raises(RuntimeError) { verify_capture(work) }
      File.write(capture, "1 runs, 2 assertions, 0 failures, 0 errors, 0 skips\n")
      report['histories'] = 2
      HistoryCorpus::Release.write(File.join(work, 'fresh/export-report.json'), report)
      assert_raises(RuntimeError) { verify_capture(work) }
      report['histories'] = 1
      HistoryCorpus::Release.write(File.join(work, 'fresh/export-report.json'), report)
      manifest_path = File.join(path, 'manifest.json')
      manifest = JSON.parse(File.read(manifest_path))
      manifest.fetch('runtime')['native_sha256'] = 'c' * 64
      HistoryCorpus::Release.write(manifest_path, manifest)
      error = assert_raises(RuntimeError) { verify_capture(work) }
      assert_includes error.message, 'different SDK/source/native runtime'
    end
  end
end
