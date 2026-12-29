# frozen_string_literal: true

require_relative 'release'

module HistoryCorpus
  module Fresh
    def self.fixture(work)
      source = File.join(ROOT, 'temporalio/test/golangworker')
      binary = File.join(work, 'golangworker')
      environment = { 'GOTOOLCHAIN' => 'local', 'GOCACHE' => File.join(work, 'go-cache'),
                      'GOMODCACHE' => File.join(work, 'go-modcache') }
      system(environment, 'go', 'build', '-mod=readonly', '-trimpath', '-o', binary, '.', chdir: source) ||
        raise('Original Go fixture build failed')
      toolchain, error, status = Open3.capture3('go', 'version')
      raise error unless status.success?

      provenance = File.join(work, 'go-provenance.json')
      Release.write(provenance, {
                      'binary_sha256' => Digest::SHA256.file(binary).hexdigest,
                      'source_sha256' => %w[main.go go.mod go.sum].to_h do |name|
                        [name, Digest::SHA256.file(File.join(source, name)).hexdigest]
                      end,
                      'toolchain' => toolchain.strip
                    })
      { 'TEMPORAL_TEST_KITCHEN_SINK_PATH' => binary, 'TEMPORAL_TEST_KITCHEN_SINK_PROVENANCE' => provenance }
    end

    def self.verify(work, version:, revision:, checkout:, package_sha256: nil)
      inventory = JSON.parse(File.binread(File.join(work, 'inventory.json')))
      selected = inventory.fetch('selected_test_instances')
      non_producers = inventory.fetch('non_producers')
      unless selected.any? && selected.uniq == selected && (non_producers.keys - selected).empty? &&
             non_producers.values.all? { |reason| reason.is_a?(String) && !reason.strip.empty? }
        raise 'Empty or invalid fresh test selection/non-producer declarations'
      end

      result = File.read(File.join(work, 'capture.log')).scan(
        /^(\d+) runs, (\d+) assertions, 0 failures, 0 errors, 0 skips$/
      ).last
      raise 'Full eligible test selection did not complete cleanly' unless result && result.first.to_i == selected.size

      fresh = File.join(work, 'fresh')
      reports = Dir.glob(File.join(fresh, 'export-report*.json'))
      raise 'Expected exactly one complete capture report' unless reports.size == 1

      report = JSON.parse(File.binread(reports.first))
      tests = report.fetch('tests')
      unless tests.map { |test| test.fetch('test_id') }.sort == selected.sort &&
             tests.all? { |test| test.fetch('histories').is_a?(Integer) && test.fetch('histories') >= 0 }
        raise 'Capture report must cover each selected instance exactly once'
      end

      missing = tests.select { |test| test.fetch('histories').zero? && !non_producers.key?(test.fetch('test_id')) }
      unless missing.empty?
        raise "Expected history producers emitted no durable histories: #{missing.map { |test| test.fetch('test_id') }}"
      end

      paths = Release.cases(fresh)
      raise 'Fresh capture must contain durable histories' if paths.empty?

      identity = JSON.parse(File.binread(File.join(work, 'runtime-identity.json')))
      counts = Hash.new(0)
      paths.each do |path|
        manifest = JSON.parse(File.binread(path))
        runtime = manifest.fetch('runtime')
        HistoryCorpus.validate_manifest!(manifest, File.binread(File.join(File.dirname(path), 'history.json')),
                                         case_directory: File.dirname(path))
        unless manifest.fetch('sdk_version') == version && manifest.fetch('source_revision') == revision &&
               runtime.fetch('native_sha256') == identity.fetch('native_sha256') &&
               runtime.fetch('sdk_checkout_revision') == (checkout ? revision : nil) &&
               runtime.fetch('sdk_release_revision') == (checkout ? nil : revision) &&
               runtime.fetch('sdk_package_sha256') == package_sha256
          raise "Fresh capture used a different SDK/source/native runtime: #{path}"
        end

        counts[manifest.fetch('test_id')] += 1
      end
      unless report.fetch('histories') == paths.size &&
             tests.all? { |test| counts.delete(test.fetch('test_id')).to_i == test.fetch('histories') } && counts.empty?
        raise 'Fresh histories do not match the complete per-test capture counts'
      end

      { 'test_instances' => selected.size, 'assertions' => result.last.to_i,
        'non_producers' => non_producers, 'histories' => paths.size, 'runtime' => identity }
    end

    def self.run(work:, version:, revision:, environment:, checkout: false, package_sha256: nil)
      fresh = File.join(work, 'fresh')
      raise 'Fresh capture destination must not exist' if File.exist?(fresh)

      FileUtils.mkdir_p(fresh)
      environment = ENV.keys.grep(/\ATEMPORAL_/).to_h { |key| [key, nil] }.merge(environment).merge(fixture(work))
      environment = environment.merge(
        'TEMPORAL_TEST_HISTORY_DIR' => fresh, 'TEMPORAL_HISTORY_REPOSITORY' => ROOT,
        'TEMPORAL_HISTORY_SOURCE_METADATA' => File.join(work, 'source.json'),
        'TEMPORAL_HISTORY_INVENTORY' => File.join(work, 'inventory.json'),
        'TEMPORAL_HISTORY_RUNTIME_IDENTITY' => File.join(work, 'runtime-identity.json')
      )
      command = [RbConfig.ruby]
      command.push('-I', File.join(ROOT, 'temporalio/lib')) if checkout
      command.push(File.join(ROOT, 'temporalio/test/history/release_test.rb'), version, ROOT,
                   '--history-only', '--verbose')
      command << '--checkout' if checkout
      File.open(File.join(work, 'capture.log'), 'w') do |log|
        system(environment, *command, out: log, err: log, chdir: File.join(ROOT, 'temporalio')) ||
          raise('Full eligible capture failed; inspect capture.log; no narrowed selection or exceptions')
      end
      summary = verify(work, version:, revision:, checkout:, package_sha256:)
      environment = environment.merge(
        'TEMPORAL_HISTORY_REPLAY_CHECKOUT_ROOT' => checkout ? ROOT : nil,
        'TEMPORAL_HISTORY_REPLAY_NATIVE_SHA256' => summary.fetch('runtime').fetch('native_sha256')
      )
      Release.replay(fresh, output: File.join(work, 'fresh-replay'), version: checkout ? nil : version, environment:)
      Release.write(File.join(work, 'fresh-summary.json'), summary.merge('strict_pre_dedup_replay' => 'passed'))
      summary
    end

    def self.checkout(work)
      raise 'Fresh work directory must not exist' if File.exist?(work)
      unless HistoryCorpus.git('status', '--porcelain', '--untracked-files=all', repository: ROOT).empty?
        raise 'Commit checkout changes before fresh capture'
      end

      require 'temporalio/version'
      revision = HistoryCorpus.git('rev-parse', 'HEAD', repository: ROOT)
      FileUtils.mkdir_p(work)
      Release.write(File.join(work, 'source.json'),
                    { 'sdk_version' => Temporalio::VERSION, 'source_revision' => revision })
      summary = run(work:, version: Temporalio::VERSION, revision:, environment: {}, checkout: true)
      puts JSON.pretty_generate(summary.merge('strict_pre_dedup_replay' => 'passed'))
    end
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'Usage: bundle exec ruby -Ilib test/history/fresh.rb WORK_DIRECTORY' unless ARGV.size == 1
  HistoryCorpus::Fresh.checkout(File.expand_path(ARGV.fetch(0)))
end
