# frozen_string_literal: true

require_relative 'corpus'
require_relative 'storage'
require 'rbconfig'

module HistoryCorpus
  # Session processes isolate historical native shutdown failures without changing replay options.
  module Replay
    def self.case_checksums(directory)
      root = File.expand_path(directory)
      Dir.glob(File.join(root, '**/manifest.json')).flat_map do |manifest|
        Dir.glob(File.join(File.dirname(manifest), '**/*'), File::FNM_DOTMATCH).filter_map do |path|
          raise "Symlink in replay case: #{path}" if File.symlink?(path)

          [path.delete_prefix("#{root}/"), Digest::SHA256.file(path).hexdigest] if File.file?(path)
        end
      end.sort.to_h
    end

    def self.child_status(command, env:, timeout:)
      pid = Kernel.spawn(env, *command, pgroup: true)
      waiter = Process.detach(pid)
      return waiter.value.success? ? 'passed' : 'failed' if waiter.join(timeout)

      warn "FAIL replay worker timeout after #{timeout}s: #{command.last}"
      Process.kill('TERM', -pid)
      unless waiter.join(5)
        Process.kill('KILL', -pid)
        waiter.join
      end
      'timed_out'
    rescue Errno::ESRCH
      waiter&.join
      'failed'
    end

    def self.worker_succeeded?(source, manifests)
      $stdout.sync = true
      ENV.delete('TEMPORAL_TEST_HISTORY_DIR')
      ENV.delete('TEMPORAL_HISTORY_SOURCE_REVISION')
      gem 'temporalio', ENV.fetch('TEMPORAL_HISTORY_REPLAY_SDK_VERSION') if ENV['TEMPORAL_HISTORY_REPLAY_SDK_VERSION']
      require 'base64'
      require 'minitest'
      require 'temporalio/client'
      require 'temporalio/worker/workflow_replayer'
      if (expected_native = ENV.fetch('TEMPORAL_HISTORY_REPLAY_NATIVE_SHA256', nil))
        native = $LOADED_FEATURES.find { |path| path.match?(/temporalio_bridge\.(bundle|so)\z/) }
        unless native && Digest::SHA256.file(native).hexdigest == expected_native
          raise 'Fresh replay native bridge differs from the capture runtime'
        end
      end
      if (checkout = ENV.fetch('TEMPORAL_HISTORY_REPLAY_CHECKOUT_ROOT', nil))
        prefix = "#{File.expand_path(checkout)}/temporalio/lib/"
        native = $LOADED_FEATURES.find { |path| path.match?(/temporalio_bridge\.(bundle|so)\z/) }
        ruby_sdk = $LOADED_FEATURES.find { |path| path.end_with?('/temporalio/client.rb') }
        unless native&.start_with?(prefix) && ruby_sdk&.start_with?(prefix)
          raise 'Fresh replay must use the checkout Ruby SDK and its built native bridge'
        end
      end
      if (expected = ENV.fetch('TEMPORAL_HISTORY_REPLAY_SDK_VERSION', nil))
        spec = Gem.loaded_specs.fetch('temporalio')
        raise 'Release replay requires an installed gem specification' unless spec.is_a?(Gem::Specification)

        native = $LOADED_FEATURES.find { |path| path.match?(/temporalio_bridge\.(bundle|so)\z/) }
        ruby_sdk = $LOADED_FEATURES.find { |path| path.end_with?('/temporalio/client.rb') }
        unless expected == Temporalio::VERSION && native&.start_with?("#{spec.full_gem_path}/") &&
               ruby_sdk&.start_with?("#{spec.full_gem_path}/")
          raise 'Replay SDK/native module identity does not match the requested release'
        end
      end
      # Historical tests require autorun as a side effect; replay must not execute tests.
      def Minitest.autorun; end
      $LOAD_PATH.unshift(File.join(source, 'temporalio/test'))
      require File.join(source, 'temporalio/test/history/replayers')
      failures = 0
      manifests.group_by { |path| JSON.parse(File.read(path)).fetch('replay_factory') }.each do |factory, paths|
        replayer = HistoryTests::Replayers.build(factory)
        replayer.with_replay_worker do |worker|
          paths.each do |path|
            bytes = File.binread(File.join(File.dirname(path), 'history.json'))
            manifest = JSON.parse(File.read(path))
            HistoryCorpus.validate_manifest!(manifest, bytes, case_directory: File.dirname(path))
            HistoryCorpus::Storage.restore!(replayer, manifest, File.dirname(path))
            unless HistoryCorpus.replayable?(JSON.parse(bytes))
              raise 'Strict replay refuses histories without a completed workflow task' if
                ENV['TEMPORAL_HISTORY_REPLAY_STRICT'] == '1'

              puts "SKIP no completed workflow task: #{path}"
              next
            end
            worker.replay_workflow(Temporalio::WorkflowHistory.from_history_json(bytes))
            puts "PASS #{path}"
          rescue StandardError => e
            failures += 1
            warn "FAIL replay #{path}: #{e.class}: #{e.message}"
          end
        end
      rescue StandardError, LoadError, SyntaxError => e
        failures += paths.size
        warn "FAIL load/session #{factory}: #{e.class}: #{e.message}"
      end
      failures.zero?
    end

    def self.run(directory, repository: ROOT)
      timeout = Float(ENV.fetch('TEMPORAL_HISTORY_REPLAY_TIMEOUT_SECONDS', '180'))
      raise 'Replay timeout must be finite and positive' unless timeout.finite? && timeout.positive?

      paths = Dir.glob(File.join(File.expand_path(directory), '**/manifest.json'))
      raise 'No corpus cases found' if paths.empty?

      success = true
      # @type var report: Hash[String, untyped]
      report = { 'schema_version' => 1, 'sessions' => [], 'invalid_cases' => [] }
      report['case_files_sha256'] = case_checksums(directory)
      groups = {}
      paths.each do |path|
        manifest = JSON.parse(File.read(path))
        HistoryCorpus.validate_manifest!(manifest, File.binread(File.join(File.dirname(path), 'history.json')),
                                         case_directory: File.dirname(path))
        (groups[manifest.fetch('source_revision')] ||= []) << path
      rescue StandardError => e
        success = false
        report.fetch('invalid_cases') << { 'case' => path, 'error' => "#{e.class}: #{e.message}" }
        warn "FAIL manifest #{path}: #{e.class}: #{e.message}"
      end
      groups.each do |revision, cases|
        Dir.mktmpdir('ruby-history-replay-') do |source|
          archive = File.join(source, 'source.tar')
          system('git', '-C', repository, 'archive', '--format=tar', "-o#{archive}", revision, 'temporalio/test') ||
            raise("Missing recorded source revision #{revision}")
          system('tar', '-xf', archive, '-C', source) || raise('Cannot extract recorded test sources')
          cases.group_by { |path| JSON.parse(File.read(path)).fetch('replay_factory') }.each do |factory, session_cases|
            list = File.join(source, "#{factory}.json")
            File.write(list, JSON.generate(session_cases))
            env = { 'TEMPORAL_TEST_HISTORY_DIR' => nil, 'TEMPORAL_HISTORY_SOURCE_REVISION' => nil }
            command = [RbConfig.ruby, *$LOAD_PATH.flat_map { |path| ['-I', path] },
                       __FILE__, '--worker', source, list]
            status = child_status(command, env:, timeout:)
            report.fetch('sessions') << {
              'source_revision' => revision, 'replay_factory' => factory, 'status' => status,
              'cases' => session_cases.map { |path| path.delete_prefix("#{File.expand_path(directory)}/") }
            }
            success = false unless status == 'passed'
          end
        end
      rescue StandardError => e
        success = false
        report.fetch('sessions') << {
          'source_revision' => revision, 'status' => 'failed',
          'error' => "#{e.class}: #{e.message}", 'cases' => cases
        }
        warn "FAIL source #{revision} (#{cases.size} cases): #{e.class}: #{e.message}"
      end
      unless case_checksums(directory) == report.fetch('case_files_sha256')
        success = false
        report.fetch('invalid_cases') << { 'error' => 'Case files changed during replay' }
      end
      if (report_path = ENV.fetch('TEMPORAL_HISTORY_REPLAY_REPORT', nil))
        File.write(report_path, "#{JSON.pretty_generate(report.merge('success' => success))}\n")
      end
      success
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.first == '--worker'
    exit(HistoryCorpus::Replay.worker_succeeded?(ARGV[1], JSON.parse(File.read(ARGV[2]))))
  else
    directory = ARGV.fetch(0) { abort 'Usage: ruby test/history/replay.rb CORPUS [SDK_REPOSITORY]' }
    exit(HistoryCorpus::Replay.run(directory, repository: ARGV[1] || HistoryCorpus::ROOT))
  end
end
