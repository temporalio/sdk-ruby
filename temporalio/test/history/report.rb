# frozen_string_literal: true

require_relative 'corpus'
require_relative 'dedup'

module HistoryCorpus
  module Report
    def self.build(directory)
      cases = Dir.glob(File.join(directory, '**/manifest.json')).map do |path|
        manifest = JSON.parse(File.read(path))
        bytes = File.binread(File.join(File.dirname(path), 'history.json'))
        HistoryCorpus.validate_manifest!(manifest, bytes, case_directory: File.dirname(path))
        [manifest, JSON.parse(bytes)]
      end
      raise 'No corpus cases found' if cases.empty?

      versions = cases.group_by { |manifest, _| manifest.fetch('sdk_version') }.transform_values do |entries|
        manifests = entries.map(&:first)
        instances = manifests.map { |manifest| manifest.fetch('test_id') }.uniq
        inputs = entries.map do |manifest, history|
          start = history.fetch('events').first.fetch('workflowExecutionStartedEventAttributes')
          [
            manifest.fetch('test_id').delete_suffix('_in_fiber'), manifest.fetch('workflow_type'),
            Dedup.canonical(start['input'])
          ]
        end
        {
          'test_definitions' => instances.map { |test| test.delete_suffix('_in_fiber') }.uniq.size,
          'minitest_instances' => instances.size,
          'distinct_workflow_start_inputs' => inputs.uniq.size,
          'histories' => entries.size,
          'workflow_types' => manifests.map { |manifest| manifest.fetch('workflow_type') }.uniq.sort,
          'open_histories' => manifests.count { |manifest| !manifest.fetch('closed') },
          'source_revisions' => manifests.map { |manifest| manifest.fetch('source_revision') }.uniq.sort,
          'test_ids' => instances.sort
        }
      end
      {
        'schema_version' => 1,
        'parameter_count_definition' => 'Unique (test definition, workflow type, encoded start input) tuples; ' \
                                        'not Minitest parameterization or a count of executions.',
        'versions' => versions
      }
    end
  end
end

if $PROGRAM_NAME == __FILE__
  directory, output = ARGV
  abort 'Usage: ruby test/history/report.rb CORPUS OUTPUT_JSON' unless directory && output
  File.write(output, "#{JSON.pretty_generate(HistoryCorpus::Report.build(directory))}\n")
end
