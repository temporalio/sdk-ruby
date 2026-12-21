# frozen_string_literal: true

require 'logger'
require 'securerandom'
require 'stringio'
require 'temporalio/internal/worker/illegal_call_static_analyzer'
require 'temporalio/worker'
require 'temporalio/worker/workflow_replayer'
require 'temporalio/workflow'
require 'test'

module Worker
  class IllegalCallStaticAnalyzerTest < Test
    module UserHelperModule
      def helper_time
        Time.now
      end
    end

    class ExternalHelper
      def self.sneaky_time
        Time.now
      end
    end

    class BaseWorkflow < Temporalio::Workflow::Definition
      def base_sleep
        sleep(0.1)
      end
    end

    class InheritedAndIncludedWorkflow < BaseWorkflow
      include UserHelperModule

      def execute
        base_sleep
        helper_time
      end
    end

    class OptOutWorkflow < Temporalio::Workflow::Definition
      def execute
        Temporalio::Workflow::Unsafe.illegal_call_tracing_disabled { Time.now }
        Temporalio::Workflow::Unsafe.durable_scheduler_disabled { sleep(0.1) }
        Time.new(2025, 1, 1)
        Time.new('2025-01-01 00:00:00')
        Time.iso8601('2025-01-01T00:00:00Z')
      end
    end

    class UncatchableStaticallyWorkflow < Temporalio::Workflow::Definition
      def execute
        send(:rand)
        ExternalHelper.sneaky_time
      end
    end

    class BadTimeWorkflow < Temporalio::Workflow::Definition
      def execute
        Time.now.to_i
      end
    end

    def test_follows_ancestors_and_included_modules
      analyzer = Temporalio::Internal::Worker::IllegalCallStaticAnalyzer.new(
        illegal_calls: Temporalio::Worker.default_illegal_workflow_calls
      )
      violations = analyzer.analyze([InheritedAndIncludedWorkflow])
      assert_equal 2, violations.size
      pairs = violations.map { |v| [v.illegal_class, v.illegal_method] }.sort_by(&:first)
      assert_equal [['Kernel', :sleep], ['Time', :now]], pairs
    end

    def test_respects_unsafe_opt_out_and_safe_time_new
      analyzer = Temporalio::Internal::Worker::IllegalCallStaticAnalyzer.new(
        illegal_calls: Temporalio::Worker.default_illegal_workflow_calls
      )
      violations = analyzer.analyze([OptOutWorkflow])
      assert_empty violations
    end

    def test_known_static_blind_spots
      analyzer = Temporalio::Internal::Worker::IllegalCallStaticAnalyzer.new(
        illegal_calls: Temporalio::Worker.default_illegal_workflow_calls
      )
      violations = analyzer.analyze([UncatchableStaticallyWorkflow])
      assert_empty violations
    end

    def test_worker_static_check_raise_and_warn
      task_queue = "tq-#{SecureRandom.uuid}"
      assert_raises(Temporalio::Workflow::NondeterminismError) do
        Temporalio::Worker.new(
          client: env.client,
          task_queue:,
          workflows: [BadTimeWorkflow],
          static_illegal_call_check: :raise
        )
      end

      log_io = StringIO.new
      Temporalio::Worker.new(
        client: env.client,
        task_queue:,
        workflows: [BadTimeWorkflow],
        logger: Logger.new(log_io, level: Logger::WARN),
        static_illegal_call_check: :warn
      )
      assert_includes log_io.string, 'Cannot access Time now from inside a workflow'
    end

    def test_worker_auto_switch_skips_tracer_for_non_test_client
      prod_client = Temporalio::Client.new(**env.client.options.to_h)
      refute prod_client._test_environment

      task_queue = "tq-#{SecureRandom.uuid}"
      worker = Temporalio::Worker.new(
        client: prod_client,
        task_queue:,
        workflows: [BadTimeWorkflow],
        logger: Logger.new(nil)
      )
      # Live production worker skips runtime tracer by default; Time.now runs without failing the task.
      worker.run do
        res = prod_client.execute_workflow(BadTimeWorkflow, id: "wf-#{SecureRandom.uuid}", task_queue:)
        assert_kind_of Integer, res
      end

      # Replayer with single_enable_tracer: true catches the illegal call during replay.
      history = prod_client.workflow_handle(
        prod_client.list_workflows("TaskQueue = '#{task_queue}'").first.id
      ).fetch_history
      replayer = Temporalio::Worker::WorkflowReplayer.new(
        workflows: [BadTimeWorkflow],
        single_enable_tracer: true,
        logger: Logger.new(nil)
      )
      err = assert_raises(Temporalio::Workflow::InvalidWorkflowStateError) do
        replayer.replay_workflow(history)
      end
      assert_includes err.message, 'Cannot access Time now from inside a workflow'
    end
  end
end
