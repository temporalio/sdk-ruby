# frozen_string_literal: true

require 'history/plugin'
require 'test'

class HistoryPluginTest < Test
  TARGET = '127.0.0.1:1'

  class Service
    attr_reader :calls

    def initialize(histories)
      @histories = histories
      @connection = Struct.new(:target_host, :options).new(TARGET, Struct.new(:tls, :api_key).new(nil, nil))
      @calls = []
    end

    def get_workflow_execution_history(request)
      key = [request.execution.workflow_id, request.execution.run_id, request.next_page_token]
      @calls << key
      @histories.fetch(key)
    end
  end

  def history_page(events, token: '')
    Temporalio::Api::WorkflowService::V1::GetWorkflowExecutionHistoryResponse.new(
      history: Temporalio::Api::History::V1::History.new(events:),
      next_page_token: token
    )
  end

  def test_pagination_children_successors_and_shutdown_snapshot
    event = Temporalio::Api::History::V1::HistoryEvent
    histories = {
      ['root', 'run', ''] => history_page(
        [event.new(workflow_task_completed_event_attributes:
                     Temporalio::Api::History::V1::WorkflowTaskCompletedEventAttributes.new)], token: 'page2'
      ),
      %w[root run page2] => history_page([
                                           event.new(child_workflow_execution_started_event_attributes:
                                                       Temporalio::Api::History::V1::ChildWorkflowExecutionStartedEventAttributes.new(
                                                         namespace: 'child-ns',
                                                         workflow_execution: Temporalio::Api::Common::V1::WorkflowExecution.new(
                                                           workflow_id: 'child', run_id: 'child-run'
                                                         )
                                                       )),
                                           event.new(workflow_execution_continued_as_new_event_attributes:
                                                       Temporalio::Api::History::V1::WorkflowExecutionContinuedAsNewEventAttributes.new(
                                                         new_execution_run_id: 'next-run'
                                                       ))
                                         ]),
      ['child', 'child-run', ''] => history_page([]),
      ['root', 'next-run', ''] => history_page([])
    }
    service = Service.new(histories)
    HistoryCorpus::LOCAL_TARGETS[TARGET] = true
    collector = HistoryCorpus::Collector.new('test', 'HistoryFixture.replay_test')
    collector.record(service, 'default', 'root', 'run')
    collector.snapshot(target: TARGET)
    assert_equal 4, service.calls.size
    assert_equal 3, collector.instance_variable_get(:@histories).size
    assert(collector.instance_variable_get(:@histories).keys.any? { |key| key[1] == 'child-ns' })
    collector.snapshot
    assert_equal 4, service.calls.size
  ensure
    HistoryCorpus::LOCAL_TARGETS.delete(TARGET)
  end

  def test_unregistered_server_and_missing_run_rejected
    collector = HistoryCorpus::Collector.new('test', 'HistoryFixture.replay_test')
    assert_raises(RuntimeError) { collector.record(Service.new({}), 'default', 'id', 'run') }
    assert_raises(RuntimeError) { collector.record(Service.new({}), 'default', 'id', '') }
  end

  def test_prefix_without_completed_workflow_task_is_counted_but_not_written
    original_directory = HistoryCorpus.directory
    initial = HistoryCorpus::REPORT.fetch('tests').size
    Dir.mktmpdir do |directory|
      HistoryCorpus.directory = directory
      collector = HistoryCorpus::Collector.new('test', 'HistoryFixture.replay_test')
      collector.instance_variable_get(:@histories)[[TARGET, 'default', 'wf', 'run']] = '{"events":[]}'
      collector.publish
      assert_empty Dir.glob("#{directory}/**/manifest.json")
      assert_equal 1, HistoryCorpus::REPORT.fetch('tests').last.fetch('omitted_no_completed_task')
    end
  ensure
    HistoryCorpus.directory = original_directory
    HistoryCorpus::REPORT.fetch('tests').slice!(initial..)
  end

  def test_only_full_lifecycle_pass_publishes
    initial = HistoryCorpus::REPORT.fetch('tests').size
    %i[setup body teardown skip pass].each do |phase|
      test_class = Class.new(Test) do
        # @type self: singleton(Test)
        define_singleton_method(:name) { 'WorkerWorkflowTest' }
        define_method(:setup) do
          # @type self: Test
          flunk 'setup failure' if phase == :setup
        end
        history_test :test_simple, replay: :replay_fixture do
          flunk 'body failure' if phase == :body
          skip 'skip' if phase == :skip
          assert true
        end
        define_method(:teardown) do
          # @type self: Test
          flunk 'teardown failure' if phase == :teardown
        end
        define_method(:after_teardown) { nil }
      end
      Minitest::Runnable.runnables.delete(test_class)
      test_class.prepend(HistoryCorpus::TestHook) unless test_class.ancestors.include?(HistoryCorpus::TestHook)
      test_class.new('test_simple').run
      assert_nil HistoryCorpus.active
    end
    assert_equal initial + 1, HistoryCorpus::REPORT.fetch('tests').size
  ensure
    HistoryCorpus::REPORT.fetch('tests').slice!(initial..)
  end

  def test_registered_factories_are_owned_by_tests
    HistoryTests::Replayers::DECLARATIONS.each do |entry|
      require entry.fetch('file')
      owner = Object.const_get(entry.fetch('owner'))
      assert owner.method_defined?(entry.fetch('name'))
      assert owner.respond_to?(entry.fetch('replay'))
      assert_equal 0, owner.method(entry.fetch('replay')).arity
    end
  end

  def test_replay_factories_construct_without_live_fixtures
    HistoryTests::Replayers::DECLARATIONS.each do |entry|
      require entry.fetch('file')
      reference = HistoryTests::Replayers.reference(entry.fetch('owner'), entry.fetch('name'))
      raise 'Missing declared replay factory' unless reference

      assert_equal "#{entry.fetch('owner')}.#{entry.fetch('replay')}", reference
      assert_instance_of Temporalio::Worker::WorkflowReplayer, HistoryTests::Replayers.build(reference)
    end
  end
end
