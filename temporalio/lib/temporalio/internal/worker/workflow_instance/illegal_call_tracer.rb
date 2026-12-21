# frozen_string_literal: true

require 'temporalio/internal/workflow_task_failure_error'
require 'temporalio/worker/illegal_workflow_call_validator'
require 'temporalio/workflow'

module Temporalio
  module Internal
    module Worker
      class WorkflowInstance
        # Class that wraps known-illegal methods to disallow calling them from workflow fibers.
        class IllegalCallTracer
          FIBER_KEY = :__temporal_illegal_call_tracer

          # Methods that inspect or set state on the caller's Ruby frame (including $_ for gets/readline) and would
          # misbehave behind a Ruby-level wrapper
          FRAME_SENSITIVE_METHODS = %i[
            eval binding local_variables block_given? iterator? caller caller_locations __method__ __callee__ __dir__
            require_relative gets readline
          ].freeze

          def self.frozen_validated_illegal_calls(illegal_calls)
            illegal_calls.to_h do |key, val|
              raise TypeError, 'Invalid illegal call map, top-level key must be a String' unless key.is_a?(String)

              # @type var fixed_val: :all | Temporalio::Worker::IllegalWorkflowCallValidator | Hash[Symbol, (true | Temporalio::Worker::IllegalWorkflowCallValidator)]
              fixed_val = case val
                          when Temporalio::Worker::IllegalWorkflowCallValidator
                            if val.method_name
                              raise ArgumentError,
                                    'Top level IllegalWorkflowCallValidator instances cannot have method name'
                            end
                            val
                          when Array
                            val.to_h do |sub_val|
                              case sub_val
                              when Symbol
                                [sub_val, true]
                              when Temporalio::Worker::IllegalWorkflowCallValidator
                                unless sub_val.method_name
                                  raise ArgumentError,
                                        'IllegalWorkflowCallValidator instances in array for ' \
                                        "#{key} must have a method name"
                                end

                                [sub_val.method_name, sub_val]
                              else
                                raise TypeError,
                                      'Invalid illegal call array entry for ' \
                                      "#{key}, each value must be a Symbol or an IllegalWorkflowCallValidator"
                              end
                            end.freeze
                          when :all
                            :all
                          else
                            raise TypeError, 'Invalid illegal call map, top-level value must be an Array or :all'
                          end

              [key.frozen? ? key : key.dup.freeze, fixed_val]
            end.freeze
          end

          @install_mutex = Mutex.new
          @wanted = {} # Hash[String, true | Hash[Symbol, true]], true means all methods
          @wrapper_modules = {} # Hash[Module, Module]
          @entries = [] # Array[[String, Symbol]] indexed by wrapper ID
          @loaded_features_size = -1

          class << self
            attr_reader :entries

            # Globally and irreversibly wrap every method referenced by the given illegal calls so that, from then on,
            # calls are checked whenever the calling fiber has a tracer set.
            def install(illegal_calls)
              @install_mutex.synchronize do
                illegal_calls.each do |class_name, vals|
                  if vals.is_a?(Hash)
                    existing = @wanted[class_name]
                    next if existing == true

                    existing = (@wanted[class_name] = {}) unless existing.is_a?(Hash)
                    vals.each_key { |name| existing[name] = true }
                  else
                    @wanted[class_name] = true
                  end
                end
                refresh_locked
              end
            end

            # Classes/methods may be defined by code loaded after install. Rescanning on every load is expensive, so
            # this only rescans when the set of loaded features has changed.
            def refresh_if_needed
              return if $LOADED_FEATURES.size == @loaded_features_size

              @install_mutex.synchronize { refresh_locked }
            end

            private

            def refresh_locked
              @loaded_features_size = $LOADED_FEATURES.size
              @wanted.each do |class_name, names|
                mod = resolve_module(class_name)
                next unless mod

                [mod, mod.singleton_class].each do |target|
                  own = target.instance_methods(false) + target.private_instance_methods(false)
                  own &= names.keys if names.is_a?(Hash)
                  own.each { |name| wrap(target, mod, name) }
                end
              end
            end

            def resolve_module(class_name)
              mod = Object
              class_name.split('::').each do |part|
                return nil unless mod.const_defined?(part, false) && !mod.autoload?(part)

                mod = mod.const_get(part, false)
                return nil unless mod.is_a?(Module)
              end
              mod.name ? mod : nil
            end

            def wrap(target, mod, name)
              return if FRAME_SENSITIVE_METHODS.include?(name)

              wrapper = @wrapper_modules[target] ||= Module.new.tap { |m| target.prepend(m) }
              return if wrapper.method_defined?(name, false) || wrapper.private_method_defined?(name, false)

              id = @entries.size
              method = target.instance_method(name)
              # A real parameter list lets YJIT optimize the super call; argument forwarding costs ~30ns more per call
              params, args = if method.arity.between?(0, 8) && method.parameters.all? { |(t, _)| t == :req }
                               a = Array.new(method.arity) { |i| "a#{i}" }
                               [(a + ['&']).join(', '), a.join(', ')]
                             else
                               ['...', '...']
                             end
              check_args = args.empty? ? '' : ", #{args}"
              # String eval instead of define_method keeps wrappers Ractor-safe and ~2x cheaper
              wrapper.module_eval(<<~RUBY, __FILE__, __LINE__ + 1)
                # def sleep(...)
                #   if (__temporal_tracer = ::Fiber[:__temporal_illegal_call_tracer])
                #     __temporal_tracer.check(12, self, ...)
                #   end
                #   super
                # end
                def #{name}(#{params})
                  if (__temporal_tracer = ::Fiber[:#{FIBER_KEY}])
                    __temporal_tracer.check(#{id}, self#{check_args})
                  end
                  super
                end
              RUBY
              @entries << [mod.name.to_s.freeze, name].freeze
              if target.private_method_defined?(name, false)
                wrapper.send(:private, name)
              elsif target.protected_method_defined?(name, false)
                wrapper.send(:protected, name)
              end
            rescue SyntaxError
              # Names not expressible with def are left unwrapped since define_method blocks are not Ractor-shareable
              nil
            end
          end

          # Illegal calls are Hash[String, :all | Hash[Symbol, Bool]]
          def initialize(illegal_calls)
            @illegal_calls = illegal_calls
          end

          def check(id, receiver, *args, **kwargs)
            class_name, method_name = IllegalCallTracer.entries[id]
            vals = @illegal_calls[class_name]
            validator = case vals
                        when nil
                          return
                        when :all
                          nil
                        when Temporalio::Worker::IllegalWorkflowCallValidator
                          vals
                        else
                          per_method = vals[method_name]
                          return unless per_method

                          per_method == true ? nil : per_method
                        end
            invalid_suffix = if validator
                               disable_temporarily do
                                 validator.block.call(Temporalio::Worker::IllegalWorkflowCallValidator::CallInfo.new(
                                                        class_name:, method_name:, trace_point: nil, receiver:, args:,
                                                        kwargs:
                                                      ))
                                 return
                               rescue Exception => e # rubocop:disable Lint/RescueException
                                 # Errors that invalidate the whole workflow task (e.g. an async DeadlockError landing
                                 # while the validator runs) must propagate with their class intact so they fail the
                                 # task instead of being flattened into a NondeterminismError message that futures may
                                 # store
                                 raise if e.is_a?(Internal::WorkflowTaskFailureError)

                                 ", reason: #{e}"
                               end
                             else
                               ''
                             end
            raise Workflow::NondeterminismError,
                  "Cannot access #{class_name} #{method_name} from inside a " \
                  "workflow#{invalid_suffix}. If this is known to be safe, the code can be run in " \
                  'a Temporalio::Workflow::Unsafe.illegal_call_tracing_disabled block.'
          end

          # Checks only apply to the current fiber, and fibers it creates, while this tracer is set
          def enable
            previous = Fiber[FIBER_KEY]
            Fiber[FIBER_KEY] = self
            yield
          ensure
            Fiber[FIBER_KEY] = previous
          end

          def disable_temporarily
            previous = Fiber[FIBER_KEY]
            return yield unless previous

            Fiber[FIBER_KEY] = nil
            begin
              yield
            ensure
              Fiber[FIBER_KEY] = previous
            end
          end
        end
      end
    end
  end
end
