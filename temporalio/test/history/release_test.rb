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
  checkout = ARGV.delete('--checkout')
  ENV['TEMPORAL_HISTORY_REPOSITORY'] ||= File.expand_path('../../..', File.dirname(__FILE__))
  metadata_path = ENV.fetch('TEMPORAL_HISTORY_SOURCE_METADATA', File.join(source, 'source.json'))
  metadata = JSON.parse(File.read(metadata_path))
  expected_version = checkout ? metadata.fetch('sdk_version') : metadata.fetch('release').delete_prefix('v')
  abort 'Source release/version mismatch' unless expected_version == version
  ENV['TEMPORAL_HISTORY_SOURCE_REVISION'] = metadata.fetch('source_revision')
  ENV['TEMPORAL_HISTORY_SDK_REVISION'] = checkout ? nil : metadata.fetch('sdk_release_revision')
  ENV['TEMPORAL_HISTORY_SDK_CHECKOUT_REVISION'] = checkout ? metadata.fetch('source_revision') : nil
  gem 'temporalio', version unless checkout
  require 'temporalio/client'
  require 'temporalio/worker/workflow_replayer'
  if checkout
    sdk_root = File.join(source, 'temporalio')
  else
    spec = Gem.loaded_specs.fetch('temporalio')
    abort 'Release capture requires an installed gem specification' unless spec.is_a?(Gem::Specification)

    sdk_root = spec.full_gem_path
    ENV['TEMPORAL_HISTORY_SDK_PACKAGE_SHA256'] = Digest::SHA256.file(spec.cache_file).hexdigest
  end
  native = $LOADED_FEATURES.find { |path| path.match?(/temporalio_bridge\.(bundle|so)\z/) }
  abort 'Wrong SDK version loaded' unless version == Temporalio::VERSION
  abort 'Wrong native runtime loaded' unless native&.start_with?("#{sdk_root}/")
  abort 'Wrong Ruby SDK loaded' unless $LOADED_FEATURES.grep(%r{/temporalio/client.rb\z}).all? do |path|
    path.start_with?("#{sdk_root}/")
  end
  if (identity = ENV.fetch('TEMPORAL_HISTORY_RUNTIME_IDENTITY', nil))
    runtime = {
      'sdk_version' => Temporalio::VERSION, 'ruby' => RUBY_DESCRIPTION,
      'sdk_root' => sdk_root, 'native_sha256' => Digest::SHA256.file(native).hexdigest
    }
    File.write(identity, JSON.pretty_generate(runtime))
  end
  ENV['TEMPORAL_HISTORY_INVENTORY'] ||= File.join(source, 'inventory.json')
  require_relative 'selection'
  HistoryTests::Selection.install(source, history_only: !history_only.nil?)
end
