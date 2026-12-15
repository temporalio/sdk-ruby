# frozen_string_literal: true

require 'minitest/autorun'
require 'temporalio/client'

class NexusAsyncActivityContextTest < Minitest::Test
  Connection = Data.define(:identity)

  class Client
    attr_reader :_impl, :requests

    def initialize
      @requests = []
      @_impl = Temporalio::Internal::Client::Implementation.new(self)
    end

    def namespace = 'handler-ns'
    def data_converter = Temporalio::Converters::DataConverter.default
    def connection = Connection.new('test-worker')
    def workflow_service = self

    def method_missing(method, request, rpc_options:)
      return super unless respond_to_missing?(method, false)

      @requests << [method, request]
      return unless method.to_s.include?('heartbeat')

      Struct.new(:cancel_requested, :activity_paused, :activity_reset).new(false, false, false)
    end

    def respond_to_missing?(method, include_private = false)
      rpc = method.to_s.delete_suffix('_by_id')
      %w[record_activity_task_heartbeat respond_activity_task_completed respond_activity_task_failed
         respond_activity_task_canceled].include?(rpc) || super
    end
  end

  def test_context_is_sent_on_all_reports_with_token_or_id
    client = Client.new
    ref = Temporalio::Client::ActivityIDReference.for_standalone(activity_id: 'activity')
    [[{ task_token: 'token', id_reference: nil }, ''],
     [{ task_token: nil, id_reference: ref }, '_by_id']].each do |id, suffix|
      handle = Temporalio::Client::AsyncActivityHandle.new(client:, **id)
      handle.complete('legacy')
      assert_nil client.requests.pop.last.propagated_nexus_serialization_context
      scoped = handle.with_nexus_serialization_context(endpoint: 'reports-e', service: 'reports', operation: 'export')
      scoped.heartbeat('progress')
      scoped.complete('report URL')
      scoped.fail(RuntimeError.new('failed'), last_heartbeat_details: ['progress'])
      scoped.report_cancellation('stopped')
      expected = %w[record_activity_task_heartbeat respond_activity_task_completed respond_activity_task_failed
                    respond_activity_task_canceled].map { |method| (method + suffix).to_sym }
      assert_equal expected, client.requests.map(&:first)
      client.requests.map(&:last).each do |request|
        context = request.propagated_nexus_serialization_context
        assert_equal %w[reports-e reports export], [context.endpoint, context.service, context.operation]
      end
      client.requests.clear
    end
  end
end
