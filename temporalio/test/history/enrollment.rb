# frozen_string_literal: true

module HistoryTests
  module ClassMethods
    def history_test(name, replay:, produces_history: true, reason: nil, &body)
      name = name.to_s
      raise ArgumentError, 'History tests need a test_ name and a body' unless name.start_with?('test_') && body
      unless replay.is_a?(Symbol) && /\Areplay_[a-z0-9_]+\z/.match?(replay.to_s)
        raise ArgumentError, 'Name an explicit test-owned replay_ factory method'
      end
      raise ArgumentError, "History test already defined: #{name}" if method_defined?(name.to_sym, false)
      unless [true, false].include?(produces_history) &&
             (produces_history ? reason.nil? : reason.is_a?(String) && !reason.strip.empty?)
        raise ArgumentError, 'Non-producers must explicitly set produces_history: false and explain why'
      end

      location = body.source_location
      raise ArgumentError, 'History test bodies need a Ruby source location' unless location

      recipe = {
        owner: self, name:, replay:, produces_history:, reason:,
        file: location.first
      }.freeze
      (@history_recipes ||= {})[name] = recipe
      define_method(name, &body)
      (@history_methods ||= {})[name] = instance_method(name)
      # method_added may create the harness's fiber variant while defining the ordinary test.
      fiber_name = "#{name}_in_fiber"
      if instance_variable_get(:@also_run_all_tests_in_fiber) && method_defined?(fiber_name.to_sym, false)
        @history_recipes[fiber_name] = recipe
        @history_methods[fiber_name] = instance_method(fiber_name)
      end
      name.to_sym
    end

    def history_recipe(name)
      return unless method_defined?(name)

      owner = instance_method(name).owner
      recipe = owner.instance_variable_get(:@history_recipes)&.[](name.to_s)
      # An ordinary override must not inherit enrollment from the method it replaces.
      recipe if recipe && owner.instance_variable_get(:@history_methods)&.[](name.to_s) == instance_method(name)
    end
  end
end
