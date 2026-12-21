# frozen_string_literal: true

require 'securerandom'
require 'temporalio/client'
require 'temporalio/testing'
require 'temporalio/worker'
require 'temporalio/workflow'
require 'test'
require 'tmpdir'

class IllegalCallPrependTest < Test
  class ScenarioWorkflow < Temporalio::Workflow::Definition
    def execute(scenario)
      case scenario
      when 'after_sleep'
        Temporalio::Workflow.sleep(0.01)
        Time.now
      when 'wait_condition'
        Temporalio::Workflow.wait_condition { Kernel.rand > 2 }
      when 'child_fiber'
        Temporalio::Workflow::Future.new { Kernel.rand }.wait
      when 'disabled_does_not_leak'
        future = Temporalio::Workflow::Future.new { Kernel.rand }
        Temporalio::Workflow::Unsafe.illegal_call_tracing_disabled { Temporalio::Workflow.sleep(0.01) }
        future.wait
      when 'eval'
        eval('1 + 1') # rubocop:disable Style/EvalWithLocation
      when 'late_required'
        Object.const_get('IllegalCallPrependLate').new.go
      when 'custom_validator'
        IllegalCallPrependTarget.new.go(1, key: :bad)
      end
    end
  end

  class InitWorkflow < Temporalio::Workflow::Definition
    workflow_init
    def initialize(_arg)
      @value = Time.now
    end

    def execute(_arg) = 'done'
  end

  class IllegalCallPrependTarget
    def go(val, key: nil) = [val, key]
  end

  def run_scenario(workflow, arg, illegal_calls: Temporalio::Worker.default_illegal_workflow_calls)
    worker = Temporalio::Worker.new(client: env.client, task_queue: "tq-#{SecureRandom.uuid}", workflows: [workflow],
                                    illegal_workflow_calls: illegal_calls)
    worker.run do
      handle = env.client.start_workflow(workflow, arg, id: "wf-#{SecureRandom.uuid}", task_queue: worker.task_queue)
      yield handle
    end
  end

  def assert_illegal(workflow, arg, message, **)
    run_scenario(workflow, arg, **) do |handle|
      assert_eventually_task_fail(handle:, message_contains: "Cannot access #{message} from inside a workflow")
      handle.terminate
    end
  end

  def test_code_after_await_is_checked
    assert_illegal(ScenarioWorkflow, 'after_sleep', 'Time now')
  end

  def test_wait_condition_is_checked
    assert_illegal(ScenarioWorkflow, 'wait_condition', 'Kernel rand')
  end

  def test_child_fiber_is_checked
    assert_illegal(ScenarioWorkflow, 'child_fiber', 'Kernel rand')
  end

  def test_disabled_block_does_not_leak_to_other_fibers
    assert_illegal(ScenarioWorkflow, 'disabled_does_not_leak', 'Kernel rand')
  end

  def test_workflow_init_is_checked
    assert_illegal(InitWorkflow, 'arg', 'Time now')
  end

  def test_eval_still_works_and_is_not_checked
    run_scenario(ScenarioWorkflow, 'eval') { |handle| assert_equal 2, handle.result }
    x = 5 # rubocop:disable Lint/UselessAssignment
    assert_equal 5, eval('x') # rubocop:disable Style/EvalWithLocation
  end

  def test_custom_validator_receives_args
    seen = nil
    calls = Temporalio::Worker.default_illegal_workflow_calls.merge(
      'IllegalCallPrependTest::IllegalCallPrependTarget' => [
        Temporalio::Worker::IllegalWorkflowCallValidator.new(method_name: :go) do |info|
          seen = [info.receiver.class, info.args, info.kwargs]
          raise 'bad key' if info.kwargs[:key] == :bad
        end
      ]
    )
    assert_illegal(ScenarioWorkflow, 'custom_validator', 'IllegalCallPrependTest::IllegalCallPrependTarget go',
                   illegal_calls: calls)
    assert_equal [IllegalCallPrependTarget, [1], { key: :bad }], seen
  end

  def test_late_loaded_class
    calls = Temporalio::Worker.default_illegal_workflow_calls.merge(
      'IllegalCallPrependLate' => :all
    )
    Dir.mktmpdir do |dir|
      run_scenario(ScenarioWorkflow, 'late_required', illegal_calls: calls) do |handle|
        path = File.join(dir, 'illegal_call_prepend_late.rb')
        File.write(path, "class IllegalCallPrependLate; def go = 'ok'; end\n")
        require path
        assert_eventually_task_fail(handle:,
                                    message_contains: 'Cannot access IllegalCallPrependLate go from inside a workflow')
        handle.terminate
      end
    end
  end

  def test_ractor
    skip 'Ractor not supported' unless defined?(Ractor)

    run_scenario(ScenarioWorkflow, 'eval') { |handle| assert_equal 2, handle.result }
    r = Ractor.new do
      t = Time.now
      [t.is_a?(Time), rand.is_a?(Float), Thread::Mutex.new.synchronize { :ok }]
    end
    assert_equal [true, true, :ok], r.respond_to?(:value) ? r.value : r.take
  end
end
