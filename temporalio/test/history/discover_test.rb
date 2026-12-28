# frozen_string_literal: true

require 'history/discover'
require 'test'

class HistoryDiscoveryTest < Test
  def test_helpers_fiber_variants_configs_and_schedule_roots
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, 'temporalio/test'))
      File.write(File.join(root, 'temporalio/test/sample_test.rb'), <<~RUBY)
        module Sample
          class ExampleTest < Test
            also_run_all_tests_in_fiber
            def run_root(type)
              client.start_workflow(type, id: 'one')
            end
            def test_indirect
              %w[a b].each { |value| run_root(MyWorkflow) }
            end
            def test_schedule
              client.create_schedule('schedule', action)
              handle.trigger
            end
            def test_unit
              assert_equal 1, 1
            end
          end
        end
      RUBY
      inventory = HistoryCorpus::Discovery.new(root).scan
      assert_empty inventory.fetch('parse_errors')
      assert_equal 6, inventory.fetch('tests').size
      indirect = inventory.fetch('tests').find { |row| row.fetch('test_id') == 'Sample::ExampleTest#test_indirect' }
      assert indirect.fetch('history_candidate')
      assert_equal ['Sample::ExampleTest#run_root'], indirect.fetch('reachable_helpers')
      refute_empty indirect.fetch('parameter_drivers')
      schedule = inventory.fetch('tests').find { |row| row.fetch('test_id') == 'Sample::ExampleTest#test_schedule' }
      assert_equal 'create_schedule', schedule.fetch('roots').first.fetch('name')
      unit = inventory.fetch('tests').find { |row| row.fetch('test_id') == 'Sample::ExampleTest#test_unit' }
      refute unit.fetch('history_candidate')
    end
  end
end
