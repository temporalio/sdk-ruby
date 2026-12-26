# frozen_string_literal: true

require_relative 'corpus'

module HistoryCorpus
  module Storage
    module DriverHook
      def initialize(...)
        super
        HistoryCorpus.active&.track_storage(self)
      end
    end

    def self.install!
      path = File.join(HistoryCorpus::ROOT, 'temporalio/test/in_memory_storage_driver.rb')
      return unless File.file?(path)

      require path
      InMemoryStorageDriver.prepend(DriverHook) unless InMemoryStorageDriver.ancestors.include?(DriverHook)
    end

    def self.snapshot(drivers)
      index = {}
      payloads = {}
      drivers.each do |driver|
        entry = index[driver.name] ||= { 'type' => driver.type, 'claims' => {} }
        raise "Conflicting storage driver type #{driver.name}" unless entry.fetch('type') == driver.type

        driver.stored.each do |key, bytes|
          checksum = HistoryCorpus.digest(bytes)
          claim = { 'file' => "payloads/#{checksum}.payload", 'sha256' => checksum }
          if entry.fetch('claims').key?(key) && entry.fetch('claims').fetch(key) != claim
            raise "Conflicting stored claim #{driver.name}/#{key}"
          end

          entry.fetch('claims')[key] = claim
          payloads[claim.fetch('file')] = bytes
        end
      end
      [index, payloads]
    end

    def self.validate!(manifest, directory)
      manifest.fetch('in_memory_storage', {}).each_value do |entry|
        entry.fetch('claims').each_value do |claim|
          path = claim.fetch('file')
          raise 'Invalid stored payload path' unless %r{\Apayloads/[0-9a-f]{64}\.payload\z}.match?(path)

          bytes = File.binread(File.join(directory, path))
          raise "Stored payload checksum mismatch: #{path}" unless HistoryCorpus.digest(bytes) == claim.fetch('sha256')
        end
      end
    end

    def self.restore!(replayer, manifest, directory)
      configuration = replayer.options.data_converter
      external = configuration.respond_to?(:external_storage) ? configuration.external_storage : nil
      recorded = manifest.fetch('in_memory_storage', {})
      raise 'Factory omitted recorded external storage drivers' if !recorded.empty? && !external
      return unless external

      unless defined?(InMemoryStorageDriver)
        require File.join(HistoryCorpus::ROOT,
                          'temporalio/test/in_memory_storage_driver.rb')
      end
      validate!(manifest, directory)
      recorded.each do |name, entry|
        driver = external.driver(name)
        unless driver.is_a?(InMemoryStorageDriver) && driver.type == entry.fetch('type')
          raise "Factory lacks original in-memory driver #{name}"
        end
      end
      external.drivers.each do |driver|
        raise 'Only original test in-memory storage drivers are replayable' unless driver.is_a?(InMemoryStorageDriver)

        stored = recorded.fetch(driver.name, { 'claims' => {} }).fetch('claims').transform_values do |claim|
          File.binread(File.join(directory, claim.fetch('file')))
        end
        # The original test driver has no restore API; use its own lock and original claim keys.
        driver.instance_variable_get(:@mutex).synchronize do
          driver.instance_variable_get(:@stored).replace(stored)
        end
      end
    end
  end
end
