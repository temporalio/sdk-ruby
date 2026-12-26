# frozen_string_literal: true

require 'base64'
require 'google/protobuf/descriptor_pb'
require 'temporalio/api'

module HistoryCorpus
  # This is a publication comparison, never a transformation of replay inputs.
  class Structure
    APPLICATION_ENCODINGS = %w[
      binary/null binary/plain binary/protobuf json/plain json/protobuf
    ].freeze

    def initialize
      @identifiers = Hash.new { |hash, key| hash[key] = {} }
    end

    def normalize(history)
      walk(history, Temporalio::Api::History::V1::History.descriptor)
    end

    def identifier(kind, value)
      return value if value.to_s.empty?

      identifiers = @identifiers[kind]
      identifiers[value] ||= "<#{kind}-#{identifiers.size}>"
    end

    def payload(value)
      metadata = value.fetch('metadata', {})
      encoding = Base64.strict_decode64(metadata.fetch('encoding', ''))
      if value.key?('externalPayloads') || metadata.keys.any? { |key| key.downcase.include?('external') } ||
         !APPLICATION_ENCODINGS.include?(encoding)
        return value
      end

      value.merge('data' => '<application-payload>')
    rescue ArgumentError
      value
    end

    def walk(value, descriptor)
      return value.map { |item| walk(item, descriptor) } if value.is_a?(Array)
      return value unless value.is_a?(Hash) && descriptor
      return payload(value) if descriptor.name == 'temporal.api.common.v1.Payload'
      return value if descriptor.name == 'temporal.api.common.v1.Header'
      # Unknown marker formats may contain SDK sequencing, patch decisions or other control bytes.
      return value if descriptor.name.end_with?('.MarkerRecordedEventAttributes')

      fields = descriptor.to_a.to_h { |field| [field.json_name, field] }
      value.each_with_object({}) do |(key, item), result|
        field = fields[key]
        next if field && incidental?(descriptor.name, key)

        child = field&.type == :message ? field.subtype : nil
        result[key] = if child&.options&.map_entry
                        mapped = child.lookup('value')
                        mapped_descriptor = mapped.type == :message ? mapped.subtype : nil
                        item.transform_values { |entry| walk(entry, mapped_descriptor) }
                      else
                        walk(item, child)
                      end
        next unless field

        kind = identifier_kind(descriptor.name, key)
        result[key] = identifier(kind, item) if kind
        if key == 'workerVersion' && item.is_a?(Hash) && !item['useVersioning'] &&
           /\A[0-9a-f]{32}\z/.match?(item.fetch('buildId', ''))
          result[key] = result.fetch(key).merge('buildId' => '<automatic-unversioned-build>')
        end
      end
    end

    def incidental?(message, key)
      key == 'identity' ||
        (message.end_with?('.HistoryEvent') && %w[eventTime taskId].include?(key)) ||
        (message.end_with?('.WorkflowTaskStartedEventAttributes') && key == 'historySizeBytes') ||
        (message.end_with?('.WorkflowExecutionStartedEventAttributes') && key == 'firstWorkflowTaskBackoff') ||
        (message.end_with?('.WorkflowTaskCompletedMetadata') && key == 'sdkVersion') ||
        (message.end_with?('.ResetPointInfo') && %w[createTime expireTime].include?(key))
    end

    def identifier_kind(message, key)
      if key == 'workflowId'
        'workflow'
      elsif key == 'runId' || key.end_with?('RunId')
        'run'
      elsif key == 'namespace' || key == 'namespaceId' || key.end_with?('NamespaceId')
        'namespace'
      elsif key == 'requestId'
        'request'
      elsif message.end_with?('.TaskQueue') && key == 'name'
        'queue'
      end
    end
  end
end
