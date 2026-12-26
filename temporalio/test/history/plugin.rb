# frozen_string_literal: true

require 'history/corpus'
require 'history/factories'
require 'temporalio/client/connection/workflow_service'
require 'temporalio/workflow_history'

module HistoryCorpus
  class << self
    attr_accessor :active, :directory, :revision
  end
  LOCAL_TARGETS = {} # rubocop:disable Style/MutableConstant -- Tracks running server lifetimes.
  SUCCESSOR_FIELDS = %i[
    workflow_execution_completed_event_attributes workflow_execution_failed_event_attributes
    workflow_execution_timed_out_event_attributes workflow_execution_continued_as_new_event_attributes
  ].freeze
  CLOSED_EVENT_TYPES = %w[
    EVENT_TYPE_WORKFLOW_EXECUTION_COMPLETED EVENT_TYPE_WORKFLOW_EXECUTION_FAILED
    EVENT_TYPE_WORKFLOW_EXECUTION_CANCELED EVENT_TYPE_WORKFLOW_EXECUTION_TERMINATED
    EVENT_TYPE_WORKFLOW_EXECUTION_TIMED_OUT EVENT_TYPE_WORKFLOW_EXECUTION_CONTINUED_AS_NEW
  ].freeze
  REPORT = { 'tests' => [], 'histories' => 0, 'omitted_no_completed_task' => 0 }.freeze

  def self.native_identity
    @native_identity ||= begin
      path = $LOADED_FEATURES.find { |feature| feature.match?(/temporalio_bridge\.(bundle|so)\z/) }
      raise 'Cannot identify the producing native bridge' unless path

      { 'path' => path, 'sha256' => Digest::SHA256.file(path).hexdigest }.freeze
    end
  end

  # One collector spans setup, the test body, teardown, and background RPC threads.
  class Collector
    def initialize(test_id, factory)
      @test_id = test_id
      @factory = factory
      @executions = {}
      @histories = {}
      @frozen_targets = {}
      @mutex = Mutex.new
    end

    def record(service, namespace, workflow_id, run_id)
      raise 'Capture requires a concrete run ID' if run_id.to_s.empty?

      connection = service.instance_variable_get(:@connection)
      target = connection.target_host
      raise "Capture requires a real start_local server, not #{target}" unless LOCAL_TARGETS[target]
      if connection.options.tls || connection.options.api_key
        raise 'TLS/API-key connections are not authorized for capture'
      end

      @mutex.synchronize { @executions[[target, namespace, workflow_id, run_id]] = service }
    end

    def observe(service, rpc, request, response)
      case rpc
      when 'start_workflow_execution', 'signal_with_start_workflow_execution', 'reset_workflow_execution'
        workflow_id = rpc == 'reset_workflow_execution' ? request.workflow_execution.workflow_id : request.workflow_id
        record(service, request.namespace, workflow_id, response.run_id)
      when 'execute_multi_operation'
        request.operations.zip(response.responses).each do |operation, result|
          next unless operation.start_workflow

          start = operation.start_workflow
          record(service, request.namespace, start.workflow_id, result.start_workflow.run_id)
        end
      end
    end

    def snapshot(target: nil)
      visited = {}
      loop do
        pending = @mutex.synchronize { @executions.dup }.reject do |key, _|
          visited[key] || @frozen_targets[key.first] || (target && key.first != target)
        end
        break if pending.empty?

        pending.each do |key, service|
          visited[key] = true
          _, namespace, workflow_id, run_id = key
          events = []
          token = ''
          loop do
            response = service.get_workflow_execution_history(
              Temporalio::Api::WorkflowService::V1::GetWorkflowExecutionHistoryRequest.new(
                namespace:,
                execution: Temporalio::Api::Common::V1::WorkflowExecution.new(workflow_id:, run_id:),
                next_page_token: token
              )
            )
            events.concat(response.history.events.to_a)
            token = response.next_page_token
            break if token.empty?
          end
          @histories[key] = Temporalio::WorkflowHistory.new(events).to_history_json
          events.each do |event|
            child = event.child_workflow_execution_started_event_attributes
            if child
              child_namespace = child.namespace.empty? ? namespace : child.namespace
              record(service, child_namespace, child.workflow_execution.workflow_id, child.workflow_execution.run_id)
            end
            SUCCESSOR_FIELDS.each do |field|
              attributes = event.public_send(field)
              successor = attributes&.new_execution_run_id
              record(service, namespace, workflow_id, successor) unless successor.to_s.empty?
            end
          end
        end
      end
      @frozen_targets[target] = true if target
    end

    def publish
      snapshot
      counts = { 'test_id' => @test_id, 'replay_factory' => @factory, 'histories' => 0,
                 'omitted_no_completed_task' => 0 }
      @histories.each do |key, bytes|
        history = JSON.parse(bytes)
        unless HistoryCorpus.replayable?(history)
          counts['omitted_no_completed_task'] += 1
          next
        end
        _, namespace, workflow_id, run_id = key
        start = history.fetch('events').first.fetch('workflowExecutionStartedEventAttributes')
        last = history.fetch('events').last.fetch('eventType')
        HistoryCorpus.write_case(
          HistoryCorpus.directory,
          {
            'schema_version' => 1, 'sdk_version' => Temporalio::VERSION,
            'source_revision' => HistoryCorpus.revision,
            'runtime' => {
              'ruby' => RUBY_DESCRIPTION,
              'gems' => Gem.loaded_specs.sort.to_h.transform_values { |spec| spec.version.to_s },
              'sdk_path' => $LOADED_FEATURES.find { |path| path.end_with?('/temporalio/client.rb') },
              'native_path' => $LOADED_FEATURES.find { |path| path.match?(/temporalio_bridge\.(bundle|so)\z/) },
              'native_sha256' => HistoryCorpus.native_identity.fetch('sha256'),
              'sdk_package_sha256' => ENV.fetch('TEMPORAL_HISTORY_SDK_PACKAGE_SHA256', nil),
              'sdk_release_revision' => ENV.fetch('TEMPORAL_HISTORY_SDK_REVISION', nil)
            },
            'workflow_environment' => 'local', 'test_id' => @test_id, 'replay_factory' => @factory,
            'namespace' => namespace, 'workflow_id' => workflow_id, 'run_id' => run_id,
            'workflow_type' => start.fetch('workflowType').fetch('name'),
            'closed' => CLOSED_EVENT_TYPES.include?(last)
          },
          bytes
        )
        counts['histories'] += 1
      end
      REPORT.fetch('tests') << counts
    end
  end

  module ServiceHook
    def invoke_rpc(rpc:, request:, **kwargs)
      response = super
      HistoryCorpus.active&.observe(self, rpc, request, response)
      response
    end
  end

  module EnvironmentHook
    def initialize(*args, **kwargs)
      super
      LOCAL_TARGETS[client.connection.target_host] = true unless supports_time_skipping?
    end

    def shutdown
      HistoryCorpus.active&.snapshot(target: client.connection.target_host)
    ensure
      LOCAL_TARGETS.delete(client.connection.target_host)
      super
    end
  end

  module TestHook
    def run
      factory = HistoryFactories.reference(self.class.name, name)
      return super unless factory

      raise 'Concurrent test capture is unsupported' if HistoryCorpus.active

      HistoryCorpus.active = Collector.new("#{self.class.name}##{name}", factory)
      super
      capture_exceptions { HistoryCorpus.active.publish } if passed?
      Minitest::Result.from(self)
    ensure
      HistoryCorpus.active = nil if factory
    end
  end

  def self.install!
    option = ARGV.find { |arg| arg.start_with?('--export-histories=') }
    ARGV.delete(option) if option
    destination = option ? option.split('=', 2).last : ENV.fetch('TEMPORAL_TEST_HISTORY_DIR')
    raise 'History export destination cannot be empty' if destination.empty?

    self.directory = File.expand_path(destination)
    self.revision = source_revision
    if ENV['TEMPORAL_TEST_ENV_CONFIG_SERVER'] || ARGV.include?('--cloud') ||
       (defined?(TemporalioTestMode) && TemporalioTestMode.cloud?) ||
       !ENV.fetch('TEMPORAL_TEST_CLIENT_TARGET_HOST', '').empty?
      raise 'External/cloud/envconfig capture is not authorized; use start_local'
    end

    Temporalio::Client::Connection::WorkflowService.prepend(ServiceHook)
    Temporalio::Testing::WorkflowEnvironment.const_get(:Ephemeral).prepend(EnvironmentHook)
    Test.prepend(TestHook)
    Minitest.after_run do
      FileUtils.mkdir_p(directory)
      report = REPORT.merge(
        'histories' => REPORT.fetch('tests').sum { |test| test.fetch('histories') },
        'omitted_no_completed_task' => REPORT.fetch('tests').sum { |test| test.fetch('omitted_no_completed_task') }
      )
      report_path = File.join(directory, "export-report-#{Temporalio::VERSION}-#{Process.pid}.json")
      File.write(report_path, "#{JSON.pretty_generate(report)}\n")
      puts "History export: #{report.fetch('tests').size} test instances, #{report.fetch('histories')} histories"
    end
  end
end
