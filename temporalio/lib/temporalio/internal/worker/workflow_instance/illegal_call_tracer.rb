# frozen_string_literal: true

require 'temporalio/internal/workflow_task_failure_error'
require 'temporalio/worker/illegal_workflow_call_validator'
require 'temporalio/workflow'

module Temporalio
  module Internal
    module Worker
      class WorkflowInstance
        # Class that installs {::TracePoint} to disallow illegal calls.
        class IllegalCallTracer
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

          # Illegal calls are Hash[String, :all | Hash[Symbol, Bool]]
          def initialize(illegal_calls)
            @tracepoint = TracePoint.new(:call, :c_call) do |tp|
              # Manual check for proper thread since we have seen issues in Ruby 3.2 where it leaks
              next unless Thread.current == @enabled_thread

              cls = tp.defined_class
              next unless cls.is_a?(Module)

              # Extract the class name from the defined class. This is more difficult than it seems because you have to
              # resolve the attached object of the singleton class. But in older Ruby (at least <= 3.1), the singleton
              # class of things like `Date` does not have `attached_object` so you have to fall back in these rare cases
              # to parsing the string output. Reaching the string parsing component is rare, so this should not have
              # significant performance impact.
              class_name = if cls.singleton_class?
                             if cls.respond_to?(:attached_object)
                               cls = cls.attached_object # steep:ignore
                               next unless cls.is_a?(Module)

                               cls.name.to_s
                             else
                               cls.to_s.delete_prefix('#<Class:').delete_suffix('>')
                             end
                           else
                             cls.name.to_s
                           end

              # Check if the call is considered illegal
              vals = illegal_calls[class_name]
              invalid_suffix =
                case vals
                when :all
                  ''
                when Temporalio::Worker::IllegalWorkflowCallValidator
                  disable_temporarily do
                    vals.block.call(Temporalio::Worker::IllegalWorkflowCallValidator::CallInfo.new(
                                      class_name:,
                                      method_name: tp.callee_id || :__unknown__,
                                      trace_point: tp
                                    ))
                    nil
                  rescue Exception => e # rubocop:disable Lint/RescueException
                    # Errors that invalidate the whole workflow task (e.g. an async DeadlockError landing while the
                    # validator runs) must propagate with their class intact so they fail the task instead of being
                    # flattened into a NondeterminismError message that futures may store
                    raise if e.is_a?(Internal::WorkflowTaskFailureError)

                    ", reason: #{e}"
                  end
                else
                  per_method = vals&.[](tp.callee_id || :__unknown__)
                  case per_method
                  when true
                    ''
                  when Temporalio::Worker::IllegalWorkflowCallValidator
                    disable_temporarily do
                      per_method.block.call(Temporalio::Worker::IllegalWorkflowCallValidator::CallInfo.new(
                                              class_name:,
                                              method_name: tp.callee_id || :__unknown__,
                                              trace_point: tp
                                            ))
                      nil
                    rescue Exception => e # rubocop:disable Lint/RescueException
                      # See workflow-task-failure comment on the class-level validator rescue above
                      raise if e.is_a?(Internal::WorkflowTaskFailureError)

                      ", reason: #{e}"
                    end
                  end
                end
              if invalid_suffix
                raise Workflow::NondeterminismError,
                      "Cannot access #{class_name} #{tp.callee_id} from inside a " \
                      "workflow#{invalid_suffix}. If this is known to be safe, the code can be run in " \
                      'a Temporalio::Workflow::Unsafe.illegal_call_tracing_disabled block.'
              end
            end
          end

          def enable_for_session
            @session_enabled = true
            @tracepoint.enable
            yield
          ensure
            @tracepoint.disable
            @enabled_thread = nil
            @session_enabled = false
          end

          def enable(&block)
            # This is not reentrant and not expected to be called as such. We've seen leaking issues in Ruby 3.2 where
            # the TracePoint inadvertently remains enabled even for threads that it was not started on. So we will check
            # the thread ourselves. We also use the "enabled thread" concept for disabling checks too, see
            # disable_temporarily for more details.

            @enabled_thread = Thread.current
            if @session_enabled
              begin
                block.call
              ensure
                @enabled_thread = nil
              end
            else
              @tracepoint.enable do
                block.call
              ensure
                @enabled_thread = nil
              end
            end
          end

          def disable_temporarily(&)
            # An earlier version of this used @tracepoint.disable, but in some versions of Ruby, the observed behavior
            # is confusingly not reentrant or at least not predictable. Therefore, instead of calling
            # @tracepoint.disable, we are just unsetting the enabled thread. This means the tracer is still running, but
            # no checks are performed. This is effectively a no-op if tracing was never enabled.

            previous_thread = @enabled_thread
            @enabled_thread = nil
            yield
          ensure
            @enabled_thread = previous_thread
          end
        end
      end
    end
  end
end
