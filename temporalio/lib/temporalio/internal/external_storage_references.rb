# frozen_string_literal: true

require 'temporalio/api'
require 'temporalio/api/sdk/v1/external_storage'
require 'temporalio/error'

module Temporalio
  module Internal
    # The on-the-wire form of a payload that has been offloaded to external storage.
    #
    # An offloaded payload is replaced by one whose data is the proto-JSON form of an
    # +ExternalStorageReference+. This shape is part of the wire contract and must not be changed unilaterally.
    #
    # @!visibility private
    module ExternalStorageReferences
      ENCODING = 'json/protobuf'
      MESSAGE_TYPE = 'temporal.api.sdk.v1.ExternalStorageReference'
      MARKER_KEY = '__temporal_external_storage_reference'
      # Prefix of every payload cache key.
      CACHE_KEY_PREFIX = 'v0/temporal/extstore/'

      class << self
        # @param payload [Api::Common::V1::Payload] Payload to check.
        # @return [Boolean] Whether the payload is a reference to externally stored data.
        def reference?(payload)
          payload.metadata['encoding'] == ENCODING && payload.metadata['messageType'] == MESSAGE_TYPE
        end

        # @param payload [Api::Common::V1::Payload] Payload to parse.
        # @return [Api::Sdk::V1::ExternalStorageReference, nil] Parsed reference, or nil if not a reference.
        # @raise [Error::ExternalStorageError] If the payload is a reference but cannot be read as one.
        def parse_reference(payload)
          return nil unless reference?(payload)

          # Another SDK may add fields to the reference before this one knows about them, and an unknown field must
          # not make an otherwise-valid payload unreadable.
          Api::Sdk::V1::ExternalStorageReference.decode_json(
            payload.data, ignore_unknown_fields: true
          )
        rescue Google::Protobuf::ParseError => e
          raise Error::ExternalStorageError,
                "Payload is marked as an external storage reference but could not be read as one: #{e.message}"
        end

        # @param payload [Api::Common::V1::Payload] Payload to check.
        # @return [Boolean] Whether the payload is marked as a reference that may have been encoded by a payload codec.
        def marked_reference?(payload)
          payload.metadata[MARKER_KEY] == 'true'
        end

        # Replace each marked reference with the plain reference it encodes, so it can be retrieved.
        #
        # @param payloads [Array<Api::Common::V1::Payload>] Payloads that may contain marked references. Not mutated.
        # @param payload_codec [Converters::PayloadCodec, nil] Codec that encoded the references. Without one, payloads
        #   are returned as is and the storage runner rejects a marked payload that is not a plain reference.
        # @return [Array<Api::Common::V1::Payload>] Payloads with every marked reference decoded.
        # @raise [Error::ExternalStorageReferenceDecodeError] If a marked reference does not decode to a reference.
        def decode_references(payloads, payload_codec:)
          return payloads unless payload_codec

          payloads.map do |payload|
            next payload unless marked_reference?(payload)

            # The payload is decoded as it appears in history, marker included, since that is what a codec server
            # receives too.
            reference = payload_codec.decode([payload]).first
            raise Error::ExternalStorageReferenceDecodeError unless reference && reference?(reference)

            if reference.external_payloads.empty?
              reference.external_payloads.push(*payload.external_payloads.map(&:dup))
            end
            reference
          end
        end

        # Replace each plain reference with one encoded by the codec and marked, so a reader knows to decode it before
        # reading it as a reference.
        #
        # @param payloads [Array<Api::Common::V1::Payload>] Payloads that may contain plain references. Not mutated.
        # @param payload_codec [Converters::PayloadCodec, nil] Codec to encode the references with. Without one, they
        #   are only marked.
        # @return [Array<Api::Common::V1::Payload>] Payloads with every plain reference encoded and marked.
        def encode_references(payloads, payload_codec:)
          payloads.map do |payload|
            next payload unless reference?(payload) && !marked_reference?(payload)

            encoded = payload
            if payload_codec
              # Each reference is encoded on its own, because a codec may return a different number of payloads than
              # it was given, and then the results could not be matched to the references.
              results = payload_codec.encode([payload])
              unless results.size == 1
                raise "Payload codec returned #{results.size} payloads for one external storage reference"
              end

              encoded = results.first
            end
            Api::Common::V1::Payload.new(
              metadata: encoded.metadata.to_h.merge(MARKER_KEY => 'true'.b),
              data: encoded.data,
              # The size describes the stored payload, and a codec need not keep it.
              external_payloads: payload.external_payloads.map(&:dup)
            )
          end
        end

        # @param driver_name [String] Name of the driver that stored the payload.
        # @param claim_data [Hash<String, String>] Driver data identifying the stored payload.
        # @param original_size_bytes [Integer] Encoded size of the payload that was offloaded.
        # @return [Api::Common::V1::Payload] Reference payload that replaces the offloaded payload on the wire.
        def create_reference_payload(driver_name:, claim_data:, original_size_bytes:)
          reference = Api::Sdk::V1::ExternalStorageReference.new(
            driver_name:, claim_data: claim_data.to_h
          )
          Api::Common::V1::Payload.new(
            metadata: { 'encoding' => ENCODING.b, 'messageType' => MESSAGE_TYPE.b },
            data: reference.to_json.b,
            # The original size is kept so the server and UI can report what the payload would have been without
            # having to fetch it from storage.
            external_payloads: [
              Api::Common::V1::Payload::ExternalPayloadDetails.new(size_bytes: original_size_bytes)
            ]
          )
        end

        # Build the payload cache key for a stored payload. Keys and values are converted to UTF-8 Strings, as they are
        # when written into a reference.
        #
        # @param namespace [String] Namespace of the client or worker that attached the cache.
        # @param driver_name [String] Name of the driver that stored the payload.
        # @param claim_data [Hash<String, String>] Driver data identifying the stored payload.
        # @return [String] Payload cache key.
        def cache_key(namespace:, driver_name:, claim_data:)
          utf8_claim_data = claim_data.to_h { |claim_key, value| [utf8(claim_key), utf8(value)] }
          key = "#{CACHE_KEY_PREFIX}#{length_prefixed(utf8(namespace))}#{length_prefixed(utf8(driver_name))}"
          utf8_claim_data.keys.sort.each do |claim_key|
            key << length_prefixed(claim_key) << length_prefixed(utf8_claim_data.fetch(claim_key))
          end
          key
        end

        private

        def utf8(value)
          value.to_s.encode(Encoding::UTF_8)
        end

        def length_prefixed(value)
          "#{value.bytesize}:#{value}"
        end
      end
    end
  end
end
