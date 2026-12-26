# frozen_string_literal: true

require_relative 'corpus'
require 'rbconfig'

module HistoryCorpus
  # Each source revision is loaded in a fresh interpreter, never from historical SDK lib/.
  module Replay
    def self.worker_succeeded?(source, manifests)
      ENV.delete('TEMPORAL_TEST_HISTORY_DIR')
      ENV.delete('TEMPORAL_HISTORY_SOURCE_REVISION')
      gem 'temporalio', ENV.fetch('TEMPORAL_HISTORY_REPLAY_SDK_VERSION') if ENV['TEMPORAL_HISTORY_REPLAY_SDK_VERSION']
      require 'base64'
      require 'minitest'
      require 'temporalio/client'
      require 'temporalio/worker/workflow_replayer'
      # Historical tests require autorun as a side effect; replay must not execute tests.
      def Minitest.autorun; end
      $LOAD_PATH.unshift(File.join(source, 'temporalio/test'))
      require File.join(source, 'temporalio/test/history/factories')
      failures = 0
      manifests.group_by { |path| JSON.parse(File.read(path)).fetch('replay_factory') }.each do |factory, paths|
        replayer = HistoryFactories.public_send(factory.delete_prefix('HistoryFactories.'))
        replayer.with_replay_worker do |worker|
          paths.each do |path|
            bytes = File.binread(File.join(File.dirname(path), 'history.json'))
            manifest = JSON.parse(File.read(path))
            HistoryCorpus.validate_manifest!(manifest, bytes)
            unless HistoryCorpus.replayable?(JSON.parse(bytes))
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
      paths = Dir.glob(File.join(File.expand_path(directory), '**/manifest.json'))
      raise 'No corpus cases found' if paths.empty?

      success = true
      groups = {}
      paths.each do |path|
        manifest = JSON.parse(File.read(path))
        HistoryCorpus.validate_manifest!(manifest, File.binread(File.join(File.dirname(path), 'history.json')))
        (groups[manifest.fetch('source_revision')] ||= []) << path
      rescue StandardError => e
        success = false
        warn "FAIL manifest #{path}: #{e.class}: #{e.message}"
      end
      groups.each do |revision, cases|
        Dir.mktmpdir('ruby-history-replay-') do |source|
          archive = File.join(source, 'source.tar')
          system('git', '-C', repository, 'archive', '--format=tar', "-o#{archive}", revision, 'temporalio/test') ||
            raise("Missing recorded source revision #{revision}")
          system('tar', '-xf', archive, '-C', source) || raise('Cannot extract recorded test sources')
          list = File.join(source, 'cases.json')
          File.write(list, JSON.generate(cases))
          env = { 'TEMPORAL_TEST_HISTORY_DIR' => nil, 'TEMPORAL_HISTORY_SOURCE_REVISION' => nil }
          result = system(env, RbConfig.ruby, *$LOAD_PATH.flat_map { |path| ['-I', path] },
                          __FILE__, '--worker', source, list)
          success = false unless result
        end
      rescue StandardError => e
        success = false
        warn "FAIL source #{revision} (#{cases.size} cases): #{e.class}: #{e.message}"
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
