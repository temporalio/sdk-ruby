# frozen_string_literal: true

require_relative 'corpus'

module HistoryCorpus
  # Create a local commit containing only released sources and collection plumbing.
  module PrepareRelease
    def self.run(tag, destination)
      release = HistoryCorpus.git('rev-parse', "#{tag}^{commit}")
      version = tag.delete_prefix('v')
      paths = Dir.glob(File.join(__dir__, '*.rb')).map { |path| path.delete_prefix("#{ROOT}/") }
      Dir.mktmpdir('ruby-history-index-') do |tmp|
        env = { 'GIT_INDEX_FILE' => File.join(tmp, 'index') }
        system(env, 'git', '-C', ROOT, 'read-tree', release) || raise('Cannot read release tree')
        paths.each do |path|
          blob = HistoryCorpus.git('hash-object', '-w', File.join(ROOT, path))
          system(env, 'git', '-C', ROOT, 'update-index', '--add', '--cacheinfo', "100644,#{blob},#{path}") ||
            raise("Cannot stage #{path}")
        end
        helper = HistoryCorpus.git('show', "#{release}:temporalio/test/test.rb")
        hook = "\nif !ENV.fetch('TEMPORAL_TEST_HISTORY_DIR', '').empty? || " \
               "ARGV.any? { |arg| arg.start_with?('--export-histories=') }\n  " \
               "require 'history/plugin'\n  HistoryCorpus.install!\nend\n"
        unless helper.include?("require 'history/plugin'")
          File.write(File.join(tmp, 'test.rb'), "#{helper}\n#{hook}")
          blob = HistoryCorpus.git('hash-object', '-w', File.join(tmp, 'test.rb'))
          system(env, 'git', '-C', ROOT, 'update-index', '--cacheinfo', "100644,#{blob},temporalio/test/test.rb") ||
            raise('Cannot stage test helper')
        end
        tree, error, status = Open3.capture3(env, 'git', '-C', ROOT, 'write-tree')
        raise error unless status.success?

        commit = HistoryCorpus.git('commit-tree', tree.strip, '-p', release, '-m',
                                   "Add history collection plumbing to #{tag}")
        branch = "history-corpus-source/#{version}-#{commit}"
        HistoryCorpus.git('branch', branch, commit) if HistoryCorpus.git('branch', '--list', branch).empty?
        FileUtils.mkdir_p(destination)
        archive = File.join(File.expand_path(destination), 'source.tar')
        system('git', '-C', ROOT, 'archive', '--format=tar', "-o#{archive}", commit, 'temporalio') ||
          raise('Cannot archive test sources')
        system('tar', '-xf', archive, '-C', destination) || raise('Cannot extract test sources')
        metadata = { 'release' => tag, 'sdk_release_revision' => release, 'source_revision' => commit }
        File.write(File.join(destination, 'source.json'), "#{JSON.pretty_generate(metadata)}\n")
        puts JSON.generate(metadata)
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  tag, destination = ARGV
  abort 'Usage: ruby test/history/prepare_release.rb vVERSION DESTINATION' unless tag && destination
  HistoryCorpus::PrepareRelease.run(tag, File.expand_path(destination))
end
