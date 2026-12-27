# frozen_string_literal: true

require_relative 'corpus'
require 'optparse'

module HistoryCorpus
  # Ruby owns source/configuration identity; Core owns history structure.
  module Dedup
    def self.canonical(value)
      case value
      when Hash
        value.keys.sort.to_h { |key| [key, canonical(value.fetch(key))] }
      when Array
        value.map { |item| canonical(item) }
      else
        value
      end
    end

    def self.signature(manifest, fingerprint, repository, source_cache:)
      revision = manifest.fetch('source_revision')
      source = source_cache.fetch(revision) do
        tree = HistoryCorpus.git('ls-tree', '-r', revision, '--', *SOURCE_PATHS, repository:)
        raise 'Missing test/configuration sources' if tree.empty?

        source_cache[revision] = HistoryCorpus.digest(tree)
      end
      HistoryCorpus.digest(JSON.generate([
                                           source, manifest.fetch('replay_factory'),
                                           manifest.fetch('workflow_environment'), manifest.fetch('workflow_type'),
                                           fingerprint, manifest['in_memory_storage']
                                         ]))
    end

    def self.validated_cases(directory, receipts, baseline:)
      root = File.expand_path(directory)
      receipt_bytes = File.binread(receipts)
      validated = JSON.parse(receipt_bytes).fetch('strictly_validated_cases')
      raise ArgumentError, 'Expected explicit strictly validated cases' unless validated.is_a?(Array)

      by_path = {}
      validated.each do |receipt|
        relative = receipt.fetch('case')
        path = File.expand_path(relative, root)
        unless path.start_with?("#{root}/") && !by_path.key?(path) &&
               receipt.fetch('producing_session') == 'passed' && receipt.fetch('current_session') == 'passed'
          raise ArgumentError, "Invalid or duplicate strict replay receipt: #{relative}"
        end

        by_path[path] = receipt
      end
      excluded = []
      entries = Dir.glob(File.join(root, '**/manifest.json')).filter_map do |path|
        receipt = by_path.delete(path)
        unless receipt
          excluded << { 'case' => File.dirname(path), 'reason' => 'No strict producing/current replay receipt' }
          next
        end
        bytes = File.binread(File.join(File.dirname(path), 'history.json'))
        manifest_bytes = File.binread(path)
        manifest = JSON.parse(manifest_bytes)
        HistoryCorpus.validate_manifest!(manifest, bytes, case_directory: File.dirname(path))
        unless HistoryCorpus.digest(bytes) == receipt.fetch('history_sha256') &&
               HistoryCorpus.digest(manifest_bytes) == receipt.fetch('manifest_sha256') &&
               manifest.fetch('source_revision') == receipt.fetch('source_revision') &&
               manifest.fetch('test_id') == receipt.fetch('test_id')
          raise ArgumentError, "Strict replay receipt no longer matches case bytes: #{path}"
        end

        { path:, manifest:, history_path: File.join(File.dirname(path), 'history.json'), baseline: }
      end
      unless by_path.empty?
        raise ArgumentError,
              "Strict replay receipts reference missing cases: #{by_path.keys.join(', ')}"
      end

      [entries, excluded, { 'path' => File.expand_path(receipts), 'sha256' => HistoryCorpus.digest(receipt_bytes) }]
    end

    def self.core_fingerprints(executable, paths)
      results = {}
      paths.each_slice(128) do |batch|
        output, error, status = Open3.capture3(executable, 'fingerprint', *batch)
        raise "core-history exited unsuccessfully: #{error.strip}" unless status.success?

        rows = {}
        output.each_line do |line|
          row = JSON.parse(line)
          path = row.fetch('path')
          raise 'core-history emitted an unexpected or duplicate path' unless batch.include?(path) && !rows.key?(path)
          unless (row['fingerprint'].is_a?(String) && !row['fingerprint'].empty? && !row.key?('error')) ||
                 (row['error'].is_a?(String) && !row['error'].empty? && !row.key?('fingerprint'))
            raise 'core-history emitted neither an unambiguous fingerprint nor an error'
          end

          rows[path] = row
        end
        batch.each do |path|
          results[path] = rows.fetch(path) { { 'error' => 'core-history omitted this path' } }
        end
      rescue StandardError => e
        batch.each { |path| results[path] = { 'error' => "#{e.class}: #{e.message}" } }
      end
      results
    end

    def self.plan(directory, core_history:, receipts:, against: nil, against_receipts: nil, repository: ROOT)
      executable = File.expand_path(core_history)
      raise ArgumentError, 'Supply an executable prebuilt core-history binary' unless File.executable?(executable)
      raise ArgumentError, 'Baseline comparisons require --against-receipts' if against && !against_receipts

      binary_digest = Digest::SHA256.file(executable).hexdigest
      candidates, excluded, receipt_identity = validated_cases(directory, receipts, baseline: false)
      raise ArgumentError, 'No strictly validated cases selected' if candidates.empty?

      baseline, baseline_excluded, baseline_identity = if against && against_receipts
                                                         validated_cases(against, against_receipts, baseline: true)
                                                       else
                                                         [[], [], nil]
                                                       end
      entries = baseline + candidates
      fingerprints = core_fingerprints(executable, entries.map { |entry| entry.fetch(:history_path) }.uniq)
      unless Digest::SHA256.file(executable).hexdigest == binary_digest
        fingerprints.transform_values! { { 'error' => 'core-history binary changed during fingerprinting' } }
      end
      representatives = {}
      source_cache = {}
      unresolved = []
      decisions = []
      entries.each do |entry|
        manifest = entry.fetch(:manifest)
        decision = {
          'case' => File.dirname(entry.fetch(:path)), 'sdk_version' => manifest.fetch('sdk_version'),
          'test_id' => manifest.fetch('test_id'), 'workflow_type' => manifest.fetch('workflow_type'),
          'source_revision' => manifest.fetch('source_revision'), 'replay_factory' => manifest.fetch('replay_factory'),
          'history_sha256' => manifest.fetch('history_sha256'),
          'manifest_sha256' => Digest::SHA256.file(entry.fetch(:path)).hexdigest
        }
        begin
          result = fingerprints.fetch(entry.fetch(:history_path))
          raise result.fetch('error') if result.key?('error')

          decision['core_fingerprint'] = result.fetch('fingerprint')
          fingerprint = signature(manifest, result.fetch('fingerprint'), repository, source_cache:)
          representative = representatives[fingerprint]
          decision.merge!(
            'decision' => representative ? 'duplicate' : 'keep', 'representative' => representative,
            'reason' => if representative
                          'Core structure and complete Ruby source/configuration snapshot match'
                        else
                          'No proven source/configuration and Core-structure equivalent'
                        end
          )
          representatives[fingerprint] ||= decision.fetch('case')
        rescue StandardError => e
          unresolved << { 'case' => decision.fetch('case'), 'reason' => "#{e.class}: #{e.message}" }
          decision.merge!('decision' => 'keep', 'reason' => "Unresolved; retain: #{e.message}")
        end
        decisions << decision unless entry.fetch(:baseline)
      end
      {
        'schema_version' => 2,
        'equivalence' => 'shared-core-history-and-complete-ruby-test-source-snapshot',
        'comparator' => { 'executable' => executable, 'sha256' => binary_digest, 'operation' => 'fingerprint' },
        'replay_receipts' => receipt_identity, 'baseline_replay_receipts' => baseline_identity,
        'counts' => {
          'candidates' => decisions.size,
          'duplicates' => decisions.count { |decision| decision.fetch('decision') == 'duplicate' },
          'kept' => decisions.count { |decision| decision.fetch('decision') == 'keep' },
          'unresolved' => unresolved.size, 'source_snapshots' => source_cache.size,
          'excluded_without_strict_receipt' => excluded.size
        },
        'decisions' => decisions,
        'analysis' => {
          'unresolved' => unresolved, 'excluded' => excluded, 'baseline_excluded' => baseline_excluded,
          'conservative_retention' => 'Different complete Ruby source/configuration snapshots remain unproven. ' \
                                      'CLI errors retain cases. No factories are executed or Ruby code interpreted.'
        }
      }
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = {}
  parser = OptionParser.new do |opts|
    opts.banner = 'Usage: ruby test/history/dedup.rb CORPUS OUTPUT_JSON --core-history PATH --receipts JSON'
    opts.on('--core-history PATH') { |value| options[:core_history] = value }
    opts.on('--receipts JSON') { |value| options[:receipts] = value }
    opts.on('--against DIRECTORY') { |value| options[:against] = value }
    opts.on('--against-receipts JSON') { |value| options[:against_receipts] = value }
  end
  parser.parse!
  directory, output = ARGV
  abort parser.to_s unless directory && output && options[:core_history] && options[:receipts] && ARGV.size == 2
  File.write(output, "#{JSON.pretty_generate(HistoryCorpus::Dedup.plan(directory, **options))}\n")
end
