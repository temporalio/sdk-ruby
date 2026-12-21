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
          VALID_MODES = %i[
            default
            persistent_global
            persistent_thread
            amortized
            dummy_parked
            dummy_global
          ].freeze

          DEFAULT_AMORTIZED_IDLE_TIMEOUT = 0.05

          @mode_mutex = Mutex.new
          @mode = (ENV['TEMPORAL_ILLEGAL_CALL_TRACER_MODE']&.to_sym || :default)
          @amortized_idle_timeout = Float(ENV.fetch('TEMPORAL_AMORTIZED_IDLE_TIMEOUT', DEFAULT_AMORTIZED_IDLE_TIMEOUT))
          @global_tracepoint = nil
          @dummy_tracepoint = nil
          @dummy_thread = nil
          @active_by_thread = {}.compare_by_identity
          @thread_tracers = {}.compare_by_identity

          class << self
            attr_accessor :amortized_idle_timeout

            def mode
              @mode
            end

            def mode=(new_mode)
              sym = new_mode.to_sym
              raise ArgumentError, "Unknown tracer mode: #{new_mode}" unless VALID_MODES.include?(sym)

              @mode = sym
            end

            def register_thread_tracer(thread, tracer)
              @thread_tracers[thread] = tracer
            end

            def unregister_thread_tracer(thread)
              @thread_tracers.delete(thread)
            end

            def current_thread_tracer
              @thread_tracers[Thread.current]
            end

            def set_active_for_current_thread(illegal_calls)
              th = Thread.current
              prev = @active_by_thread[th]
              if illegal_calls
                @active_by_thread[th] = illegal_calls
              else
                @active_by_thread.delete(th)
              end
              prev
            end

            def ensure_global_tracepoint!
              return if @global_tracepoint&.enabled?

              @mode_mutex.synchronize do
                return if @global_tracepoint&.enabled?

                active_by_thread = @active_by_thread
                @global_tracepoint ||= TracePoint.new(:call, :c_call) do |tp|
                  illegal_calls = active_by_thread[Thread.current]
                  next unless illegal_calls

                  check_call(tp, illegal_calls) do |&blk|
                    th = Thread.current
                    prev = active_by_thread.delete(th)
                    begin
                      blk.call
                    ensure
                      active_by_thread[th] = prev if prev
                    end
                  end
                end
                @global_tracepoint.enable
              end
            end

            def ensure_dummy_tracepoint!(parked:)
              return if @dummy_tracepoint&.enabled?

              @mode_mutex.synchronize do
                return if @dummy_tracepoint&.enabled?

                @dummy_tracepoint = TracePoint.new(:call, :c_call) { nil }
                if parked
                  @dummy_thread = Thread.new { sleep }
                  @dummy_thread.report_on_exception = false
                  @dummy_tracepoint.enable(target_thread: @dummy_thread)
                else
                  @dummy_tracepoint.enable
                end
              end
            end

            def reset_global_state!
              @mode_mutex.synchronize do
                @global_tracepoint&.disable if @global_tracepoint&.enabled?
                @global_tracepoint = nil
                @dummy_tracepoint&.disable if @dummy_tracepoint&.enabled?
                @dummy_tracepoint = nil
                if @dummy_thread
                  @dummy_thread.kill
                  @dummy_thread.join(1)
                  @dummy_thread = nil
                end
              end
            end

            def check_call(tp, illegal_calls, &disable_temporarily)
              cls = tp.defined_class
              return unless cls.is_a?(Module)

              # Extract the class name from the defined class. This is more difficult than it seems because you have to
              # resolve the attached object of the singleton class. But in older Ruby (at least <= 3.1), the singleton
              # class of things like `Date` does not have `attached_object` so you have to fall back in these rare cases
              # to parsing the string output. Reaching the string parsing component is rare, so this should not have
              # significant performance impact.
              class_name = if cls.singleton_class?
                             if cls.respond_to?(:attached_object)
                               cls = cls.attached_object # steep:ignore
                               return unless cls.is_a?(Module)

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
                  disable_temporarily.call do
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
                    disable_temporarily.call do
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
              return unless invalid_suffix

              raise Workflow::NondeterminismError,
                    "Cannot access #{class_name} #{tp.callee_id} from inside a " \
                    "workflow#{invalid_suffix}. If this is known to be safe, the code can be run in " \
                    'a Temporalio::Workflow::Unsafe.illegal_call_tracing_disabled block.'
            end
          end

          # Per-executor-thread TracePoint holder used by :persistent_thread and :amortized modes.
          class ThreadTracer
            def initialize(thread = Thread.current)
              @thread = thread
              @active_illegal_calls = nil
              @tracepoint = nil
            end

            def tracepoint_enabled?
              !@tracepoint.nil? && @tracepoint.enabled?
            end

            def enable_tracepoint!
              @tracepoint ||= TracePoint.new(:call, :c_call) do |tp|
                # Guard against Ruby 3.2 target_thread leaks and allow cheap disable_temporarily
                illegal_calls = @active_illegal_calls
                next unless illegal_calls && Thread.current == @thread

                IllegalCallTracer.check_call(tp, illegal_calls) { |&blk| disable_temporarily(&blk) }
              end
              @tracepoint.enable(target_thread: @thread) unless @tracepoint.enabled?
            end

            def disable_tracepoint!
              @tracepoint.disable if @tracepoint&.enabled?
            end

            def with_illegal_calls(illegal_calls)
              enable_tracepoint!
              prev = @active_illegal_calls
              @active_illegal_calls = illegal_calls
              yield
            ensure
              @active_illegal_calls = prev
            end

            def disable_temporarily
              prev = @active_illegal_calls
              @active_illegal_calls = nil
              yield
            ensure
              @active_illegal_calls = prev
            end
          end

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
            @illegal_calls = illegal_calls
            @tracepoint = nil
          end

          def enable(&block)
            case IllegalCallTracer.mode
            when :persistent_global
              IllegalCallTracer.ensure_global_tracepoint!
              prev = IllegalCallTracer.set_active_for_current_thread(@illegal_calls)
              begin
                block.call
              ensure
                IllegalCallTracer.set_active_for_current_thread(prev)
              end
            when :persistent_thread, :amortized
              thread_tracer = IllegalCallTracer.current_thread_tracer
              if thread_tracer
                thread_tracer.with_illegal_calls(@illegal_calls, &block)
              else
                enable_scoped(&block)
              end
            when :dummy_parked
              IllegalCallTracer.ensure_dummy_tracepoint!(parked: true)
              enable_scoped(&block)
            when :dummy_global
              IllegalCallTracer.ensure_dummy_tracepoint!(parked: false)
              enable_scoped(&block)
            else
              enable_scoped(&block)
            end
          end

          def disable_temporarily(&)
            case IllegalCallTracer.mode
            when :persistent_global
              prev = IllegalCallTracer.set_active_for_current_thread(nil)
              begin
                yield
              ensure
                IllegalCallTracer.set_active_for_current_thread(prev)
              end
            when :persistent_thread, :amortized
              thread_tracer = IllegalCallTracer.current_thread_tracer
              if thread_tracer
                thread_tracer.disable_temporarily(&)
              else
                disable_temporarily_scoped(&)
              end
            else
              disable_temporarily_scoped(&)
            end
          end

          private

          def scoped_tracepoint
            @tracepoint ||= TracePoint.new(:call, :c_call) do |tp|
              # Manual check for proper thread since we have seen issues in Ruby 3.2 where it leaks
              next unless Thread.current == @enabled_thread

              IllegalCallTracer.check_call(tp, @illegal_calls) { |&blk| disable_temporarily_scoped(&blk) }
            end
          end

          def enable_scoped(&block)
            # This is not reentrant and not expected to be called as such. We've seen leaking issues in Ruby 3.2 where
            # the TracePoint inadvertently remains enabled even for threads that it was not started on. So we will check
            # the thread ourselves. We also use the "enabled thread" concept for disabling checks too, see
            # disable_temporarily for more details.

            @enabled_thread = Thread.current
            scoped_tracepoint.enable do
              block.call
            ensure
              @enabled_thread = nil
            end
          end

          def disable_temporarily_scoped(&)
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
