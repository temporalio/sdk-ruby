# frozen_string_literal: true

require 'prism'
require 'rbconfig'
require 'temporalio/workflow/definition'

module Temporalio
  module Internal
    module Worker
      # Static analyzer using Prism to detect direct references to illegal workflow calls in workflow classes.
      class IllegalCallStaticAnalyzer
        Violation = Data.define(
          :workflow_class,
          :owner,
          :method_name,
          :file,
          :line,
          :column,
          :illegal_class,
          :illegal_method,
          :source
        ) do
          def to_s
            "#{workflow_class}##{method_name} (#{file}:#{line}:#{column}): " \
              "Cannot access #{illegal_class} #{illegal_method} from inside a workflow (`#{source}`)"
          end
        end

        # Top-level stdlib aliases for classes listed under canonical names in default_illegal_workflow_calls.
        CONSTANT_ALIASES = {
          'Queue' => 'Thread::Queue',
          'SizedQueue' => 'Thread::SizedQueue',
          'Mutex' => 'Thread::Mutex',
          'ConditionVariable' => 'Thread::ConditionVariable',
          'Random' => 'Random::Base'
        }.freeze

        RUBY_LIB_DIR = RbConfig::CONFIG['rubylibdir']
        SDK_LIB_DIR = File.expand_path('../../..', __dir__)

        def initialize(illegal_calls:)
          @illegal_calls = illegal_calls || {}
          @parsed_files = {}
        end

        # Analyze one or more workflow classes (or Workflow::Definition::Info objects) and return violations.
        def analyze(workflows)
          return [] if @illegal_calls.empty?

          violations = []
          workflows.each do |wf|
            wf_class = wf.is_a?(Workflow::Definition::Info) ? wf.workflow_class : wf
            next unless wf_class.is_a?(Class)

            analyze_workflow_class(wf_class, violations)
          end
          violations
        end

        private

        def analyze_workflow_class(wf_class, violations)
          # Collect methods from the workflow class and user-defined ancestors/included modules.
          methods_by_file = Hash.new { |h, k| h[k] = [] }
          wf_class.ancestors.each do |ancestor|
            break if ancestor == Workflow::Definition || ancestor == Object

            method_names = ancestor.instance_methods(false) +
                           ancestor.private_instance_methods(false) +
                           ancestor.protected_instance_methods(false)
            method_names.each do |method_name|
              meth = ancestor.instance_method(method_name)
              file, line = meth.source_location
              next unless file && line && user_code_file?(file)

              methods_by_file[file] << [ancestor, method_name, line]
            end
          end

          methods_by_file.each do |file, method_entries|
            index = parsed_file_index(file)
            next unless index

            method_entries.each do |owner, method_name, line|
              node = index[line]
              next unless node

              visitor = MethodVisitor.new(
                workflow_class: wf_class,
                owner:,
                method_name:,
                file:,
                illegal_calls: @illegal_calls,
                violations:
              )
              node.accept(visitor)
            end
          end
        end

        def user_code_file?(file)
          return false unless File.file?(file)
          return false if RUBY_LIB_DIR && file.start_with?(RUBY_LIB_DIR)
          return false if file.start_with?(SDK_LIB_DIR)
          return false if Gem.path.any? { |gem_dir| file.start_with?(gem_dir) }

          true
        end

        def parsed_file_index(file)
          return @parsed_files[file] if @parsed_files.key?(file)

          result = Prism.parse_file(file)
          index = {}
          result.value.accept(DefinitionIndexer.new(index))
          @parsed_files[file] = index
        rescue StandardError
          @parsed_files[file] = nil
        end

        # Indexes DefNode and define_method/handler CallNodes by start line for fast lookup.
        class DefinitionIndexer < Prism::Visitor
          def initialize(index)
            super()
            @index = index
          end

          def visit_def_node(node)
            @index[node.location.start_line] ||= node
            super
          end

          def visit_call_node(node)
            if node.block && %i[define_method workflow_signal workflow_query workflow_update
                                workflow_dynamic_options].include?(node.name)
              @index[node.location.start_line] ||= node
            end
            super
          end
        end

        # Walks a single method AST looking for direct calls to illegal classes/methods.
        class MethodVisitor < Prism::Visitor
          def initialize(workflow_class:, owner:, method_name:, file:, illegal_calls:, violations:)
            super()
            @workflow_class = workflow_class
            @owner = owner
            @method_name = method_name
            @file = file
            @illegal_calls = illegal_calls
            @violations = violations
          end

          def visit_call_node(node)
            # Respect Temporalio::Workflow::Unsafe.illegal_call_tracing_disabled { ... } opt-out blocks
            return if opt_out_block?(node)

            check_call(node)
            super
          end

          private

          def opt_out_block?(node)
            return false unless %i[illegal_call_tracing_disabled durable_scheduler_disabled].include?(node.name) &&
                                node.block

            const_path = extract_constant_path(node.receiver)
            const_path == 'Unsafe' || const_path&.end_with?('::Unsafe') || false
          end

          def check_call(node)
            if node.receiver.nil?
              check_bare_kernel_call(node)
            else
              const_path = extract_constant_path(node.receiver)
              check_constant_call(node, const_path) if const_path
            end
          end

          def check_bare_kernel_call(node)
            kernel_rule = @illegal_calls['Kernel']
            return unless kernel_rule

            callee = node.name
            return unless rule_matches?(kernel_rule, callee)

            # Skip if the workflow class overrides this method locally (not resolving to Kernel)
            if (@workflow_class.method_defined?(callee) || @workflow_class.private_method_defined?(callee)) &&
               @workflow_class.instance_method(callee).owner != ::Kernel
              return
            end

            record_violation(node, 'Kernel', callee)
          end

          def check_constant_call(node, const_path)
            canonical = CONSTANT_ALIASES.fetch(const_path, const_path)
            rule = @illegal_calls[canonical] || @illegal_calls[const_path]
            illegal_class = @illegal_calls.key?(canonical) ? canonical : const_path
            return unless rule

            callee = node.name
            # Class.new invokes #initialize
            effective_callee = callee == :new ? :initialize : callee

            # Special-case Time.new to mirror default_time_validators (allow explicit year or string)
            return if illegal_class == 'Time' && callee == :new && time_new_with_explicit_arg?(node)

            if rule_matches?(rule, callee)
              record_violation(node, illegal_class, callee)
            elsif callee == :new && rule_matches?(rule, effective_callee)
              record_violation(node, illegal_class, effective_callee)
            end
          end

          def rule_matches?(rule, method_sym)
            case rule
            when :all
              true
            when Temporalio::Worker::IllegalWorkflowCallValidator
              rule.method_name.nil? || rule.method_name == method_sym
            when Array
              rule.any? do |entry|
                entry == method_sym ||
                  (entry.is_a?(Temporalio::Worker::IllegalWorkflowCallValidator) && entry.method_name == method_sym)
              end
            when Hash
              rule.key?(method_sym)
            else
              false
            end
          end

          def time_new_with_explicit_arg?(node)
            args = node.arguments&.arguments
            return false if args.nil? || args.empty?

            first_arg = args.first
            # Keyword-only args (e.g. Time.new(in: '+00:00')) still default to current time
            return false if first_arg.is_a?(Prism::KeywordHashNode)
            return false if first_arg.is_a?(Prism::TrueNode) || first_arg.is_a?(Prism::NilNode)

            true
          end

          def extract_constant_path(node)
            case node
            when Prism::ConstantReadNode
              node.name.to_s
            when Prism::ConstantPathNode
              if node.parent.nil?
                node.name.to_s
              else
                parent = extract_constant_path(node.parent)
                parent ? "#{parent}::#{node.name}" : nil
              end
            end
          end

          def record_violation(node, illegal_class, illegal_method)
            @violations << Violation.new(
              workflow_class: @workflow_class,
              owner: @owner,
              method_name: @method_name,
              file: @file,
              line: node.location.start_line,
              column: node.location.start_column,
              illegal_class:,
              illegal_method:,
              source: node.slice
            )
          end
        end
      end
    end
  end
end
