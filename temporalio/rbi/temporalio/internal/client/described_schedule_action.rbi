# typed: true

class Temporalio::Internal::Client::DescribedScheduleAction
  extend T::Sig

  sig { returns(Temporalio::Api::Workflow::V1::NewWorkflowExecutionInfo) }
  def raw_info; end

  sig do
    params(
      action: Temporalio::Client::Schedule::Action::StartWorkflow,
      raw_info: Temporalio::Api::Workflow::V1::NewWorkflowExecutionInfo
    ).void
  end
  def initialize(action, raw_info); end

  sig { params(name: Symbol, value: T.nilable(Object)).returns(T::Boolean) }
  def unchanged?(name, value); end

  sig { params(name: Symbol, value: T.nilable(String)).returns(T::Boolean) }
  def unchanged_text?(name, value); end

  sig do
    params(data_converter: Temporalio::Converters::DataConverter)
      .returns(T.nilable(Temporalio::Api::Common::V1::Payloads))
  end
  def input(data_converter); end

  sig do
    params(data_converter: Temporalio::Converters::DataConverter)
      .returns(T.nilable(Temporalio::Api::Common::V1::Memo))
  end
  def memo(data_converter); end

  sig do
    params(data_converter: Temporalio::Converters::DataConverter)
      .returns(T.nilable(Temporalio::Api::Common::V1::Header))
  end
  def header(data_converter); end

  sig do
    params(name: Symbol, data_converter: Temporalio::Converters::DataConverter)
      .returns(T.nilable(Temporalio::Api::Common::V1::Payload))
  end
  def user_metadata_payload(name, data_converter); end

  private

  sig do
    params(
      payloads: T::Array[Temporalio::Api::Common::V1::Payload],
      data_converter: Temporalio::Converters::DataConverter
    ).returns(T::Array[Temporalio::Api::Common::V1::Payload])
  end
  def reuse(payloads, data_converter); end

  sig do
    params(
      fields: Google::Protobuf::Map,
      data_converter: Temporalio::Converters::DataConverter
    ).returns(T::Hash[String, Temporalio::Api::Common::V1::Payload])
  end
  def reuse_fields(fields, data_converter); end

  sig { params(payload: Temporalio::Api::Common::V1::Payload).returns(T::Boolean) }
  def reference?(payload); end
end
