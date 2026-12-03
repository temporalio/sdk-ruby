# frozen_string_literal: true

require 'temporalio/api'
require 'temporalio/internal/external_storage_references'

module Temporalio
  module Internal
    module Client
      # The start-workflow action a schedule update started from. Members the updater leaves unchanged are sent back
      # from the payloads they were described from. A stored payload goes back as its reference, since encoding it again
      # would store another copy on every update. An inline payload is stored now in case it is over the threshold, for
      # example when the schedule was created before storage was configured.
      class DescribedScheduleAction
        attr_reader :raw_info

        def initialize(action, raw_info)
          @raw_info = raw_info
          # Data#with keeps the members it does not replace, and these copies catch a member changed in place.
          @members = %i[args memo headers].to_h do |name|
            value = action.public_send(name)
            [name, [value, value.dup]]
          end
          @texts = %i[static_summary static_details].to_h { |name| [name, action.public_send(name).dup] }
        end

        def unchanged?(name, value)
          described, copy = @members.fetch(name)
          return false unless value.equal?(described)

          case value
          when Array
            copy.is_a?(Array) && value.size == copy.size && value.each_with_index.all? { |v, i| v.equal?(copy[i]) }
          when Hash
            copy.is_a?(Hash) && value.size == copy.size && copy.all? { |k, v| value.key?(k) && value[k].equal?(v) }
          else
            true
          end
        end

        def unchanged_text?(name, value)
          !value.nil? && !value.empty? && value == @texts.fetch(name)
        end

        def input(data_converter)
          input = raw_info.input or return nil
          Api::Common::V1::Payloads.new(payloads: reuse(input.payloads.to_a, data_converter))
        end

        def memo(data_converter)
          memo = raw_info.memo or return nil
          Api::Common::V1::Memo.new(fields: reuse_fields(memo.fields, data_converter))
        end

        def header(data_converter)
          header = raw_info.header or return nil
          Api::Common::V1::Header.new(fields: reuse_fields(header.fields, data_converter))
        end

        def user_metadata_payload(name, data_converter)
          payload = raw_info.user_metadata&.public_send(name) or return nil
          reuse([payload], data_converter).first
        end

        private

        def reuse(payloads, data_converter)
          stored = data_converter._store_encoded(payloads.reject { |p| reference?(p) }).each
          payloads.map { |p| reference?(p) ? p : stored.next }
        end

        def reuse_fields(fields, data_converter)
          fields.keys.zip(reuse(fields.values, data_converter)).to_h
        end

        def reference?(payload)
          ExternalStorageReferences.reference?(payload) || ExternalStorageReferences.marked_reference?(payload)
        end
      end
    end
  end
end
