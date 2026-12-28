# frozen_string_literal: true

require_relative 'corpus'

module HistoryCorpus
  module Approved
    SDK_REPOSITORY = 'https://github.com/temporalio/sdk-ruby.git'

    def self.pin(path)
      value = JSON.parse(File.binread(path))
      unless value.fetch('repository') == 'temporalio/sdk-history-corpus' &&
             value.fetch('revision').is_a?(String) && /\A[0-9a-f]{40}\z/.match?(value.fetch('revision')) &&
             value.fetch('language_directory') == 'ruby'
        raise 'Import Ruby corpus first, then pin its immutable 40-character commit SHA; no moving refs or empty pins'
      end

      value
    end

    def self.check(directory)
      root = File.expand_path(directory)
      index = JSON.parse(File.binread(File.join(root, 'index.json')))
      raise 'Unsupported approved Ruby index' unless [1, 2].include?(index.fetch('schema_version'))
      raise 'Approved corpus must contain cases' unless index.fetch('case_count').positive?

      cohorts = self.cohorts(index)
      Dir.glob(File.join(root, '**/*'), File::FNM_DOTMATCH).each do |path|
        raise "Symlink in approved corpus: #{path}" if File.symlink?(path)
      end
      cohorts.each do |version, cohort|
        unless /\A\d+\.\d+\.\d+\z/.match?(version) &&
               /\A[0-9a-f]{40}\z/.match?(cohort.fetch('sdk_release_revision')) && cohort.fetch('case_count').positive?
          raise 'Invalid approved SDK cohort'
        end
      end
      raise 'Cohort counts disagree with approved total' unless
        cohorts.values.sum { |cohort| cohort.fetch('case_count') } == index.fetch('case_count')

      expected = index.fetch('files')
      expected.each do |relative, checksum|
        path = File.expand_path(relative, root)
        parts = relative.split('/')
        parents = parts.inject([root]) { |paths, part| paths + [File.join(paths.last, part)] }
        next if path.start_with?("#{root}/") && !File.symlink?(path) &&
                !parts.intersect?(%w[. ..]) && parents.none? { |parent| File.symlink?(parent) } &&
                /\A[0-9a-f]{64}\z/.match?(checksum) && Digest::SHA256.file(path).hexdigest == checksum

        raise "Approved corpus file checksum/path mismatch: #{relative}"
      end
      actual = cohorts.keys.flat_map do |version|
        Dir.glob(File.join(root, "#{version}/**/*"), File::FNM_DOTMATCH).filter_map do |path|
          raise "Symlink in approved cases: #{path}" if File.symlink?(path)

          path.delete_prefix("#{root}/") if File.file?(path)
        end
      end.sort
      raise 'Unindexed or missing approved case files' unless actual == expected.keys.sort

      manifests = actual.grep(%r{/manifest\.json\z})
      raise 'Approved corpus case count mismatch' unless manifests.size == index.fetch('case_count')

      all_manifests = Dir.glob(File.join(root, '**/manifest.json'), File::FNM_DOTMATCH).map do |path|
        path.delete_prefix("#{root}/")
      end.sort
      raise 'Unindexed histories outside the approved version directory' unless all_manifests == manifests.sort

      all_data = Dir.glob(File.join(root, '**/{history.json,*.payload}'), File::FNM_DOTMATCH).map do |path|
        path.delete_prefix("#{root}/")
      end.sort
      raise 'Unindexed history or payload outside the approved cohorts' unless
        all_data == actual.grep(%r{/(?:history\.json|[^/]+\.payload)\z}).sort

      counts = Hash.new(0)
      manifests.each do |relative|
        path = File.join(root, relative)
        manifest = JSON.parse(File.binread(path))
        HistoryCorpus.validate_manifest!(manifest, File.binread(File.join(File.dirname(path), 'history.json')),
                                         case_directory: File.dirname(path))
        version = relative.split('/').first
        cohort = cohorts.fetch(version)
        source = index.fetch('sources').fetch(manifest.fetch('source_revision'))
        unless manifest.fetch('sdk_version') == version &&
               manifest.fetch('runtime').fetch('sdk_release_revision') == cohort.fetch('sdk_release_revision') &&
               source.fetch('sdk_release_revision',
                            cohort.fetch('sdk_release_revision')) == cohort.fetch('sdk_release_revision')
          raise "Approved corpus release/source identity mismatch: #{relative}"
        end
        unless HistoryCorpus.replayable?(JSON.parse(File.binread(File.join(File.dirname(path), 'history.json'))))
          raise "Approved corpus contains a nondurable prefix: #{relative}"
        end

        counts[version] += 1
      end
      raise 'Incorrect per-cohort case count' unless
        cohorts.all? { |version, cohort| counts[version] == cohort.fetch('case_count') }

      index
    end

    def self.cohorts(index)
      return index.fetch('cohorts') if index.fetch('schema_version') == 2

      { index.fetch('producing_sdk_version') => index.slice('case_count', 'sdk_release_revision') }
    end

    def self.fetch_sources(directory, repository: ROOT, remote: SDK_REPOSITORY)
      index = check(directory)
      index.fetch('sources').each do |revision, entry|
        ref = entry.fetch('ref')
        branch = ref.start_with?('refs/heads/history-corpus-source/') &&
                 %r{\Arefs/heads/[a-zA-Z0-9._/-]+\z}.match?(ref)
        tag = %r{\Arefs/tags/v\d+\.\d+\.\d+\z}.match?(ref)
        unless /\A[0-9a-f]{40}\z/.match?(revision) && (branch || tag) && !ref.include?('..')
          raise "Invalid recorded SDK source/ref: #{revision}"
        end

        HistoryCorpus.git('fetch', '--no-tags', remote, ref, repository:)
        fetched = HistoryCorpus.git('rev-parse', 'FETCH_HEAD^{commit}', repository:)
        raise "Durable SDK source ref moved: #{ref}" unless fetched == revision

        release = entry.fetch('sdk_release_revision') do
          index.fetch('sdk_release_revision')
        end
        next if revision == release

        parent = HistoryCorpus.git('rev-parse', "#{revision}^", repository:)
        raise "Recorded source does not descend from the producing release: #{revision}" unless parent == release
      end
      index
    end
  end
end

if $PROGRAM_NAME == __FILE__
  command, path, repository = ARGV
  abort 'Supply a pin or corpus path' unless path

  case command
  when 'pin'
    puts HistoryCorpus::Approved.pin(path).fetch('revision')
  when 'check'
    puts "#{HistoryCorpus::Approved.check(path).fetch('case_count')} approved Ruby histories verified"
  when 'fetch-sources'
    HistoryCorpus::Approved.fetch_sources(path, repository: repository || HistoryCorpus::ROOT)
  else
    abort 'Usage: ruby test/history/approved.rb pin PIN_JSON | check CORPUS | fetch-sources CORPUS [SDK_REPOSITORY]'
  end
end
