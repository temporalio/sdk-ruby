# frozen_string_literal: true

require 'temporalio/worker/workflow_replayer'
require_relative 'declarations'

module HistoryFactories
  TEST_ROOT = File.expand_path('..', File.dirname(__FILE__))
  DECLARATIONS = HistoryTests::Declarations.scan(TEST_ROOT).freeze
  FILES = DECLARATIONS.to_h do |entry|
    [entry.fetch('owner'), entry.fetch('file').delete_prefix("#{TEST_ROOT}/").delete_suffix('.rb')]
  end.freeze

  def self.factory_name(file, name)
    "#{file.delete_prefix("#{TEST_ROOT}/").delete_suffix('.rb').tr('/', '_')}_#{name.delete_prefix('test_')}"
  end

  DECLARATIONS.each do |entry|
    define_singleton_method(factory_name(entry.fetch('file'), entry.fetch('name'))) do
      require 'test'
      require entry.fetch('file')
      owner = Object.const_get(entry.fetch('owner'))
      recipe = owner.history_recipe(entry.fetch('name'))
      raise "Missing history wrapper: #{entry.fetch('owner')}##{entry.fetch('name')}" unless recipe

      Temporalio::Worker::WorkflowReplayer.new(
        workflows: recipe.fetch(:workflows).map { |name| owner.const_get(name, false) },
        **replay_options(recipe.fetch(:replay), owner)
      )
    end
  end

  def self.reference(class_name, test_name)
    owner = class_name.is_a?(Class) ? class_name : Object.const_get(class_name)
    return unless owner.name

    recipe = owner.history_recipe(test_name) if owner.respond_to?(:history_recipe)
    return unless recipe

    "HistoryFactories.#{factory_name(recipe.fetch(:file), recipe.fetch(:name))}"
  end

  def self.replay_options(profile, owner)
    case profile
    when :default
      {}
    when :payload_codec
      require 'base64_codec'
      {
        data_converter: Temporalio::Converters::DataConverter.new(payload_codec: Base64Codec.new),
        workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
      }
    when :memory_storage, :memory_storage_codec
      require 'base64_codec'
      require 'in_memory_storage_driver'
      {
        namespace: 'default',
        data_converter: Temporalio::Converters::DataConverter.new(
          payload_codec: profile == :memory_storage_codec ? Base64Codec.new : nil,
          external_storage: Temporalio::Converters::ExternalStorage.new(
            drivers: [InMemoryStorageDriver.new], payload_size_threshold: 0
          )
        ),
        workflow_payload_codec_thread_pool: Temporalio::Worker::ThreadPool.default
      }
    when :context_instance
      { interceptors: [owner::ContextInstanceInterceptor.new] }
    when :reserved_names
      { interceptors: [owner::ReservedNameInterceptor.new] }
    when :failing_payload_converter
      { data_converter: Temporalio::Converters::DataConverter.new(payload_converter: owner::FailWorkflowPayloadConverter.new) }
    when :hints
      converter = owner::HintTrackingJSONConverter.new
      components = Temporalio::Converters::PayloadConverter.default.converters.values.map do |item|
        item.is_a?(Temporalio::Converters::PayloadConverter::JSONPlain) ? converter : item
      end
      { data_converter: Temporalio::Converters::DataConverter.new(
        payload_converter: Temporalio::Converters::PayloadConverter::Composite.new(*components)
      ) }
    when :event_group_string_converter
      converter = Temporalio::Converters::PayloadConverter::Composite.new(
        owner::CustomStringConverter.new, *Temporalio::Converters::PayloadConverter.new_with_defaults.converters.values
      )
      { data_converter: Temporalio::Converters::DataConverter.new(payload_converter: converter) }
    when :event_group_interceptor
      { interceptors: [owner::EventGroupOutboundInterceptor.new] }
    when :worker_plugins
      { plugins: [owner::WorkerPluginForTest.new, owner::SecondWorkerPluginForTest.new] }
    when :simple_plugin
      values = []
      converter = owner::ToPayloadTrackingPayloadConverter.new(Temporalio::Converters::PayloadConverter.default)
      plugin = Temporalio::SimplePlugin.new(
        name: 'simple-plugin',
        data_converter: Temporalio::Converters::DataConverter.new(payload_converter: converter),
        workflows: [owner::SimpleWorkflow],
        run_context: lambda { |options, next_call|
          values << options
          next_call.call(options)
        }
      )
      { workflows: [], plugins: [plugin] }
    when :opentelemetry, :nexus_opentelemetry
      provider = OpenTelemetry::SDK::Trace::TracerProvider.new
      exporter = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
      provider.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter))
      name = profile == :opentelemetry ? 'test-tracer' : 'nexus-test-tracer'
      { interceptors: [Temporalio::Contrib::OpenTelemetry::TracingInterceptor.new(provider.tracer(name))] }
    else
      raise ArgumentError, "Unknown history replay profile: #{profile}"
    end
  end
end
