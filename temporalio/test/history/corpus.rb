# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

# Test-only, append-only storage. Publication may prove more equivalences later.
module HistoryCorpus
  ROOT = File.expand_path('../../..', File.dirname(__FILE__))
  SOURCE_PATHS = %w[temporalio/test temporalio/extra temporalio/Gemfile temporalio/Gemfile.lock
                    temporalio/Rakefile temporalio/temporalio.gemspec].freeze

  def self.git(*args, repository: ENV.fetch('TEMPORAL_HISTORY_REPOSITORY', ROOT))
    output, error, status = Open3.capture3('git', '-C', repository, *args)
    raise "git #{args.first}: #{error}" unless status.success?

    output.strip
  end

  def self.digest(value)
    Digest::SHA256.hexdigest(value)
  end

  def self.replayable?(history)
    history.fetch('events').any? { |event| event.key?('workflowTaskCompletedEventAttributes') }
  end

  def self.source_revision
    if (revision = ENV.fetch('TEMPORAL_HISTORY_SOURCE_REVISION', nil))
      raise 'Invalid source revision' unless /\A[0-9a-f]{40}\z/.match?(revision)

      tree = git('ls-tree', '-r', revision, '--', *SOURCE_PATHS)
      expected_paths = []
      tree.each_line do |line|
        metadata, path = line.strip.split("\t", 2)
        raise 'Invalid recorded source tree entry' unless metadata && path

        expected_paths << path
        bytes = File.binread(File.join(ROOT, path))
        blob = Digest::SHA1.hexdigest("blob #{bytes.bytesize}\0#{bytes}")
        raise "Source archive differs from #{revision}: #{path}" unless blob == metadata.split.last
      end
      raise 'Empty source archive' if tree.empty?

      actual_paths = SOURCE_PATHS.flat_map do |path|
        absolute = File.join(ROOT, path)
        candidates = File.directory?(absolute) ? Dir.glob("#{absolute}/**/*", File::FNM_DOTMATCH) : [absolute]
        candidates.select { |file| File.file?(file) }.map { |file| file.delete_prefix("#{ROOT}/") }
      end
      raise 'Source archive contains unrecorded files' unless actual_paths.sort == expected_paths.sort

      return revision
    end

    changed = git('status', '--porcelain', '--untracked-files=all', '--', *SOURCE_PATHS)
    raise "Commit test sources/configuration before capture:\n#{changed}" unless changed.empty?

    git('rev-parse', 'HEAD')
  end

  def self.write_case(directory, manifest, history, payloads: {})
    bytes = history.is_a?(String) ? history : JSON.generate(history)
    manifest = manifest.merge('history_sha256' => digest(bytes))
    recipe = manifest.slice('source_revision', 'test_id', 'replay_factory', 'workflow_environment')
    fingerprint = if manifest.key?('in_memory_storage')
                    digest(JSON.generate([digest(bytes),
                                          manifest['in_memory_storage']]))
                  else
                    digest(bytes)
                  end
    path = File.join(directory, manifest.fetch('sdk_version'), digest(JSON.generate(recipe)), fingerprint)
    FileUtils.mkdir_p(File.dirname(path))
    staging = Dir.mktmpdir('.staging-', File.dirname(path))
    begin
      File.write(File.join(staging, 'history.json'), bytes)
      File.write(File.join(staging, 'manifest.json'), "#{JSON.pretty_generate(manifest)}\n")
      payloads.each do |relative, payload|
        raise 'Invalid payload archive filename' unless %r{\Apayloads/[0-9a-f]{64}\.payload\z}.match?(relative)

        FileUtils.mkdir_p(File.join(staging, 'payloads'))
        File.binwrite(File.join(staging, relative), payload)
      end
      begin
        File.rename(staging, path)
      rescue Errno::EEXIST, Errno::ENOTEMPTY
        raise "Conflicting immutable case: #{path}" unless File.binread(File.join(path, 'history.json')) == bytes
      end
    ensure
      FileUtils.rm_rf(staging)
    end
    path
  end

  def self.validate_manifest!(manifest, bytes, case_directory: nil)
    raise 'Unsupported Ruby corpus schema' unless manifest.fetch('schema_version') == 1
    raise 'Only local-server histories are authorized' unless manifest.fetch('workflow_environment') == 'local'
    raise 'Invalid source revision' unless /\A[0-9a-f]{40}\z/.match?(manifest.fetch('source_revision'))
    raise 'History checksum mismatch' unless digest(bytes) == manifest.fetch('history_sha256')

    if manifest.key?('in_memory_storage')
      raise 'Storage case validation requires its original case directory' unless case_directory

      require_relative 'storage'
      Storage.validate!(manifest, case_directory)
    end

    factory = manifest.fetch('replay_factory')
    return if /\A[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*\.replay_[a-z0-9_]+\z/.match?(factory)

    raise 'Invalid test-owned factory reference'
  end
end
