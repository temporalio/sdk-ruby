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

    attrs = Temporalio::SearchAttributes._from_proto(proto)
    assert_equal 'some text', attrs['my-text']
    assert_equal 'some-keyword', attrs['my-keyword']
    assert_equal 123, attrs['my-int']
    assert_in_delta 45.67, attrs['my-double']
    assert_equal true, attrs['my-bool']
    assert_equal Time.iso8601(time_str), attrs['my-time']
    assert_equal Time.iso8601(time_str), attrs['my-snake-time']
    assert_equal %w[a b], attrs['my-keyword-list']
    assert_equal ['only'], attrs['my-single-keyword-list']
    assert_equal [], attrs['my-empty-keyword-list']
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

    attrs = Temporalio::SearchAttributes._from_proto(proto)
    assert_equal 1, attrs.length
    assert_equal 'ok', attrs['valid-keyword']
    assert_nil attrs['multi-keyword']
    assert_nil attrs['empty-int']
    assert_nil attrs['multi-time']
  end
end
