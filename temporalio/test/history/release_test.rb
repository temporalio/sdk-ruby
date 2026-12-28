# frozen_string_literal: true

# This launcher intentionally does not add released SDK source lib/ to the load path.
require 'base64'
require 'digest'
require 'json'
require 'rubygems'

if $PROGRAM_NAME == __FILE__
  version, source = ARGV.shift(2)
  abort 'Usage: ruby test/history/release_test.rb VERSION SOURCE_DIRECTORY [TESTOPTS]' unless version && source
  source = File.expand_path(source)
  history_only = ARGV.delete('--history-only')
  ENV['TEMPORAL_HISTORY_REPOSITORY'] ||= File.expand_path('../../..', File.dirname(__FILE__))
  metadata_path = ENV.fetch('TEMPORAL_HISTORY_SOURCE_METADATA', File.join(source, 'source.json'))
  metadata = JSON.parse(File.read(metadata_path))
  abort 'Source release/version mismatch' unless metadata.fetch('release') == "v#{version}"
  ENV['TEMPORAL_HISTORY_SOURCE_REVISION'] = metadata.fetch('source_revision')
  ENV['TEMPORAL_HISTORY_SDK_REVISION'] = metadata.fetch('sdk_release_revision')
  gem 'temporalio', version
  require 'temporalio/client'
  require 'temporalio/worker/workflow_replayer'
  spec = Gem.loaded_specs.fetch('temporalio')
  abort 'Release capture requires an installed gem specification' unless spec.is_a?(Gem::Specification)

  ENV['TEMPORAL_HISTORY_SDK_PACKAGE_SHA256'] = Digest::SHA256.file(spec.cache_file).hexdigest
  native = $LOADED_FEATURES.find { |path| path.match?(/temporalio_bridge\.(bundle|so)\z/) }
  abort 'Wrong SDK version loaded' unless version == Temporalio::VERSION
  abort 'Wrong native runtime loaded' unless native&.start_with?("#{spec.full_gem_path}/")
  abort 'Wrong Ruby SDK loaded' unless $LOADED_FEATURES.grep(%r{/temporalio/client.rb\z}).all? do |path|
    path.start_with?("#{spec.full_gem_path}/")
  end
  $LOAD_PATH.unshift(File.join(source, 'temporalio/test'))
  require 'history/replayers'
  require 'test'
  files = HistoryTests::Replayers::FILES.select do |_, file|
    File.file?(File.join(source, 'temporalio/test', "#{file}.rb"))
  end
  files.each_value { |file| require file }
  declared = HistoryTests::Replayers::DECLARATIONS.map do |entry|
    "#{entry.fetch('owner')}##{entry.fetch('name')}"
  end
  available = files.keys.flat_map do |class_name|
    Object.const_get(class_name).public_instance_methods.grep(/\Atest_/).map { |name| "#{class_name}##{name}" }
  end
  inventory = {
    'release' => version, 'declared_test_definitions' => declared.sort,
    'available_declared_test_definitions' => (declared & available).sort,
    'unavailable_declared_test_definitions' => (declared - available).sort,
    'excluded_test_instances' => available.reject { |name| declared.include?(name.delete_suffix('_in_fiber')) }.sort,
    'exclusion_reason' => 'No history_test wrapper on the original method; see history/README.md coverage boundaries'
  }
  selected = available.select do |id|
    class_name, name = id.split('#', 2)
    HistoryTests::Replayers.reference(class_name, name)
  end
  inventory['selected_test_instances'] = selected.sort
  inventory_path = ENV.fetch('TEMPORAL_HISTORY_INVENTORY', File.join(source, 'inventory.json'))
  File.write(inventory_path, "#{JSON.pretty_generate(inventory)}\n")
  if history_only
    abort 'No history-enrolled tests available' if selected.empty?

    tests = selected.map { |id| Regexp.escape(id) }
    ARGV << "--name=/\\A(?:#{tests.join('|')})\\z/"
  end
end
