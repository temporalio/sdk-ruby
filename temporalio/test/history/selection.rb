# frozen_string_literal: true

require 'json'

module HistoryTests
  module Selection
    def self.install(source, history_only:)
      $LOAD_PATH.unshift(File.join(source, 'temporalio/test'))
      require 'history/replayers'
      require 'test'
      files = Replayers::FILES.select { |_, file| File.file?(File.join(source, 'temporalio/test', "#{file}.rb")) }
      files.each_value { |file| require file }
      declared = Replayers::DECLARATIONS.map { |entry| "#{entry.fetch('owner')}##{entry.fetch('name')}" }
      available = files.keys.flat_map do |class_name|
        Object.const_get(class_name).public_instance_methods.grep(/\Atest_/).map { |name| "#{class_name}##{name}" }
      end
      selected = available.select do |id|
        class_name, name = id.split('#', 2)
        Replayers.reference(class_name, name)
      end
      non_producers = selected.to_h do |id|
        class_name, name = id.split('#', 2)
        recipe = Object.const_get(class_name).history_recipe(name)
        [id, recipe && !recipe.fetch(:produces_history) ? recipe.fetch(:reason) : nil]
      end.compact
      inventory = {
        'declared_test_definitions' => declared.sort,
        'available_declared_test_definitions' => (declared & available).sort,
        'unavailable_declared_test_definitions' => (declared - available).sort,
        'excluded_test_instances' => available.reject { |id| declared.include?(id.delete_suffix('_in_fiber')) }.sort,
        'exclusion_reason' => 'No history_test wrapper; see history/README.md coverage boundaries',
        'selected_test_instances' => selected.sort, 'non_producers' => non_producers
      }
      File.write(ENV.fetch('TEMPORAL_HISTORY_INVENTORY'), "#{JSON.pretty_generate(inventory)}\n")
      return unless history_only

      raise 'No history-enrolled tests available' if selected.empty?

      tests = selected.map { |id| Regexp.escape(id) }
      ARGV << "--name=/\\A(?:#{tests.join('|')})\\z/"
    end
  end
end
