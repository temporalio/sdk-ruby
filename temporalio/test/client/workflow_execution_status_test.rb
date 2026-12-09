# frozen_string_literal: true

require 'temporalio/client/workflow_execution_status'
require 'test'

class WorkflowExecutionStatusTest < Test
  # Describe/list return the raw proto value, so a status without a constant here cannot be compared against.
  def test_every_proto_status_has_constant
    Temporalio::Api::Enums::V1::WorkflowExecutionStatus.constants(false).each do |name|
      value = Temporalio::Api::Enums::V1::WorkflowExecutionStatus.resolve(name)
      next if value.zero?

      const = name.to_s.delete_prefix('WORKFLOW_EXECUTION_STATUS_')
      assert Temporalio::Client::WorkflowExecutionStatus.const_defined?(const), "missing #{const}"
      assert_equal value, Temporalio::Client::WorkflowExecutionStatus.const_get(const)
    end
  end
end
