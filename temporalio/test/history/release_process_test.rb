# frozen_string_literal: true

require 'history/publish'
require 'history/release_process'
require 'minitest/mock'
require 'test'

class HistoryReleaseProcessTest < Test
  def test_publication_write_apis_are_explicit_and_append_only
    publication_fixture do |source, checkout, version, revision|
      before = HistoryCorpus::Approved.check(File.join(checkout, 'ruby')).fetch('files')
      calls = []
      runner = lambda do |_directory, *arguments, **_options|
        calls << arguments
        if arguments == %w[git remote get-url origin]
          ['https://github.com/temporalio/sdk-history-corpus.git', 0]
        elsif arguments == %w[git rev-parse HEAD]
          [revision, 0]
        elsif arguments[0, 4] == %w[git ls-remote --exit-code --heads]
          ['', 2]
        elsif arguments == %w[git ls-remote origin refs/heads/main]
          ["#{revision}\trefs/heads/main", 0]
        elsif arguments[0, 3] == %w[gh pr list]
          ['[]', 0]
        elsif arguments[0, 3] == %w[gh pr create]
          ['unit-proposal-url', 0]
        else
          ['', 0]
        end
      end
      with_publication_environment(revision) do
        HistoryCorpus::Publish.stub(:command, runner) do
          HistoryCorpus::Publish.stub(:verify_public_release!, nil) do
            result = HistoryCorpus::Publish.run(
              source:, checkout:, version:, revision:, publish: true,
              run_url: 'https://github.com/temporalio/sdk-ruby/actions/runs/1'
            )
            assert_equal 'opened_pr', result.fetch('state')
            assert_equal 'unit-proposal-url', result.fetch('url')
          end
        end
      end
      assert_equal(1, calls.count { |arguments| arguments.include?('push') })
      assert_equal(1, calls.count { |arguments| arguments[0, 3] == %w[gh pr create] })
      refute calls.flatten.include?('--force')
      refute calls.flatten.include?('merge')
      before.each do |path, checksum|
        assert_equal checksum, Digest::SHA256.file(File.join(checkout, 'ruby', path)).hexdigest
      end
    end
  end

  def test_publication_dry_run_never_changes_checkout
    publication_fixture do |source, checkout, version, revision|
      before = HistoryCorpus::Replay.case_checksums(File.join(checkout, 'ruby'))
      index = File.binread(File.join(checkout, 'ruby/index.json'))
      result = HistoryCorpus::Publish.run(source:, checkout:, version:, revision:, run_url: 'unused-in-dry-run')
      assert_equal 'would_open_pr', result.fetch('state')
      assert_equal 1, result.fetch('new_cases')
      output, error, status = Open3.capture3(
        RbConfig.ruby, File.join(HistoryCorpus::ROOT, '.github/scripts/publish_history_corpus.rb'),
        '--dry-run', '--source', source, '--checkout', checkout,
        '--version', version, '--revision', revision, '--run-url', 'unused-in-dry-run'
      )
      assert status.success?, error
      assert_equal 'would_open_pr', JSON.parse(output).fetch('state')
      assert_equal before, HistoryCorpus::Replay.case_checksums(File.join(checkout, 'ruby'))
      assert_equal index, File.binread(File.join(checkout, 'ruby/index.json'))
      refute Dir.exist?(File.join(checkout, '.git'))
    end
  end

  def test_no_new_publication_is_noop_without_credentials_even_when_publish_requested
    publication_fixture(no_new: true) do |source, checkout, version, revision|
      result = HistoryCorpus::Publish.run(source:, checkout:, version:, revision:, run_url: '', publish: true)
      assert_equal 'no_new_cases', result.fetch('state')
      assert_equal 0, result.fetch('new_cases')
      refute Dir.exist?(File.join(checkout, '.git'))
    end
  end

  def test_already_merged_exact_proposal_creates_nothing_on_retry
    publication_fixture do |source, checkout, version, revision|
      FileUtils.rm_rf(File.join(checkout, 'ruby'))
      FileUtils.cp_r(File.join(source, 'candidate/ruby'), File.join(checkout, 'ruby'))
      result = HistoryCorpus::Publish.run(source:, checkout:, version:, revision:, run_url: '', publish: true)
      assert_equal 'no_new_cases', result.fetch('state')
      assert_equal 0, result.fetch('new_cases')
      refute Dir.exist?(File.join(checkout, '.git'))
    end
  end

  def test_publication_rejects_failed_changed_and_stale_artifacts
    publication_fixture do |source, checkout, version, revision|
      File.write(File.join(source, 'failure.json'), '{}')
      assert_raises(RuntimeError) { HistoryCorpus::Publish.plan(source, checkout, version:, revision:) }
      FileUtils.rm(File.join(source, 'failure.json'))
      summary = File.join(source, 'candidate/summary.json')
      original = File.binread(summary)
      File.write(summary, "#{original}\n")
      assert_raises(RuntimeError) { HistoryCorpus::Publish.plan(source, checkout, version:, revision:) }
      File.binwrite(summary, original)
      index = File.join(checkout, 'ruby/index.json')
      value = JSON.parse(File.binread(index)).merge('review_note' => 'baseline advanced')
      HistoryCorpus::Release.write(index, value)
      error = assert_raises(RuntimeError) { HistoryCorpus::Publish.plan(source, checkout, version:, revision:) }
      assert_includes error.message, 'Corpus advanced'
    end
  end

  def test_retained_case_success_cannot_hide_a_failed_fresh_session
    publication_fixture do |source, _checkout, _version, _revision|
      path = File.join(source, 'fresh-replay.json')
      report = JSON.parse(File.binread(path))
      report.fetch('sessions').first['status'] = 'timed_out'
      HistoryCorpus::Release.write(path, report)
      error = assert_raises(RuntimeError) { HistoryCorpus::Release.seal(source) }
      assert_includes error.message, 'complete clean sessions'
    end
  end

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

  def with_publication_environment(revision)
    values = {
      'GITHUB_REPOSITORY' => 'temporalio/sdk-ruby', 'GITHUB_EVENT_NAME' => 'workflow_dispatch',
      'GITHUB_SHA' => revision, 'GITHUB_ACTIONS' => 'true', 'GH_TOKEN' => 'unit-not-a-real-token'
    }
    previous = values.to_h { |key, _| [key, ENV.fetch(key, nil)] }
    ENV.update(values)
    yield
  ensure
    previous.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
  end

  def publication_fixture(no_new: false)
    fixture do |directory, baseline, fresh, revision, baseline_report|
      version = no_new ? '1.13.0' : '1.14.0'
      write_case(fresh, revision, version:, workflow: no_new ? 'Existing' : 'New', suffix: no_new ? 0 : 9)
      path = HistoryCorpus::Release.cases(fresh).fetch(0)
      manifest = JSON.parse(File.binread(path))
      manifest.fetch('runtime')['sdk_package_sha256'] = 'f' * 64
      HistoryCorpus::Release.write(path, manifest)
      if no_new
        original = HistoryCorpus::Release.cases(baseline).fetch(0)
        HistoryCorpus::Release.write(original, manifest)
        index = JSON.parse(File.binread(File.join(baseline, 'index.json')))
        index['files'] = HistoryCorpus::Replay.case_checksums(baseline)
        HistoryCorpus::Release.write(File.join(baseline, 'index.json'), index)
        baseline_report = replay_report(baseline, baseline_report)
        HistoryCorpus::Release.write(File.join(baseline, 'validation/eligibility.json'), {
                                       'strictly_validated_cases' =>
                                        HistoryCorpus::Release.receipts(baseline, baseline_report)
                                     })
      end
      source = File.join(directory, 'release')
      FileUtils.mkdir_p(source)
      fresh_report = replay_report(fresh, File.join(source, 'fresh-replay.json'))
      FileUtils.cp_r(fresh, File.join(source, 'fresh'))
      summary = stage(directory, baseline, fresh, revision, baseline_report,
                      fresh_report:, output: 'release/candidate')
      replay_report(File.join(source, 'candidate/ruby'), File.join(source, 'staged-replay.json'))
      installation = {
        'version' => version, 'release_revision' => revision,
        'sdk_package_filename' => "temporalio-#{version}-arm64-darwin.gem", 'sdk_package_sha256' => 'f' * 64
      }
      HistoryCorpus::Release.write(File.join(source, 'installation.json'), installation)
      HistoryCorpus::Release.write(File.join(source, 'source.json'),
                                   { 'release' => "v#{version}", 'source_revision' => revision,
                                     'sdk_release_revision' => revision })
      HistoryCorpus::Release.write(File.join(source, 'inventory.json'), { 'selected_test_instances' => ['Unit#test'] })
      summary = summary.merge('exact_staged_replay' => 'passed', 'release_artifact' => installation,
                              'test_instances' => 1, 'assertions' => 1)
      HistoryCorpus::Release.write(File.join(source, 'candidate/summary.json'), summary)
      HistoryCorpus::Release.seal(source)
      checkout = File.join(directory, 'checkout')
      FileUtils.mkdir_p(checkout)
      FileUtils.cp_r(baseline, File.join(checkout, 'ruby'))
      yield source, checkout, version, revision
    end
  end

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
      'test_id' => 'HistoryFixture#test_case', 'replay_factory' => 'HistoryFixture.replay_example',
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
