# frozen_string_literal: true

require_relative 'corpus'

module HistoryCorpus
  # Deliberately requires the entire test/configuration snapshot to match.
  # Dynamic Ruby dependencies cannot safely be inferred from a factory's method body.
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

    def self.signature(manifest, bytes, repository, source_cache:)
      require_relative 'structure'
      revision = manifest.fetch('source_revision')
      source = source_cache.fetch(revision) do
        tree = HistoryCorpus.git('ls-tree', '-r', revision, '--', *SOURCE_PATHS, repository:)
        raise 'Missing test/configuration sources' if tree.empty?

        source_cache[revision] = HistoryCorpus.digest(tree)
      end

      HistoryCorpus.digest(JSON.generate([
                                           source, manifest.fetch('replay_factory'),
                                           manifest.fetch('workflow_environment'), manifest.fetch('workflow_type'),
                                           canonical(Structure.new.normalize(JSON.parse(bytes)))
                                         ]))
    end

    def self.plan(directory, against: nil, repository: ROOT)
      representatives = {}
      source_cache = {}
      unresolved = []
      decisions = []
      [against, directory].compact.each_with_index do |root, index|
        baseline = against && index.zero?
        Dir.glob(File.join(root, '**/manifest.json')).each do |path|
          manifest = JSON.parse(File.read(path))
          bytes = File.binread(File.join(File.dirname(path), 'history.json'))
          HistoryCorpus.validate_manifest!(manifest, bytes)
          begin
            fingerprint = signature(manifest, bytes, repository, source_cache:)
            representative = representatives[fingerprint]
            unless baseline
              decisions << {
                'case' => File.dirname(path), 'history_sha256' => HistoryCorpus.digest(bytes),
                'decision' => representative ? 'duplicate' : 'keep',
                'representative' => representative,
                'reason' => if representative
                              'Matching structural history and complete test/configuration source snapshot'
                            else
                              'No proven equivalent; retain original history'
                            end
              }
            end
            representatives[fingerprint] ||= File.dirname(path)
          rescue RuntimeError => e
            unresolved << { 'case' => File.dirname(path), 'reason' => e.message }
            decisions << { 'case' => File.dirname(path), 'decision' => 'keep', 'reason' => e.message } unless baseline
          end
        end
      end
      {
        'schema_version' => 1,
        'equivalence' => 'structural-history-v1-and-complete-test-source-snapshot',
        'counts' => {
          'candidates' => decisions.size,
          'duplicates' => decisions.count { |decision| decision.fetch('decision') == 'duplicate' },
          'kept' => decisions.count { |decision| decision.fetch('decision') == 'keep' },
          'unavailable_sources' => unresolved.size,
          'source_snapshots' => source_cache.size
        },
        'decisions' => decisions,
        'analysis' => {
          'unresolved' => unresolved,
          'conservative_retention' => 'Different source snapshots remain unresolved and retained. ' \
                                      'Event refs, unknown encodings, markers and external payloads remain intact. ' \
                                      'No factories are executed and no Ruby dependency analyzer is used.'
        }
      }
    end
  end
end

if $PROGRAM_NAME == __FILE__
  directory, output, against = ARGV
  abort 'Usage: ruby test/history/dedup.rb CORPUS OUTPUT_JSON [BASELINE_CORPUS]' unless directory && output
  File.write(output, "#{JSON.pretty_generate(HistoryCorpus::Dedup.plan(directory, against:))}\n")
end
