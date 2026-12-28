# frozen_string_literal: true

require 'temporalio/api'
require 'temporalio/converters/payload_converter'
require 'temporalio/search_attributes'
require 'test'

class SearchAttributesTest < Test
  def build_payload(value, type_name)
    payload = Temporalio::Converters::PayloadConverter.default.to_payload(value)
    payload.metadata['type'] = type_name
    payload
  end

  def test_from_proto_unwraps_single_element_lists
    time_str = '2024-01-02T03:04:05Z'
    proto = Temporalio::Api::Common::V1::SearchAttributes.new(
      indexed_fields: {
        'my-text' => build_payload(['some text'], 'Text'),
        'my-keyword' => build_payload(['some-keyword'], 'Keyword'),
        'my-int' => build_payload([123], 'Int'),
        'my-double' => build_payload([45.67], 'Double'),
        'my-bool' => build_payload([true], 'Bool'),
        'my-time' => build_payload([time_str], 'DateTime'),
        'my-snake-time' => build_payload([time_str], 'INDEXED_VALUE_TYPE_DATETIME'),
        'my-keyword-list' => build_payload(%w[a b], 'KeywordList'),
        'my-single-keyword-list' => build_payload(['only'], 'KeywordList'),
        'my-empty-keyword-list' => build_payload([], 'KeywordList')
      }
    )

    attrs = Temporalio::SearchAttributes._from_proto(proto) || raise
    key = Temporalio::SearchAttributes::Key
    type = Temporalio::SearchAttributes::IndexedValueType
    assert_equal 'some text', attrs[key.new('my-text', type::TEXT)]
    assert_equal 'some-keyword', attrs[key.new('my-keyword', type::KEYWORD)]
    assert_equal 123, attrs[key.new('my-int', type::INTEGER)]
    assert_in_delta 45.67, attrs[key.new('my-double', type::FLOAT)]
    assert_equal true, attrs[key.new('my-bool', type::BOOLEAN)]
    assert_equal Time.iso8601(time_str), attrs[key.new('my-time', type::TIME)]
    assert_equal Time.iso8601(time_str), attrs[key.new('my-snake-time', type::TIME)]
    assert_equal %w[a b], attrs[key.new('my-keyword-list', type::KEYWORD_LIST)]
    assert_equal ['only'], attrs[key.new('my-single-keyword-list', type::KEYWORD_LIST)]
    assert_equal [], attrs[key.new('my-empty-keyword-list', type::KEYWORD_LIST)]
  end

  def test_from_proto_ignores_empty_and_multi_element_lists_for_non_keyword_list
    proto = Temporalio::Api::Common::V1::SearchAttributes.new(
      indexed_fields: {
        'valid-keyword' => build_payload('ok', 'Keyword'),
        'multi-keyword' => build_payload(%w[a b], 'Keyword'),
        'empty-int' => build_payload([], 'Int'),
        'multi-time' => build_payload(%w[2024-01-02T03:04:05Z 2024-01-03T03:04:05Z], 'DateTime')
      }
    )

    attrs = Temporalio::SearchAttributes._from_proto(proto) || raise
    key = Temporalio::SearchAttributes::Key
    type = Temporalio::SearchAttributes::IndexedValueType
    assert_equal 1, attrs.length
    assert_equal 'ok', attrs[key.new('valid-keyword', type::KEYWORD)]
    assert_nil attrs[key.new('multi-keyword', type::KEYWORD)]
    assert_nil attrs[key.new('empty-int', type::INTEGER)]
    assert_nil attrs[key.new('multi-time', type::TIME)]
  end
end
