# frozen_string_literal: true

require 'history/dedup'
require 'rbconfig'
require 'test'

class HistoryDedupTest < Test
  def with_core(body)
    Dir.mktmpdir do |directory|
      executable = File.join(directory, 'core-history')
      File.write(executable,
                 "#!#{RbConfig.ruby}\nrequire 'json'\nraise 'operation' unless ARGV.shift == 'fingerprint'\n#{body}")
      File.chmod(0o700, executable)
      yield executable
    end
  end

  def with_source_revisions
    Dir.mktmpdir do |repository|
      HistoryCorpus.git('init', '--quiet', repository:)
      path = File.join(repository, 'temporalio/test/source_fixture.rb')
      FileUtils.mkdir_p(File.dirname(path))
      revisions = %w[first second].map do |version|
        File.write(path, "# #{version} source snapshot\n")
        HistoryCorpus.git('add', '--', 'temporalio/test/source_fixture.rb', repository:)
        HistoryCorpus.git('-c', 'user.name=History fixture', '-c', 'user.email=history-fixture@example.invalid',
                          '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=/dev/null',
                          'commit', '--quiet', '-m', "#{version} fixture source", repository:)
        HistoryCorpus.git('rev-parse', 'HEAD', repository:)
      end
      yield repository, revisions.fetch(0), revisions.fetch(1)
    end
  end

  def make_case(directory, value, factory: 'HistoryFixture.replay_test', revision: nil)
    revision ||= HistoryCorpus.git('rev-parse', 'HEAD')
    HistoryCorpus.write_case(
      directory,
      {
        'schema_version' => 1, 'sdk_version' => 'unit', 'workflow_environment' => 'local',
        'source_revision' => revision, 'test_id' => 'unit#test', 'replay_factory' => factory,
        'workflow_type' => 'UnitWorkflow'
      },
      JSON.generate({ 'events' => [{ 'eventId' => value, 'workflowTaskCompletedEventAttributes' => {} }] })
    )
  end

  def write_receipts(directory, cases)
    path = File.join(directory, 'receipts.json')
    entries = cases.map do |entry|
      manifest_path = File.join(entry, 'manifest.json')
      manifest = JSON.parse(File.read(manifest_path))
      {
        'case' => manifest_path.delete_prefix("#{directory}/"),
        'producing_session' => 'passed', 'current_session' => 'passed',
        'source_revision' => manifest.fetch('source_revision'), 'test_id' => manifest.fetch('test_id'),
        'history_sha256' => manifest.fetch('history_sha256'),
        'manifest_sha256' => Digest::SHA256.file(manifest_path).hexdigest
      }
    end
    File.write(path, JSON.generate({ 'strictly_validated_cases' => entries }))
    path
  end

  def test_shared_fingerprints_still_require_source_config_and_replay_receipts
    with_core("ARGV.each { |path| puts JSON.generate({path: path, fingerprint: 'core-v1:same'}) }\n") do |executable|
      with_source_revisions do |repository, revision, other_revision|
        Dir.mktmpdir do |directory|
          first = make_case(directory, '1', revision:)
          second = make_case(directory, '2', revision:)
          other_factory = make_case(directory, '3', factory: 'HistoryFixture.replay_other', revision:)
          other_source = make_case(directory, '4', revision: other_revision)
          make_case(directory, 'unvalidated', revision:)
          receipts = write_receipts(directory, [first, second, other_factory, other_source])
          result = HistoryCorpus::Dedup.plan(directory, core_history: executable, receipts:, repository:)
          assert_equal 4, result.fetch('counts').fetch('candidates')
          assert_equal 1, result.fetch('counts').fetch('duplicates')
          assert_equal 3, result.fetch('counts').fetch('kept')
          assert_equal 2, result.fetch('counts').fetch('source_snapshots')
          assert_equal 0, result.fetch('counts').fetch('unresolved')
          assert_equal 1, result.fetch('counts').fetch('excluded_without_strict_receipt')
          assert_equal Digest::SHA256.file(executable).hexdigest, result.fetch('comparator').fetch('sha256')
          assert_equal 5, Dir.glob("#{directory}/**/history.json").size
        end
      end
    end
  end

  def test_per_path_core_errors_retain_cases_and_other_paths_still_compare
    body = <<~RUBY
      ARGV.each do |path|
        row = path.include?('error') ? {path: path, error: 'unsupported history'} : {path: path, fingerprint: 'core-v1:ok'}
        puts JSON.generate(row)
      end
    RUBY
    with_core(body) do |executable|
      paths = ['ok', 'error', *130.times.map { |index| "path-#{index}" }]
      result = HistoryCorpus::Dedup.core_fingerprints(executable, paths)
      assert_equal 'unsupported history', result.fetch('error').fetch('error')
      assert_equal 'core-v1:ok', result.fetch('ok').fetch('fingerprint')
      assert_equal paths.size, result.size
    end
    with_core("ARGV.each { |path| puts JSON.generate({path: path, error: 'unsupported history'}) }\n") do |executable|
      Dir.mktmpdir do |directory|
        cases = [make_case(directory, '1'), make_case(directory, '2')]
        receipts = write_receipts(directory, cases)
        result = HistoryCorpus::Dedup.plan(directory, core_history: executable, receipts:)
        assert_equal 2, result.fetch('counts').fetch('kept')
        assert_equal 2, result.fetch('counts').fetch('unresolved')
        assert_equal 0, result.fetch('counts').fetch('duplicates')
      end
    end
  end

  def test_malformed_missing_duplicate_and_failed_process_rows_are_unresolved
    [
      "puts 'not json'\n",
      "2.times { puts JSON.generate({path: ARGV.first, fingerprint: 'one'}) }\n",
      "puts JSON.generate({path: 'unexpected', fingerprint: 'one'})\n",
      "exit 2\n",
      "nil\n"
    ].each do |body|
      with_core(body) do |executable|
        result = HistoryCorpus::Dedup.core_fingerprints(executable, ['expected'])
        assert result.fetch('expected').key?('error')
      end
    end
  end

  def test_receipts_bind_exact_history_and_manifest_bytes
    Dir.mktmpdir do |directory|
      entry = make_case(directory, '1')
      receipts = write_receipts(directory, [entry])
      File.write(File.join(entry, 'manifest.json'), "#{File.read(File.join(entry, 'manifest.json'))}\n")
      assert_raises(ArgumentError) { HistoryCorpus::Dedup.validated_cases(directory, receipts, baseline: false) }
      assert_raises(ArgumentError) do
        HistoryCorpus::Dedup.plan(directory, core_history: File.join(directory, 'missing'), receipts:)
      end
    end
  end
end
