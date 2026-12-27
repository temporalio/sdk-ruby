# frozen_string_literal: true

require 'json'
require 'prism'

module HistoryCorpus
  # Static discovery is an inventory input, not a proof of source equivalence or runtime coverage.
  class Discovery
    ROOT_CALLS = %w[
      execute_workflow start_workflow signal_with_start_workflow execute_update_with_start_workflow
      start_update_with_start_workflow start_workflow_execution signal_with_start_workflow_execution
      reset_workflow_execution execute_multi_operation create_schedule
    ].freeze
    CONFIG_KEYS = %w[
      workflows more_workflows workflow data_converter payload_converter payload_codec interceptors plugins
      workflow_executor workflow_failure_exception_types illegal_workflow_calls unsafe_workflow_io_enabled
      workflow_payload_codec_thread_pool patch_activation_callback external_storage storage_drivers failure_converter
      deployment_options default_versioning_behavior versioning_override
    ].freeze

    def initialize(root)
      @root = File.expand_path(root)
      @classes = {}
      @methods = {}
      @errors = []
    end

    def scan
      Dir.glob(File.join(@root, 'temporalio/test/**/*.rb')).each do |path|
        parsed = Prism.parse_file(path)
        @errors.concat(parsed.errors.map { |error| { 'file' => relative(path), 'error' => error.message } })
        visit(parsed.value, [], path, inside_method: false)
      end
      tests = @methods.values.select do |method|
        method.fetch('name').start_with?('test_') && test_class?(method.fetch('owner'))
      end
      rows = tests.flat_map do |method|
        owner = method.fetch('owner')
        reached = reachable(method)
        roots = reached.flat_map do |entry|
          entry.fetch('calls').filter_map do |call|
            next unless ROOT_CALLS.include?(call.fetch('name')) && !call.fetch('arguments').empty?

            call.merge('method' => entry.fetch('id'), 'file' => entry.fetch('file'))
          end
        end
        configs = reached.flat_map do |entry|
          entry.fetch('calls').filter_map do |call|
            next if call.fetch('configuration').empty?

            call.merge('method' => entry.fetch('id'), 'file' => entry.fetch('file'))
          end
        end
        row = {
          'test_id' => method.fetch('id'), 'definition_id' => method.fetch('id'),
          'file' => method.fetch('file'), 'line' => method.fetch('line'), 'end_line' => method.fetch('end_line'),
          'history_candidate' => !roots.empty?, 'roots' => roots,
          'reachable_helpers' => reached.reject { |entry| entry == method }.map { |entry| entry.fetch('id') },
          'configuration_calls' => configs,
          'calls' => reached.flat_map { |entry| entry.fetch('calls') }.map { |call| call.fetch('name') }.uniq.sort,
          'source' => method.fetch('source'),
          'parameter_drivers' => method.fetch('parameter_drivers'),
          'history_enrollment' => method['history_enrollment']
        }
        if @classes.fetch(owner, {}).fetch('fiber_variants', false)
          [row,
           row.merge('test_id' => "#{row.fetch('test_id')}_in_fiber",
                     'generated_by' => 'Test.also_run_all_tests_in_fiber')]
        else
          [row]
        end
      end
      other_methods = @methods.values.select do |method|
        method.fetch('name').start_with?('test_') && !test_class?(method.fetch('owner'))
      end
      {
        'schema_version' => 1,
        'method' => 'Prism enumeration with conservative owner/inherited/unique-helper traversal; ' \
                    'no test execution, Ruby interpretation or dependency-equivalence proof',
        'parse_errors' => @errors, 'classes' => @classes, 'tests' => rows.sort_by { |row| row.fetch('test_id').to_s },
        'non_test_named_methods' => other_methods.map { |method| method.slice('id', 'file', 'line') }
      }
    end

    private

    def relative(path)
      path.delete_prefix("#{@root}/")
    end

    def visit(node, owners, path, inside_method:)
      return unless node

      case node
      when Prism::ClassNode, Prism::ModuleNode
        part = node.constant_path.slice.delete_prefix('::')
        name = part.include?('::') ? part : [*owners, part].join('::')
        superclass = node.is_a?(Prism::ClassNode) ? node.superclass&.slice : nil
        @classes[name] ||= { 'file' => relative(path), 'line' => node.location.start_line, 'superclass' => superclass }
        visit(node.body, [name], path, inside_method:)
      when Prism::DefNode
        owner = owners.last
        if owner && !node.receiver && !inside_method
          calls = []
          drivers = []
          method_contents(node.body, calls, drivers)
          key = "#{owner}##{node.name}"
          @methods[key] = {
            'id' => key, 'owner' => owner, 'name' => node.name.to_s,
            'file' => relative(path), 'line' => node.location.start_line, 'end_line' => node.location.end_line,
            'calls' => calls, 'source' => node.slice, 'parameter_drivers' => drivers
          }
        end
      when Prism::CallNode
        if owners.last && !inside_method && node.name == :history_test && node.block.is_a?(Prism::BlockNode)
          arguments = node.arguments
          name_node = arguments&.arguments&.first
          raise 'History declarations need a literal test name' unless arguments && name_node.is_a?(Prism::SymbolNode)

          name = name_node.unescaped
          calls = []
          drivers = []
          method_contents(node.block.body, calls, drivers)
          key = "#{owners.last}##{name}"
          @methods[key] = {
            'id' => key, 'owner' => owners.last, 'name' => name,
            'file' => relative(path), 'line' => node.location.start_line, 'end_line' => node.location.end_line,
            'calls' => calls, 'source' => node.slice, 'parameter_drivers' => drivers,
            'history_enrollment' => arguments.slice
          }
          return
        end
        if owners.last && !inside_method && node.name == :also_run_all_tests_in_fiber
          @classes.fetch(owners.last)['fiber_variants'] = true
        end
        node.compact_child_nodes.each { |child| visit(child, owners, path, inside_method:) }
      else
        node.compact_child_nodes.each { |child| visit(child, owners, path, inside_method:) }
      end
    end

    def method_contents(node, calls, drivers)
      return unless node
      return if node.is_a?(Prism::DefNode) || node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)

      if node.is_a?(Prism::CallNode)
        arguments = node.arguments&.arguments || []
        configuration = {}
        arguments.each do |argument|
          next unless argument.is_a?(Prism::KeywordHashNode)

          argument.elements.each do |entry|
            next unless entry.is_a?(Prism::AssocNode)

            key = entry.key.slice.delete_suffix(':').delete_prefix(':')
            configuration[key] = entry.value.slice if CONFIG_KEYS.include?(key)
          end
        end
        calls << {
          'name' => node.name.to_s, 'receiver' => node.receiver&.slice, 'line' => node.location.start_line,
          'arguments' => arguments.grep_v(Prism::KeywordHashNode).map(&:slice),
          'configuration' => configuration
        }
        if %i[each each_with_index times product map].include?(node.name) && node.block
          drivers << { 'line' => node.location.start_line, 'iterator' => node.name.to_s,
                       'receiver' => node.receiver&.slice }
        end
      end
      node.compact_child_nodes.each { |child| method_contents(child, calls, drivers) }
    end

    def test_class?(owner, seen = [])
      return true if %w[Test Minitest::Test].include?(owner)
      return false if seen.include?(owner)

      parent = @classes[owner]&.fetch('superclass', nil)&.delete_prefix('::')
      return false unless parent

      unless @classes.key?(parent) || %w[Test Minitest::Test].include?(parent)
        parent = [owner.rpartition('::').first, parent].reject(&:empty?).join('::')
      end
      test_class?(parent, [*seen, owner])
    end

    def resolve(owner, call)
      name = call.fetch('name')
      return [] if ROOT_CALLS.include?(name)
      return [] if %w[sleep puts warn raise loop new call initialize].include?(name)

      candidates = [owner, 'WorkflowUtils', 'Test', 'Test::TestEnvironment'].filter_map { |scope| @methods["#{scope}##{name}"] }
      return [candidates.first] unless candidates.empty?
      return [] unless call['receiver'].nil? || call['receiver'] == 'self' || name.start_with?('with_', 'run_',
                                                                                               'execute_')

      candidates = @methods.values.select { |method| method.fetch('name') == name }
      candidates.size == 1 ? candidates : []
    end

    def reachable(method)
      result = []
      queue = [method]
      # Setups can create roots even when a test body only queries or signals them.
      setup = @methods["#{method.fetch('owner')}#setup"]
      queue << setup if setup && setup != method
      until queue.empty?
        current = queue.shift
        next if result.include?(current)

        result << current
        current.fetch('calls').each { |call| queue.concat(resolve(current.fetch('owner'), call)) }
      end
      result
    end
  end
end

if $PROGRAM_NAME == __FILE__
  root, output = ARGV
  abort 'Usage: ruby test/history/discover.rb SDK_REPOSITORY OUTPUT_JSON' unless root && output
  File.write(output, "#{JSON.pretty_generate(HistoryCorpus::Discovery.new(root).scan)}\n")
end
