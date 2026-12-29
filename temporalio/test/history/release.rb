# frozen_string_literal: true

require_relative 'approved'
require_relative 'dedup'
require_relative 'replay'
require 'rbconfig'

module HistoryCorpus
  # Release artifacts, not checkout lib/, are the SDK under test on this path.
  module Release
    def self.clean_revision(repository: ROOT)
      changed = HistoryCorpus.git('status', '--porcelain', '--untracked-files=no', repository:)
      raise "Commit checkout changes before capture:\n#{changed}" unless changed.empty?

      HistoryCorpus.git('rev-parse', 'HEAD', repository:)
    end

    def self.write(path, value)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "#{JSON.pretty_generate(value)}\n")
    end

    def self.seal(work)
      raise 'Failed release artifacts cannot be proposed' if File.exist?(File.join(work, 'failure.json'))

      candidate = File.join(work, 'candidate')
      summary = JSON.parse(File.binread(File.join(candidate, 'summary.json')))
      raise 'Exact staged replay is not complete' unless summary.fetch('exact_staged_replay') == 'passed'

      verify_capture(work, summary)
      Approved.check(File.join(candidate, 'ruby'))
      receipts(File.join(candidate, 'ruby'), File.join(work, 'staged-replay.json'))
      files = %w[candidate/summary.json candidate/append.json candidate/deduplication.json
                 candidate/ruby/index.json candidate/ruby/validation/eligibility.json
                 staged-replay.json installation.json inventory.json source.json]
      files << 'fresh-replay.json' unless summary.fetch('empty_fresh')
      proof = {
        'schema_version' => 1,
        'files' => files.to_h { |path| [path, Digest::SHA256.file(File.join(work, path)).hexdigest] }
      }
      write(File.join(work, 'publication.json'), proof)
      proof
    end

    def self.verify_capture(work, summary)
      fresh = File.join(work, 'fresh')
      paths = validate_fresh(fresh, version: summary.fetch('producing_sdk_version'),
                                    revision: summary.fetch('source_revision'),
                                    release_revision: summary.fetch('sdk_release_revision'))
      unless paths.empty? == summary.fetch('empty_fresh') &&
             paths.size == summary.fetch('deduplication').fetch('candidates')
        raise 'Full fresh capture does not match the reviewed selection/deduplication counts'
      end

      receipts(fresh, File.join(work, 'fresh-replay.json')) unless paths.empty?
      paths.each do |path|
        manifest = JSON.parse(File.binread(path))
        unless manifest.fetch('runtime').fetch('sdk_package_sha256') ==
               summary.fetch('release_artifact').fetch('sdk_package_sha256')
          raise "Fresh case was not produced by the verified release gem: #{path}"
        end
      end
      paths
    end

    def self.cases(directory)
      Dir.glob(File.join(File.expand_path(directory), '**/manifest.json'))
    end

    def self.receipts(directory, report_path)
      report = JSON.parse(File.binread(report_path))
      paths = cases(directory)
      sessions = report.fetch('sessions')
      actual = sessions.flat_map { |session| session.fetch('cases') }
      expected = paths.map { |path| path.delete_prefix("#{File.expand_path(directory)}/") }
      unless report.fetch('success') && report.fetch('invalid_cases').empty? &&
             report.fetch('case_files_sha256') == Replay.case_checksums(directory) &&
             sessions.all? { |session| session.fetch('status') == 'passed' } &&
             actual.sort == expected && actual.uniq.size == actual.size && !expected.empty?
        raise 'Replay must cover every case exactly once in complete clean sessions; inspect replay diagnostics'
      end

      paths.map do |path|
        manifest = JSON.parse(File.binread(path))
        {
          'case' => path.delete_prefix("#{File.expand_path(directory)}/"),
          'source_revision' => manifest.fetch('source_revision'), 'test_id' => manifest.fetch('test_id'),
          'history_sha256' => Digest::SHA256.file(File.join(File.dirname(path), 'history.json')).hexdigest,
          'manifest_sha256' => Digest::SHA256.file(path).hexdigest,
          'producing_session' => 'passed', 'current_session' => 'passed'
        }
      end
    end

    def self.replay(directory, output:, version:, environment:, repository: ROOT)
      report = "#{output}.json"
      env = environment.merge(
        'TEMPORAL_TEST_HISTORY_DIR' => nil, 'TEMPORAL_HISTORY_REPLAY_STRICT' => '1',
        'TEMPORAL_HISTORY_REPLAY_SDK_VERSION' => version, 'TEMPORAL_HISTORY_REPLAY_REPORT' => report
      )
      command = [RbConfig.ruby]
      if (checkout = environment['TEMPORAL_HISTORY_REPLAY_CHECKOUT_ROOT'])
        command.push('-I', File.join(checkout, 'temporalio/lib'))
      end
      command.push(File.join(File.dirname(__FILE__), 'replay.rb'), directory, repository)
      File.open("#{output}.log", 'w') do |log|
        unless system(env, *command, out: log, err: log)
          raise "Strict replay failed: #{output}.{json,log}; no candidate may be published"
        end
      end
      receipts(directory, report)
    end

    def self.validate_fresh(directory, version:, revision:, release_revision:)
      paths = cases(directory)
      paths.each do |path|
        manifest = JSON.parse(File.binread(path))
        HistoryCorpus.validate_manifest!(manifest, File.binread(File.join(File.dirname(path), 'history.json')),
                                         case_directory: File.dirname(path))
        next if manifest.fetch('sdk_version') == version && manifest.fetch('source_revision') == revision &&
                manifest.fetch('runtime').fetch('sdk_release_revision') == release_revision &&
                manifest.fetch('workflow_environment') == 'local'

        raise "Fresh case has the wrong producer/source/topology: #{path}"
      end
      paths
    end

    def self.stage(baseline:, fresh:, output:, version:, revision:, release_revision:, source_ref:,
                   fresh_report:, baseline_report:, core_history:, repository: ROOT)
      raise 'Staging output must not already exist' if File.exist?(output)
      unless /\A\d+\.\d+\.\d+\z/.match?(version) && /\A[0-9a-f]{40}\z/.match?(revision) &&
             /\A[0-9a-f]{40}\z/.match?(release_revision) &&
             (source_ref == "refs/tags/v#{version}" ||
              %r{\Arefs/heads/history-corpus-source/[a-zA-Z0-9._/-]+\z}.match?(source_ref)) &&
             !source_ref.include?('..')
        raise 'Invalid release/source/ref identity'
      end

      index = Approved.check(baseline)
      baseline_index_sha256 = Digest::SHA256.file(File.join(baseline, 'index.json')).hexdigest
      cohorts = Approved.cohorts(index)
      if cohorts.key?(version) && cohorts.fetch(version).fetch('sdk_release_revision') != release_revision
        raise 'Cannot replace an existing released cohort'
      end

      fresh_paths = validate_fresh(fresh, version:, revision:, release_revision:)
      baseline_current = receipts(baseline, baseline_report)
      original_receipts = File.join(baseline, 'validation/eligibility.json')
      original, excluded, = Dedup.validated_cases(baseline, original_receipts, baseline: true)
      raise 'Pinned baseline lacks exact producing replay evidence' unless excluded.empty?

      # The trusted baseline carries producing validation; this release supplies only the new current-role replay.
      raise 'Baseline producing/current case sets differ' unless original.size == baseline_current.size

      raise 'Fresh cases need their complete replay report' if !fresh_paths.empty? && !fresh_report

      fresh_receipts = fresh_report && !fresh_paths.empty? ? receipts(fresh, fresh_report) : []
      FileUtils.mkdir_p(output)
      fresh_receipt_path = File.join(output, 'fresh-eligibility.json')
      baseline_receipt_path = File.join(output, 'baseline-eligibility.json')
      write(fresh_receipt_path, { 'strictly_validated_cases' => fresh_receipts })
      write(baseline_receipt_path, { 'strictly_validated_cases' => baseline_current })
      plan = if fresh_paths.empty?
               { 'counts' => { 'candidates' => 0, 'kept' => 0, 'duplicates' => 0, 'unresolved' => 0 },
                 'decisions' => [], 'empty_fresh' => true }
             else
               Dedup.plan(fresh, core_history:, receipts: fresh_receipt_path,
                                 against: baseline, against_receipts: baseline_receipt_path, repository:)
             end
      write(File.join(output, 'deduplication.json'), plan)
      target = File.join(output, 'ruby')
      FileUtils.cp_r(baseline, target)
      files = index.fetch('files').dup
      added = []
      plan.fetch('decisions').each do |decision|
        next if decision.fetch('decision') == 'duplicate'

        folder = decision.fetch('case')
        path = File.join(folder, 'manifest.json')
        manifest = JSON.parse(File.binread(path))
        unless Digest::SHA256.file(path).hexdigest == decision.fetch('manifest_sha256') &&
               Digest::SHA256.file(File.join(folder, 'history.json')).hexdigest == decision.fetch('history_sha256')
          raise 'Deduplication input changed before staging'
        end

        relative = folder.delete_prefix("#{File.expand_path(fresh)}/")
        unless %r{\A#{Regexp.escape(version)}/[0-9a-f]{64}/[0-9a-f]{64}\z}.match?(relative)
          raise "Invalid fresh case location: #{relative}"
        end

        allowed = %w[history.json manifest.json] + manifest.fetch('in_memory_storage', {}).values.flat_map do |entry|
          entry.fetch('claims').values.map { |claim| claim.fetch('file') }
        end
        allowed.uniq!
        actual = Dir.glob(File.join(folder, '**/*'), File::FNM_DOTMATCH).filter_map do |file|
          raise "Symlink in fresh case: #{file}" if File.symlink?(file)

          file.delete_prefix("#{folder}/") if File.file?(file)
        end
        raise 'Unexpected files in fresh case' unless actual.sort == allowed.sort

        destination = File.join(target, relative)
        if File.exist?(destination)
          same = allowed.all? do |name|
            File.binread(File.join(destination, name)) == File.binread(File.join(folder, name))
          end
          raise "Cannot overwrite an existing immutable case: #{relative}" unless same

          next
        end
        FileUtils.mkdir_p(File.dirname(destination))
        FileUtils.cp_r(folder, destination)
        allowed.each { |name| files["#{relative}/#{name}"] = Digest::SHA256.file(File.join(destination, name)).hexdigest }
        added << "#{relative}/manifest.json"
      end
      if added.any?
        cohorts[version] ||= { 'sdk_release_revision' => release_revision, 'case_count' => 0 }
        cohorts.fetch(version)['case_count'] += added.size
        sources = index.fetch('sources').transform_values do |entry|
          entry.merge('sdk_release_revision' => entry.fetch('sdk_release_revision', index['sdk_release_revision']))
        end
        entry = { 'ref' => source_ref, 'sdk_release_revision' => release_revision }
        if sources.key?(revision) && sources.fetch(revision).slice(*entry.keys) != entry
          raise 'Cannot replace an existing source identity'
        end

        sources[revision] ||= entry
        index = index.except('producing_sdk_version', 'sdk_release_revision').merge(
          'schema_version' => 2, 'cohorts' => cohorts, 'sources' => sources,
          'case_count' => index.fetch('case_count') + added.size, 'files' => files.sort.to_h
        )
        write(File.join(target, 'index.json'), index)
        retained = fresh_receipts.select { |row| added.include?(row.fetch('case')) }
        write(File.join(target, 'validation/eligibility.json'),
              { 'strictly_validated_cases' => baseline_current + retained })
      end
      Approved.check(target)
      # A local dry-run baseline can change concurrently; never stage against changed bytes.
      unchanged = Approved.check(baseline).fetch('files').all? do |relative, checksum|
        files.fetch(relative) == checksum && Digest::SHA256.file(File.join(target, relative)).hexdigest == checksum
      end
      unless unchanged && baseline_index_sha256 == Digest::SHA256.file(File.join(baseline, 'index.json')).hexdigest
        raise 'Baseline changed during staging'
      end

      write(File.join(output, 'append.json'), {
              'baseline_index_sha256' => baseline_index_sha256,
              'added_case_files' => files.except(*Approved.check(baseline).fetch('files').keys),
              'metadata_updates' => added.empty? ? [] : %w[index.json validation/eligibility.json],
              'existing_cases' => 'All original indexed history, manifest and payload bytes preserved'
            })

      summary = {
        'state' => added.empty? ? 'no_new_cases' : 'candidate_requires_review', 'new_cases' => added.size,
        'exact_staged_replay' => 'pending',
        'producing_sdk_version' => version, 'sdk_release_revision' => release_revision,
        'empty_fresh' => fresh_paths.empty?, 'baseline_cases' => baseline_current.size,
        'staged_cases' => index.fetch('case_count'), 'deduplication' => plan.fetch('counts'),
        'source_revision' => revision, 'source_ref' => source_ref,
        'next' => 'Replay exact staged tree; verify public source ref; review append-only change; ' \
                  'merge corpus; separately update SDK pin'
      }
      write(File.join(output, 'summary.json'), summary)
      summary
    end
  end
end
