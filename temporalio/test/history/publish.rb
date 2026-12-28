# frozen_string_literal: true

require_relative 'release'
require 'net/http'
require 'optparse'

module HistoryCorpus
  # Only this explicit publication boundary may write a corpus checkout or contact its write APIs.
  module Publish
    REPOSITORY = 'temporalio/sdk-history-corpus'
    METADATA = %w[index.json validation/eligibility.json].freeze

    def self.read(root, path)
      JSON.parse(File.binread(File.join(root, path)))
    end

    def self.plan(source, checkout, version:, revision:)
      raise 'Invalid released version/commit' unless /\A\d+\.\d+\.\d+\z/.match?(version) &&
                                                     /\A[0-9a-f]{40}\z/.match?(revision)
      raise 'Failed release artifact' if File.exist?(File.join(source, 'failure.json'))

      proof = read(source, 'publication.json')
      raise 'Unsupported publication receipt' unless proof.fetch('schema_version') == 1

      required = %w[candidate/summary.json candidate/append.json candidate/deduplication.json
                    candidate/ruby/index.json candidate/ruby/validation/eligibility.json
                    staged-replay.json installation.json inventory.json source.json]
      summary = read(source, 'candidate/summary.json')
      required << 'fresh-replay.json' unless summary.fetch('empty_fresh')
      raise 'Incomplete publication receipt' unless proof.fetch('files').keys.sort == required.sort

      required.each do |path|
        checksum = proof.fetch('files').fetch(path)
        unless /\A[0-9a-f]{64}\z/.match?(checksum) &&
               Digest::SHA256.file(File.join(source, path)).hexdigest == checksum
          raise "Release evidence changed: #{path}"
        end
      end
      installation = read(source, 'installation.json')
      inventory = read(source, 'inventory.json')
      provenance = read(source, 'source.json')
      expected_state = summary.fetch('new_cases').zero? ? 'no_new_cases' : 'candidate_requires_review'
      unless summary.fetch('exact_staged_replay') == 'passed' &&
             summary.fetch('producing_sdk_version') == version && summary.fetch('sdk_release_revision') == revision &&
             installation.fetch('version') == version && installation.fetch('release_revision') == revision &&
             provenance.fetch('release') == "v#{version}" && provenance.fetch('sdk_release_revision') == revision &&
             provenance.fetch('source_revision') == summary.fetch('source_revision') &&
             summary.fetch('state') == expected_state &&
             summary.fetch('release_artifact') == installation && summary.fetch('test_instances').positive? &&
             summary.fetch('test_instances') == inventory.fetch('selected_test_instances').size
        raise 'Release identity, full-selection inventory or staged replay is inconsistent'
      end

      Release.verify_capture(source, summary)
      candidate = File.join(source, 'candidate/ruby')
      index = Approved.check(candidate)
      Release.receipts(candidate, File.join(source, 'staged-replay.json'))
      _, excluded, = Dedup.validated_cases(candidate, File.join(candidate, 'validation/eligibility.json'),
                                           baseline: true)
      raise 'Candidate lacks strict producing evidence' unless excluded.empty?

      baseline = File.join(checkout, 'ruby')
      previous = Approved.check(baseline)
      append = read(source, 'candidate/append.json')
      baseline_hash = Digest::SHA256.file(File.join(baseline, 'index.json')).hexdigest
      candidate_hash = Digest::SHA256.file(File.join(candidate, 'index.json')).hexdigest
      return { 'state' => 'no_new_cases', 'new_cases' => 0, 'files' => [] } if baseline_hash == candidate_hash
      raise 'Corpus advanced; rerun against the approved baseline, never overwrite it' unless
        baseline_hash == append.fetch('baseline_index_sha256')

      previous.fetch('files').each do |path, checksum|
        raise "Existing case changed: #{path}" unless index.fetch('files').fetch(path) == checksum
      end
      added = index.fetch('files').except(*previous.fetch('files').keys)
      unless added == append.fetch('added_case_files') && append.fetch('metadata_updates') == METADATA &&
             added.keys.all? { |path| path.start_with?("#{version}/") } &&
             added.keys.grep(%r{/manifest\.json\z}).size == summary.fetch('new_cases') &&
             summary.fetch('new_cases').positive? &&
             index.fetch('case_count') == previous.fetch('case_count') + summary.fetch('new_cases')
        raise 'Append plan does not describe exactly the new release cases'
      end

      added.keys.grep(%r{/manifest\.json\z}).each do |path|
        manifest = read(candidate, path)
        next if manifest.fetch('sdk_version') == version &&
                manifest.fetch('source_revision') == summary.fetch('source_revision') &&
                manifest.fetch('runtime').fetch('sdk_release_revision') == revision &&
                manifest.fetch('runtime').fetch('sdk_package_sha256') == installation.fetch('sdk_package_sha256')

        raise "New case does not come from the producing release artifact: #{path}"
      end
      old_cohorts = Approved.cohorts(previous)
      new_cohorts = Approved.cohorts(index)
      preserved = old_cohorts.all? do |name, cohort|
        current = new_cohorts.fetch(name)
        current.fetch('sdk_release_revision') == cohort.fetch('sdk_release_revision') &&
          current.fetch('case_count') == cohort.fetch('case_count') + (name == version ? summary.fetch('new_cases') : 0)
      end
      unless (new_cohorts.keys - old_cohorts.keys - [version]).empty? && preserved
        raise 'Existing cohort identity/count changed'
      end

      previous.fetch('sources').each do |commit, entry|
        raise 'Existing source identity changed' unless index.fetch('sources').fetch(commit).slice(*entry.keys) == entry
      end
      { 'state' => 'would_open_pr', 'new_cases' => summary.fetch('new_cases'),
        'files' => (added.keys + METADATA).sort, 'baseline_index_sha256' => baseline_hash,
        'candidate_index_sha256' => candidate_hash }
    end

    def self.command(checkout, *arguments, allowed: [0])
      output, error, status = Open3.capture3(*arguments, chdir: checkout)
      raise "#{arguments.first} failed: #{error}" unless allowed.include?(status.exitstatus)

      [output.strip, status.exitstatus]
    end

    def self.verify_public_release!(source, version:, revision:)
      Approved.fetch_sources(File.join(source, 'candidate/ruby'))
      installation = read(source, 'installation.json')
      filename = installation.fetch('sdk_package_filename')
      unless installation.fetch('release_revision') == revision &&
             /\Atemporalio-#{Regexp.escape(version)}-[a-zA-Z0-9_.-]+\.gem\z/.match?(filename)
        raise 'Invalid published platform gem identity'
      end

      uri = URI::HTTPS.build(host: 'rubygems.org', path: "/downloads/#{filename}")
      4.times do
        unless uri.scheme == 'https' && %w[rubygems.org index.rubygems.org gems.rubygems.org].include?(uri.host)
          raise 'Unexpected public gem download redirect'
        end

        response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 30, read_timeout: 120) do |http|
          http.get(uri.request_uri)
        end
        if response.is_a?(Net::HTTPRedirection)
          target = URI.join(uri.to_s, response.fetch('location'))
          raise 'Public gem redirect must remain HTTPS' unless target.is_a?(URI::HTTPS)

          uri = target
          next
        end
        unless response.is_a?(Net::HTTPSuccess) && response.body &&
               Digest::SHA256.hexdigest(response.body) == installation.fetch('sdk_package_sha256')
          raise 'The public release gem does not match the verified producing artifact'
        end

        return
      end
      raise 'Too many public gem redirects'
    end

    def self.run(source:, checkout:, version:, revision:, run_url:, publish: false)
      result = plan(source, checkout, version:, revision:)
      return result if result.fetch('new_cases').zero? || !publish

      unless ENV['GITHUB_REPOSITORY'] == 'temporalio/sdk-ruby' && ENV['GITHUB_EVENT_NAME'] == 'workflow_dispatch' &&
             ENV['GITHUB_SHA'] == revision && ENV['GITHUB_ACTIONS'] == 'true' && !ENV.fetch('GH_TOKEN', '').empty? &&
             %r{\Ahttps://github\.com/temporalio/sdk-ruby/actions/runs/\d+\z}.match?(run_url)
        raise 'Publication requires the successful canonical release workflow and a corpus-scoped App token'
      end

      origin, = command(checkout, 'git', 'remote', 'get-url', 'origin')
      unless %w[https://github.com/temporalio/sdk-history-corpus https://github.com/temporalio/sdk-history-corpus.git]
             .include?(origin)
        raise 'Publication destination must be the canonical corpus HTTPS origin'
      end

      dirty, = command(checkout, 'git', 'status', '--porcelain', '--untracked-files=all')
      raise 'Publication checkout must be clean' unless dirty.empty?

      verify_public_release!(source, version:, revision:)
      command(checkout, 'git', 'fetch', '--no-tags', 'origin', 'main')
      command(checkout, 'git', 'switch', '--detach', 'FETCH_HEAD')
      result = plan(source, checkout, version:, revision:)
      return result if result.fetch('new_cases').zero?

      base, = command(checkout, 'git', 'rev-parse', 'HEAD')
      branch = "ruby-histories/#{version}-#{revision}"
      _, exists = command(checkout, 'git', 'ls-remote', '--exit-code', '--heads', 'origin', branch, allowed: [0, 2])
      if exists.zero?
        command(checkout, 'git', 'fetch', '--no-tags', 'origin', branch)
        changes, = command(checkout, 'git', 'diff', '--name-only', base, 'FETCH_HEAD')
        expected = result.fetch('files').map { |path| "ruby/#{path}" }
        raise 'Existing proposal contains unexpected changes; manual review required' unless
          (changes.lines.map(&:strip) - expected).empty?

        result.fetch('files').each do |path|
          bytes, error, status = Open3.capture3('git', 'show', "FETCH_HEAD:ruby/#{path}", chdir: checkout)
          unless status.success? && bytes == File.binread(File.join(source, 'candidate/ruby', path))
            raise "Existing proposal differs from validated artifact: #{path}: #{error}"
          end
        end
      else
        command(checkout, 'git', 'switch', '-c', branch)
        result.fetch('files').each do |path|
          target = File.join(checkout, 'ruby', path)
          FileUtils.mkdir_p(File.dirname(target))
          FileUtils.cp(File.join(source, 'candidate/ruby', path), target)
        end
        Approved.check(File.join(checkout, 'ruby'))
        Release.receipts(File.join(checkout, 'ruby'), File.join(source, 'staged-replay.json'))
        command(checkout, 'git', 'add', '--', *result.fetch('files').map { |path| "ruby/#{path}" })
        command(checkout, 'git', '-c', 'user.name=github-actions[bot]',
                '-c', 'user.email=41898282+github-actions[bot]@users.noreply.github.com',
                'commit', '-m', "Add Ruby #{version} replay histories")
        remote, = command(checkout, 'git', 'ls-remote', 'origin', 'refs/heads/main')
        raise 'Corpus main advanced while preparing proposal; rerun required' unless remote.split.first == base

        command(checkout, 'git', '-c', 'credential.helper=', '-c',
                'credential.helper=!gh auth git-credential', 'push', 'origin', "HEAD:refs/heads/#{branch}")
      end
      existing, = command(checkout, 'gh', 'pr', 'list', '--repo', REPOSITORY,
                          '--head', branch, '--base', 'main', '--state', 'all', '--json', 'url,state')
      rows = JSON.parse(existing)
      open_pr = rows.find { |row| row.fetch('state') == 'OPEN' }
      return result.merge('state' => 'existing_pr', 'url' => open_pr.fetch('url')) if open_pr
      raise 'A previous proposal was closed; manual review is required before another proposal' unless rows.empty?

      body = "Append #{result.fetch('new_cases')} strictly validated Ruby #{version} cases " \
             "from SDK `#{revision}`.\n\nVerified release run: #{run_url}\n\n" \
             'After review and merge, update the SDK corpus pin in a separate manually reviewed SDK PR.'
      url, = command(checkout, 'gh', 'pr', 'create', '--repo', REPOSITORY, '--base', 'main', '--head', branch,
                     '--title', "Add Ruby #{version} replay histories", '--body', body)
      result.merge('state' => 'opened_pr', 'url' => url)
    end

    def self.main
      # @type var options: Hash[Symbol, untyped]
      options = { publish: false }
      OptionParser.new do |parser|
        %w[source checkout version revision run-url].each do |name|
          parser.on("--#{name} VALUE") { |value| options[name.tr('-', '_').to_sym] = value }
        end
        parser.on('--publish') { options[:publish] = true }
        parser.on('--dry-run') { options[:publish] = false }
      end.parse!
      %i[source checkout].each { |key| options[key] = File.expand_path(options.fetch(key)) }
      result = run(**options)
      if (output = ENV.fetch('GITHUB_OUTPUT', nil))
        File.open(output, 'a') { |file| file.puts("new_cases=#{result.fetch('new_cases')}") }
      end
      puts JSON.pretty_generate(result)
    end
  end
end

HistoryCorpus::Publish.main if $PROGRAM_NAME == __FILE__
