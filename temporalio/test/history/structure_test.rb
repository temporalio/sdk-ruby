# frozen_string_literal: true

require 'history/structure'
require 'test'

class HistoryStructureTest < Test
  def sample_history
    {
      'events' => [{
        'eventId' => '1', 'eventTime' => '2026-01-01T00:00:00Z', 'taskId' => '100',
        'workflowExecutionStartedEventAttributes' => {
          'workflowId' => 'one', 'originalExecutionRunId' => 'run-one',
          'workflowType' => { 'name' => 'Example' },
          'input' => { 'payloads' => [{ 'metadata' => { 'encoding' => Base64.strict_encode64('json/plain') },
                                        'data' => Base64.strict_encode64('123') }] }
        }
      }]
    }
  end

  def normalized(history)
    HistoryCorpus::Structure.new.normalize(history)
  end

  def test_structural_shape_preserves_sdk_controls_and_payload_formats
    original = sample_history
    changed = Marshal.load(Marshal.dump(original))
    changed['events'][0]['taskId'] = '500'
    changed['events'][0]['eventTime'] = '2026-02-01T00:00:00Z'
    start = changed['events'][0]['workflowExecutionStartedEventAttributes']
    start['workflowId'] = 'two'
    start['originalExecutionRunId'] = 'run-two'
    start['input']['payloads'][0]['data'] = Base64.strict_encode64('456')
    assert_equal normalized(original), normalized(changed)
    start['input']['payloads'][0]['metadata']['encoding'] = Base64.strict_encode64('binary/plain')
    refute_equal normalized(original), normalized(changed)

    a = { 'events' => [{
      'workflowTaskCompletedEventAttributes' => { 'sdkMetadata' => { 'coreUsedFlags' => [1, 2] } },
      'markerRecordedEventAttributes' => {
        'markerName' => 'core_local_activity',
        'details' => { 'data' => { 'payloads' => [{ 'data' => 'control-bytes' }] } }
      }
    }] }
    b = Marshal.load(Marshal.dump(a))
    b['events'][0]['workflowTaskCompletedEventAttributes']['sdkMetadata']['coreUsedFlags'] << 9
    refute_equal normalized(a), normalized(b)
    b = Marshal.load(Marshal.dump(a))
    b['events'][0]['markerRecordedEventAttributes']['details']['data']['payloads'][0]['data'] = 'other'
    refute_equal normalized(a), normalized(b)

    changed = sample_history
    changed['events'][0]['workflowExecutionStartedEventAttributes']['parentInitiatedEventId'] = '55'
    refute_equal normalized(original), normalized(changed)
  end

  def test_opaque_payloads_external_references_counts_and_durations_are_retained
    original = sample_history
    changed = Marshal.load(Marshal.dump(original))
    payloads = changed['events'][0]['workflowExecutionStartedEventAttributes']['input']['payloads']
    payloads << Marshal.load(Marshal.dump(payloads.first))
    refute_equal normalized(original), normalized(changed)

    %w[test/base64 future/unknown].each do |encoding|
      original = sample_history
      payload = original['events'][0]['workflowExecutionStartedEventAttributes']['input']['payloads'][0]
      payload['metadata']['encoding'] = Base64.strict_encode64(encoding)
      changed = Marshal.load(Marshal.dump(original))
      changed['events'][0]['workflowExecutionStartedEventAttributes']['input']['payloads'][0]['data'] = 'other'
      refute_equal normalized(original), normalized(changed)
    end

    original = sample_history
    payload = original['events'][0]['workflowExecutionStartedEventAttributes']['input']['payloads'][0]
    payload['metadata']['__temporal_external_storage_reference'] = 'dHJ1ZQ=='
    changed = Marshal.load(Marshal.dump(original))
    changed['events'][0]['workflowExecutionStartedEventAttributes']['input']['payloads'][0]['data'] = 'other-claim'
    refute_equal normalized(original), normalized(changed)

    original = { 'events' => [{ 'timerStartedEventAttributes' => { 'startToFireTimeout' => '1s' } }] }
    changed = { 'events' => [{ 'timerStartedEventAttributes' => { 'startToFireTimeout' => '2s' } }] }
    refute_equal normalized(original), normalized(changed)
  end
end
