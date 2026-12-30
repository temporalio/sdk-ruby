# frozen_string_literal: true

require 'temporalio/worker/workflow_replayer'
require_relative 'declarations'

module HistoryTests
  # Source discovery and invocation only: all replayer construction belongs to the tests.
  module Replayers
    TEST_ROOT = File.expand_path('..', File.dirname(__FILE__))
    DECLARATIONS = Declarations.scan(TEST_ROOT).freeze
    FILES = DECLARATIONS.to_h do |entry|
      [entry.fetch('owner'), entry.fetch('file').delete_prefix("#{TEST_ROOT}/").delete_suffix('.rb')]
    end.freeze

    def self.reference(class_name, test_name)
      owner = class_name.is_a?(Class) ? class_name : Object.const_get(class_name)
      return unless owner.name && owner.respond_to?(:history_recipe)

      recipe = owner.history_recipe(test_name)
      return unless recipe
      return unless recipe.fetch(:owner).name

      "#{recipe.fetch(:owner).name}.#{recipe.fetch(:replay)}"
    end

    def self.build(reference)
      entry = DECLARATIONS.find { |item| "#{item.fetch('owner')}.#{item.fetch('replay')}" == reference }
      raise ArgumentError, "Unregistered test-owned replay factory: #{reference}" unless entry

      require 'test'
      require entry.fetch('file')
      owner = entry.fetch('owner').split('::').inject(Object) { |scope, name| scope.const_get(name, false) }
      invoke(owner, entry.fetch('replay'))
    end

    def self.invoke(owner, factory)
      reference = "#{owner.name}.#{factory}"
      unless owner.is_a?(Class) && owner < Test && owner.respond_to?(factory)
        raise ArgumentError, "Missing public test-owned replay factory: #{reference}"
      end

      method = owner.method(factory)
      raise ArgumentError, "Replay factories must take exactly zero arguments: #{reference}" unless method.arity.zero?

      replayer = method.call
      unless replayer.is_a?(Temporalio::Worker::WorkflowReplayer)
        raise TypeError, "Replay factory must return WorkflowReplayer: #{reference}"
      end

      replayer
    end
  end
end
