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
      raise 'Unsupported approved Ruby index' unless index.fetch('schema_version') == 1
      raise 'Approved corpus must contain cases' unless index.fetch('case_count').positive?

      version = index.fetch('producing_sdk_version')
      raise 'Invalid producing SDK version' unless /\A\d+\.\d+\.\d+\z/.match?(version)

      expected = index.fetch('files')
      expected.each do |relative, checksum|
        path = File.expand_path(relative, root)
        unless path.start_with?("#{root}/") && !File.symlink?(path) &&
               /\A[0-9a-f]{64}\z/.match?(checksum) && Digest::SHA256.file(path).hexdigest == checksum
          raise "Approved corpus file checksum/path mismatch: #{relative}"
        end
      end
      actual = Dir.glob(File.join(root, "#{version}/**/*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }
                  .map { |path| path.delete_prefix("#{root}/") }.sort
      raise 'Unindexed or missing approved case files' unless actual == expected.keys.sort

      manifests = actual.grep(%r{/manifest\.json\z})
      raise 'Approved corpus case count mismatch' unless manifests.size == index.fetch('case_count')

      all_manifests = Dir.glob(File.join(root, '**/manifest.json')).map { |path| path.delete_prefix("#{root}/") }.sort
      raise 'Unindexed histories outside the approved version directory' unless all_manifests == manifests.sort

      manifests.each do |relative|
        path = File.join(root, relative)
        manifest = JSON.parse(File.binread(path))
        HistoryCorpus.validate_manifest!(manifest, File.binread(File.join(File.dirname(path), 'history.json')),
                                         case_directory: File.dirname(path))
        unless manifest.fetch('sdk_version') == index.fetch('producing_sdk_version') &&
               manifest.fetch('runtime').fetch('sdk_release_revision') == index.fetch('sdk_release_revision') &&
               index.fetch('sources').key?(manifest.fetch('source_revision'))
          raise "Approved corpus release/source identity mismatch: #{relative}"
        end
        unless HistoryCorpus.replayable?(JSON.parse(File.binread(File.join(File.dirname(path), 'history.json'))))
          raise "Approved corpus contains a nondurable prefix: #{relative}"
        end
      end
      index
    end

    def self.fetch_sources(directory, repository: ROOT, remote: SDK_REPOSITORY)
      index = check(directory)
      index.fetch('sources').each do |revision, entry|
        ref = entry.fetch('ref')
        unless /\A[0-9a-f]{40}\z/.match?(revision) && ref.start_with?('refs/heads/history-corpus-source/') &&
               %r{\Arefs/heads/[a-zA-Z0-9._/-]+\z}.match?(ref) && !ref.include?('..')
          raise "Invalid recorded SDK source/ref: #{revision}"
        end

        HistoryCorpus.git('fetch', '--no-tags', remote, ref, repository:)
        fetched = HistoryCorpus.git('rev-parse', 'FETCH_HEAD^{commit}', repository:)
        raise "Durable SDK source ref moved: #{ref}" unless fetched == revision

        parent = HistoryCorpus.git('rev-parse', "#{revision}^", repository:)
        raise "Recorded source does not descend from the producing release: #{revision}" unless
          parent == index.fetch('sdk_release_revision')
      end
      index
    end
  end
end

if $PROGRAM_NAME == __FILE__
  command, path, repository = ARGV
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
