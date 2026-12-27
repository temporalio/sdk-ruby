# frozen_string_literal: true

require 'history/release_process'
require 'test'

class HistoryReleaseProcessTest < Test
  def test_pending_and_moving_comparator_refs_fail_closed
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'comparator.json')
      [nil, 'main', 'refs/heads/local', 'a' * 39].each do |revision|
        HistoryCorpus::Release.write(path, { 'repository' => 'temporalio/sdk-rust', 'revision' => revision })
        assert_raises(RuntimeError) { HistoryRelease.comparator_ref(path) }
      end
      HistoryCorpus::Release.write(path, { 'repository' => 'temporalio/sdk-rust', 'revision' => 'a' * 40 })
      assert_equal 'a' * 40, HistoryRelease.comparator_ref(path)
    end
  end

  def test_installer_from_repository_root_rejects_missing_artifact_before_writes
    Dir.mktmpdir do |directory|
      home = File.join(directory, 'gems')
      _, error, status = Open3.capture3(
        RbConfig.ruby, File.join(HistoryCorpus::ROOT, '.github/scripts/history_release.rb'), 'install',
        '--dist', directory, '--version', '1.13.0', '--revision', HistoryCorpus.git('rev-parse', 'HEAD'),
        '--gem-home', home, '--output', File.join(directory, 'installation'), chdir: HistoryCorpus::ROOT
      )
      refute status.success?
      assert_includes error, 'Expected exactly one compatible native release gem'
      refute File.exist?(home)
    end
  end

  def test_multicohort_append_keeps_originals_sidecars_and_uncertain_cases
    fixture do |directory, baseline, fresh, revision, report|
      first = write_case(fresh, revision, version: '1.14.0', workflow: 'New')
      second = write_case(fresh, revision, version: '1.14.0', workflow: 'Other', suffix: 1)
      fresh_report = replay_report(fresh, File.join(directory, 'fresh.json'))
      result = stage(directory, baseline, fresh, revision, report, fresh_report:, core: RbConfig.ruby)
      assert_equal 2, result.fetch('new_cases')
      assert_equal 3, result.fetch('staged_cases')
      assert_operator result.fetch('deduplication').fetch('unresolved'), :>, 0
      target = File.join(directory, 'candidate/ruby')
      index = HistoryCorpus::Approved.check(target)
      assert_equal 2, index.fetch('schema_version')
      assert_equal %w[1.13.0 1.14.0], index.fetch('cohorts').keys.sort
      baseline_index = HistoryCorpus::Approved.check(baseline)
      baseline_index.fetch('files').each do |path, checksum|
        assert_equal checksum, Digest::SHA256.file(File.join(target, path)).hexdigest
      end
      [first, second].each do |path|
        relative = path.delete_prefix("#{fresh}/")
        assert_equal File.binread(File.join(path, 'history.json')),
                     File.binread(File.join(target, relative, 'history.json'))
      end
      third = File.join(directory, 'third-fresh')
      write_case(third, revision, version: '1.15.0', workflow: 'Third', suffix: 3)
      third_report = replay_report(third, File.join(directory, 'third.json'))
      result = stage(directory, target, third, revision,
                     replay_report(target, File.join(directory, 'second-baseline.json')),
                     fresh_report: third_report, output: 'third-candidate')
      assert_equal 4, result.fetch('staged_cases')
      assert_equal %w[1.13.0 1.14.0 1.15.0],
                   HistoryCorpus::Approved.check(File.join(directory,
                                                           'third-candidate/ruby')).fetch('cohorts').keys.sort

      data = JSON.parse(File.binread(File.join(target, 'index.json')))
      data.fetch('cohorts').fetch('1.14.0')['case_count'] = 3
      HistoryCorpus::Release.write(File.join(target, 'index.json'), data)
      assert_raises(RuntimeError) { HistoryCorpus::Approved.check(target) }
    end
  end

  def test_dedup_against_baseline_and_within_release_and_no_new
    fixture do |directory, baseline, fresh, revision, report|
      core = File.join(directory, 'core')
      File.write(core, <<~RUBY)
        #!#{RbConfig.ruby}
        require 'json'
        ARGV.drop(1).each { |path| puts JSON.generate('path' => path, 'fingerprint' => 'fixture') }
      RUBY
      File.chmod(0o755, core)
      write_case(fresh, revision, workflow: 'Existing')
      write_case(fresh, revision, workflow: 'New', suffix: 1)
      write_case(fresh, revision, workflow: 'New', suffix: 2)
      fresh_report = replay_report(fresh, File.join(directory, 'fresh.json'))
      result = stage(directory, baseline, fresh, revision, report, fresh_report:, core:)
      assert_equal 1, result.fetch('new_cases')
      assert_equal 2, result.fetch('deduplication').fetch('duplicates')

      again = File.join(directory, 'again')
      FileUtils.mkdir_p(again)
      write_case(again, revision, workflow: 'Existing')
      result = stage(directory, baseline, again, revision, report,
                     fresh_report: replay_report(again, File.join(directory, 'again.json')), core:, output: 'no-new')
      assert_equal 'no_new_cases', result.fetch('state')
      assert_equal File.binread(File.join(baseline, 'index.json')),
                   File.binread(File.join(directory, 'no-new/ruby/index.json'))

      empty = File.join(directory, 'empty')
      FileUtils.mkdir_p(empty)
      result = stage(directory, baseline, empty, revision, report, fresh_report: nil, core:, output: 'empty-candidate')
      assert result.fetch('empty_fresh')
      assert_equal 'no_new_cases', result.fetch('state')
    end
  end

  def test_failed_incomplete_duplicate_and_stale_replay_evidence_cannot_stage
    fixture do |directory, baseline, fresh, revision, baseline_report|
      path = write_case(fresh, revision)
      report_path = replay_report(fresh, File.join(directory, 'fresh.json'))
      original = File.binread(report_path)
      %w[failed timed_out].each do |status|
        report = JSON.parse(original)
        report.fetch('sessions').first['status'] = status
        HistoryCorpus::Release.write(report_path, report)
        assert_raises(RuntimeError) do
          stage(directory, baseline, fresh, revision, baseline_report, fresh_report: report_path)
        end
      end
      report = JSON.parse(original)
      report.fetch('sessions').first['cases'] *= 2
      HistoryCorpus::Release.write(report_path, report)
      assert_raises(RuntimeError) { HistoryCorpus::Release.receipts(fresh, report_path) }
      report.fetch('sessions').first['cases'] = []
      HistoryCorpus::Release.write(report_path, report)
      assert_raises(RuntimeError) { HistoryCorpus::Release.receipts(fresh, report_path) }
      File.binwrite(report_path, original)
      File.write(File.join(path, 'history.json'), '{}')
      assert_raises(RuntimeError) { HistoryCorpus::Release.receipts(fresh, report_path) }
    end
  end

  def test_unindexed_other_cohort_history_payload_and_symlink_are_rejected
    fixture do |directory, baseline, _fresh, _revision, _report|
      extra = File.join(baseline, '1.99.0')
      FileUtils.mkdir_p(extra)
      %w[history.json other.payload].each do |name|
        path = File.join(extra, name)
        File.write(path, '{}')
        assert_raises(RuntimeError) { HistoryCorpus::Approved.check(baseline) }
        FileUtils.rm(path)
      end
      indexed = JSON.parse(File.binread(File.join(baseline, 'index.json'))).fetch('files').keys.first
      path = File.join(baseline, indexed)
      outside = File.join(directory, 'outside')
      FileUtils.mv(path, outside)
      File.symlink(outside, path)
      assert_raises(RuntimeError) { HistoryCorpus::Approved.check(baseline) }
    end
  end

  private

  def fixture
    Dir.mktmpdir do |directory|
      baseline = File.join(directory, 'baseline')
      fresh = File.join(directory, 'fresh')
      FileUtils.mkdir_p(fresh)
      revision = HistoryCorpus.git('rev-parse', 'HEAD')
      write_case(baseline, revision, workflow: 'Existing')
      index = {
        'schema_version' => 1, 'case_count' => 1, 'producing_sdk_version' => '1.13.0',
        'sdk_release_revision' => revision,
        'sources' => { revision => { 'ref' => 'refs/heads/history-corpus-source/test' } },
        'files' => HistoryCorpus::Replay.case_checksums(baseline)
      }
      HistoryCorpus::Release.write(File.join(baseline, 'index.json'), index)
      report = replay_report(baseline, File.join(directory, 'baseline.json'))
      HistoryCorpus::Release.write(File.join(baseline, 'validation/eligibility.json'),
                                   { 'strictly_validated_cases' => HistoryCorpus::Release.receipts(baseline, report) })
      yield directory, baseline, fresh, revision, report
    end
  end

  def write_case(directory, revision, version: '1.13.0', workflow: 'New', suffix: 0)
    payload = 'original opaque bytes'
    checksum = HistoryCorpus.digest(payload)
    manifest = {
      'schema_version' => 1, 'sdk_version' => version, 'workflow_environment' => 'local',
      'source_revision' => revision, 'runtime' => { 'sdk_release_revision' => revision },
      'test_id' => 'HistoryFixture#test_case', 'replay_factory' => 'HistoryFactories.example',
      'workflow_type' => workflow,
      'in_memory_storage' => { 'memory' => { 'type' => 'test', 'claims' => {
        'original-key' => { 'file' => "payloads/#{checksum}.payload", 'sha256' => checksum }
      } } }
    }
    bytes = JSON.generate('events' => [{ 'workflowTaskCompletedEventAttributes' => {}, 'eventId' => suffix }])
    HistoryCorpus.write_case(directory, manifest, bytes, payloads: { "payloads/#{checksum}.payload" => payload })
  end

  def replay_report(directory, path)
    HistoryCorpus::Release.write(path, {
                                   'success' => true, 'invalid_cases' => [],
                                   'case_files_sha256' => HistoryCorpus::Replay.case_checksums(directory),
                                   'sessions' => [{
                                     'status' => 'passed',
                                     'cases' => HistoryCorpus::Release.cases(directory).map do |file|
                                       file.delete_prefix("#{directory}/")
                                     end
                                   }]
                                 })
    path
  end

  def stage(directory, baseline, fresh, revision, baseline_report, fresh_report:, core: RbConfig.ruby,
            output: 'candidate')
    version = HistoryCorpus::Release.cases(fresh).first
    version = version ? JSON.parse(File.binread(version)).fetch('sdk_version') : '1.13.0'
    HistoryCorpus::Release.stage(
      baseline:, fresh:, output: File.join(directory, output), version:, revision:, release_revision: revision,
      source_ref: 'refs/heads/history-corpus-source/test', core_history: core, baseline_report:, fresh_report:
    )
  end
end
