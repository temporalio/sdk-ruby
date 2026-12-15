# frozen_string_literal: true

require 'google/protobuf/well_known_types'
require 'securerandom'
require 'temporalio/activity'
require 'temporalio/api'
require 'temporalio/client/activity_execution'
require 'temporalio/client/activity_execution_count'
require 'temporalio/client/activity_handle'
require 'temporalio/client/activity_id_reference'
require 'temporalio/client/async_activity_handle'
require 'temporalio/client/connection'
require 'temporalio/client/interceptor'
require 'temporalio/client/schedule'
require 'temporalio/client/schedule_handle'
require 'temporalio/client/with_start_workflow_operation'
require 'temporalio/client/workflow_execution'
require 'temporalio/client/workflow_execution_count'
require 'temporalio/client/workflow_handle'
require 'temporalio/common_enums'
require 'temporalio/converters'
require 'temporalio/converters/storage_driver_activity_info'
require 'temporalio/converters/storage_driver_workflow_info'
require 'temporalio/error'
require 'temporalio/error/failure'
require 'temporalio/internal/proto_utils'
require 'temporalio/runtime'
require 'temporalio/search_attributes'
require 'temporalio/workflow/definition'

module Temporalio
  module Internal
    module Client
      class Implementation < Temporalio::Client::Interceptor::Outbound # rubocop:disable Metrics/ClassLength
        # Proto routing convention for standalone activity completion: `*_by_id` requests carry
        # `resource_id = "activity:<activity_id>"`. See the resource_id field comment on
        # `RecordActivityTaskHeartbeatByIdRequest` (and the analogous Completed/Failed/Canceled
        # requests) in `workflowservice/v1/request_response.proto`. Workflow-scheduled activities
        # leave resource_id empty.
        STANDALONE_ACTIVITY_RESOURCE_ID_PREFIX = 'activity:'

        # Returns the activity_id / workflow_id / run_id / resource_id fields for a `*_by_id`
        # async-completion request, depending on whether the reference is the standalone or
        # workflow-bound form. Splat into the request constructor's kwargs alongside the
        # request-specific fields.
        def self._activity_id_reference_request_fields(ref)
          if ref.standalone?
            {
              workflow_id: nil,
              run_id: ref.activity_run_id,
              activity_id: ref.activity_id,
              resource_id: "#{STANDALONE_ACTIVITY_RESOURCE_ID_PREFIX}#{ref.activity_id}"
            }
          else
            {
              workflow_id: ref.workflow_id,
              run_id: ref.run_id,
              activity_id: ref.activity_id,
              resource_id: nil
            }
          end
        end

        def self.with_default_rpc_options(user_rpc_options)
          # If the user did not provide an override_retry, we need to make sure
          # we use an option set that has it as "true"
          if user_rpc_options.nil?
            user_rpc_options = @always_retry_options ||= Temporalio::Client::RPCOptions.new(override_retry: true)
          elsif !user_rpc_options.is_a?(Temporalio::Client::RPCOptions)
            raise ArgumentError, 'rpc_options must be RPCOptions'
          elsif user_rpc_options.override_retry.nil?
            # Copy and set as true
            user_rpc_options = user_rpc_options.dup
            user_rpc_options.override_retry = true
          end
          user_rpc_options
        end

        def initialize(client)
          super(nil) # steep:ignore
          @client = client
        end

        def start_workflow(input)
          workflow_data_converter = _workflow_storage_data_converter(id: input.workflow_id, type: input.workflow)
          req = Api::WorkflowService::V1::StartWorkflowExecutionRequest.new(
            request_id: SecureRandom.uuid,
            namespace: @client.namespace,
            workflow_type: Api::Common::V1::WorkflowType.new(name: input.workflow),
            workflow_id: input.workflow_id,
            task_queue: Api::TaskQueue::V1::TaskQueue.new(name: input.task_queue.to_s),
            input: workflow_data_converter.to_payloads(input.args, hints: input.arg_hints),
            workflow_execution_timeout: ProtoUtils.seconds_to_duration(input.execution_timeout),
            workflow_run_timeout: ProtoUtils.seconds_to_duration(input.run_timeout),
            workflow_task_timeout: ProtoUtils.seconds_to_duration(input.task_timeout),
            identity: @client.connection.identity,
            workflow_id_reuse_policy: input.id_reuse_policy,
            workflow_id_conflict_policy: input.id_conflict_policy,
            retry_policy: input.retry_policy&._to_proto,
            cron_schedule: input.cron_schedule,
            memo: ProtoUtils.memo_to_proto(input.memo, workflow_data_converter),
            search_attributes: input.search_attributes&._to_proto,
            workflow_start_delay: ProtoUtils.seconds_to_duration(input.start_delay),
            request_eager_execution: input.request_eager_start,
            user_metadata: ProtoUtils.to_user_metadata(
              input.static_summary, input.static_details, workflow_data_converter
            ),
            header: ProtoUtils.headers_to_proto(input.headers, workflow_data_converter),
            priority: input.priority._to_proto,
            versioning_override: input.versioning_override&._to_proto
          )

          # Send request
          begin
            resp = @client.workflow_service.start_workflow_execution(
              req,
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          rescue Error::RPCError => e
            # Unpack and raise already started if that's the error, otherwise default raise
            if e.code == Error::RPCError::Code::ALREADY_EXISTS && e.grpc_status.details.first
              details = e.grpc_status.details.first.unpack(
                Api::ErrorDetails::V1::WorkflowExecutionAlreadyStartedFailure
              )
              if details
                raise Error::WorkflowAlreadyStartedError.new(
                  workflow_id: req.workflow_id,
                  workflow_type: req.workflow_type.name,
                  run_id: details.run_id
                )
              end
            end
            raise
          end

          # Return handle
          Temporalio::Client::WorkflowHandle.new(
            client: @client,
            id: input.workflow_id,
            run_id: nil,
            result_run_id: resp.run_id,
            first_execution_run_id: resp.run_id,
            result_hint: input.result_hint
          )
        end

        def start_update_with_start_workflow(input)
          raise ArgumentError, 'Start operation is required' unless input.start_workflow_operation

          if input.start_workflow_operation.options.id_conflict_policy == WorkflowIDConflictPolicy::UNSPECIFIED
            raise ArgumentError, 'ID conflict policy is required in start operation'
          end

          # Try to mark used before using
          input.start_workflow_operation._mark_used

          # Build request
          start_options = input.start_workflow_operation.options
          start_req = _start_workflow_request_from_with_start_options(
            Api::WorkflowService::V1::StartWorkflowExecutionRequest, start_options
          )
          workflow_data_converter = _workflow_storage_data_converter(id: start_options.id, type: start_options.workflow)
          req = Api::WorkflowService::V1::ExecuteMultiOperationRequest.new(
            namespace: @client.namespace,
            operations: [
              Api::WorkflowService::V1::ExecuteMultiOperationRequest::Operation.new(start_workflow: start_req),
              Api::WorkflowService::V1::ExecuteMultiOperationRequest::Operation.new(
                update_workflow: Api::WorkflowService::V1::UpdateWorkflowExecutionRequest.new(
                  namespace: @client.namespace,
                  workflow_execution: Api::Common::V1::WorkflowExecution.new(
                    workflow_id: start_options.id
                  ),
                  request: Api::Update::V1::Request.new(
                    meta: Api::Update::V1::Meta.new(
                      update_id: input.update_id,
                      identity: @client.connection.identity
                    ),
                    input: Api::Update::V1::Input.new(
                      name: input.update,
                      args: workflow_data_converter.to_payloads(input.args, hints: input.arg_hints),
                      header: Internal::ProtoUtils.headers_to_proto(input.headers, workflow_data_converter)
                    )
                  ),
                  wait_policy: Api::Update::V1::WaitPolicy.new(
                    lifecycle_stage: input.wait_for_stage
                  )
                )
              )
            ]
          )

          # Continually try to start until an exception occurs, the user-asked stage is reached, or the stage is
          # accepted. But we will set the workflow handle as soon as we can.
          # @type var update_resp: untyped
          update_resp = nil
          run_id = nil
          begin
            loop do
              resp = @client.workflow_service.execute_multi_operation(
                req, rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
              )
              run_id = resp.responses.first.start_workflow.run_id
              # Set workflow handle (no-op if already set)
              input.start_workflow_operation._set_workflow_handle(
                Temporalio::Client::WorkflowHandle.new(
                  client: @client,
                  id: start_options.id,
                  run_id: nil,
                  result_run_id: run_id,
                  first_execution_run_id: run_id,
                  result_hint: start_options.result_hint
                )
              )
              update_resp = resp.responses.last.update_workflow

              # We're only done if the response stage is at least accepted
              if update_resp && Api::Enums::V1::UpdateWorkflowExecutionLifecycleStage.resolve(update_resp.stage) >=
                                Temporalio::Client::WorkflowUpdateWaitStage::ACCEPTED
                break
              end
            end

            # If the user wants to wait until completed, we must poll until outcome if not already there
            if input.wait_for_stage == Temporalio::Client::WorkflowUpdateWaitStage::COMPLETED && !update_resp.outcome
              update_resp.outcome = @client._impl.poll_workflow_update(
                Temporalio::Client::Interceptor::PollWorkflowUpdateInput.new(
                  workflow_id: start_options.id,
                  run_id:,
                  update_id: input.update_id,
                  rpc_options: input.rpc_options
                )
              )
            end
          rescue Error => e
            # If this is a multi-operation failure, set exception to the first present, non-OK, non-aborted error
            if e.is_a?(Error::RPCError)
              multi_err = e.grpc_status.details&.first&.unpack(Api::ErrorDetails::V1::MultiOperationExecutionFailure)
              if multi_err
                non_aborted = multi_err.statuses.find do |s|
                  # Exists, not-ok, not-aborted
                  s && s.code != Error::RPCError::Code::OK &&
                    !s.details&.first&.is(Api::Failure::V1::MultiOperationExecutionAborted)
                end
                if non_aborted
                  e = Error::RPCError.new(
                    non_aborted.message,
                    code: non_aborted.code,
                    raw_grpc_status: Api::Common::V1::GrpcStatus.new(
                      code: non_aborted.code, message: non_aborted.message, details: non_aborted.details.to_a
                    )
                  )
                end
              end
            end
            if e.is_a?(Error::RPCError)
              # Deadline exceeded or cancel is a special error type
              if e.code == Error::RPCError::Code::DEADLINE_EXCEEDED || e.code == Error::RPCError::Code::CANCELED
                e = Error::WorkflowUpdateRPCTimeoutOrCanceledError.new
              elsif e.code == Error::RPCError::Code::ALREADY_EXISTS && e.grpc_status.details.first
                # Unpack and set already started if that's the error
                details = e.grpc_status.details.first.unpack(
                  Api::ErrorDetails::V1::WorkflowExecutionAlreadyStartedFailure
                )
                if details
                  e = Error::WorkflowAlreadyStartedError.new(
                    workflow_id: start_options.id,
                    workflow_type: start_req.workflow_type.name,
                    run_id: details.run_id
                  )
                end
              end
            end
            # Cancel is a special type
            e = Error::WorkflowUpdateRPCTimeoutOrCanceledError.new if e.is_a?(Error::CanceledError)
            # Before we raise here, we want to try to set the start operation exception (no-op if already set with a
            # handle)
            input.start_workflow_operation._set_workflow_handle(e)
            raise e
          end

          # Return handle
          Temporalio::Client::WorkflowUpdateHandle.new(
            client: @client,
            id: input.update_id,
            workflow_id: start_options.id,
            workflow_run_id: run_id,
            known_outcome: update_resp.outcome,
            result_hint: input.result_hint
          )
        end

        def signal_with_start_workflow(input)
          raise ArgumentError, 'Start operation is required' unless input.start_workflow_operation

          # Try to mark used before using
          input.start_workflow_operation._mark_used

          # Build req
          start_options = input.start_workflow_operation.options
          req = _start_workflow_request_from_with_start_options(
            Api::WorkflowService::V1::SignalWithStartWorkflowExecutionRequest, start_options
          )
          req.signal_name = input.signal
          workflow_data_converter = _workflow_storage_data_converter(id: start_options.id, type: start_options.workflow)
          req.signal_input = workflow_data_converter.to_payloads(input.args, hints: input.arg_hints)

          # Send request
          begin
            resp = @client.workflow_service.signal_with_start_workflow_execution(
              req,
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          rescue Error::RPCError => e
            # Unpack and raise already started if that's the error, otherwise default raise
            if e.code == Error::RPCError::Code::ALREADY_EXISTS && e.grpc_status.details.first
              details = e.grpc_status.details.first.unpack(
                Api::ErrorDetails::V1::WorkflowExecutionAlreadyStartedFailure
              )
              if details
                e = Error::WorkflowAlreadyStartedError.new(
                  workflow_id: req.workflow_id,
                  workflow_type: req.workflow_type.name,
                  run_id: details.run_id
                )
              end
            end
            # Before we raise here, we want to the start operation exception
            input.start_workflow_operation._set_workflow_handle(e)
            raise e
          end

          # Set handle and return handle
          handle = Temporalio::Client::WorkflowHandle.new(
            client: @client,
            id: start_options.id,
            run_id: nil,
            result_run_id: resp.run_id,
            first_execution_run_id: resp.run_id,
            result_hint: start_options.result_hint
          )
          input.start_workflow_operation._set_workflow_handle(handle)
          handle
        end

        def _start_workflow_request_from_with_start_options(klass, start_options)
          workflow_data_converter = _workflow_storage_data_converter(id: start_options.id, type: start_options.workflow)
          klass.new(
            request_id: SecureRandom.uuid,
            namespace: @client.namespace,
            workflow_type: Api::Common::V1::WorkflowType.new(name: start_options.workflow),
            workflow_id: start_options.id,
            task_queue: Api::TaskQueue::V1::TaskQueue.new(name: start_options.task_queue.to_s),
            input: workflow_data_converter.to_payloads(start_options.args, hints: start_options.arg_hints),
            workflow_execution_timeout: ProtoUtils.seconds_to_duration(start_options.execution_timeout),
            workflow_run_timeout: ProtoUtils.seconds_to_duration(start_options.run_timeout),
            workflow_task_timeout: ProtoUtils.seconds_to_duration(start_options.task_timeout),
            identity: @client.connection.identity,
            workflow_id_reuse_policy: start_options.id_reuse_policy,
            workflow_id_conflict_policy: start_options.id_conflict_policy,
            retry_policy: start_options.retry_policy&._to_proto,
            cron_schedule: start_options.cron_schedule,
            memo: ProtoUtils.memo_to_proto(start_options.memo, workflow_data_converter),
            search_attributes: start_options.search_attributes&._to_proto,
            workflow_start_delay: ProtoUtils.seconds_to_duration(start_options.start_delay),
            user_metadata: ProtoUtils.to_user_metadata(
              start_options.static_summary, start_options.static_details, workflow_data_converter
            ),
            header: ProtoUtils.headers_to_proto(start_options.headers, workflow_data_converter),
            priority: start_options.priority._to_proto
          )
        end

        def _storage_data_converter(target)
          @client.data_converter._with_storage_target(namespace: @client.namespace, target:)
        end

        def _workflow_storage_data_converter(id:, run_id: nil, type: nil)
          _storage_data_converter(
            Converters::StorageDriverWorkflowInfo.new(namespace: @client.namespace, id:, run_id:, type:)
          )
        end

        def _activity_storage_data_converter(id:, run_id: nil, type: nil)
          _storage_data_converter(
            Converters::StorageDriverActivityInfo.new(namespace: @client.namespace, id:, run_id:, type:)
          )
        end

        def _async_activity_storage_data_converter(ref)
          return _storage_data_converter(nil) unless ref.is_a?(Temporalio::Client::ActivityIDReference)
          return _activity_storage_data_converter(id: ref.activity_id, run_id: ref.activity_run_id) if ref.standalone?

          _workflow_storage_data_converter(id: ref.workflow_id, run_id: ref.run_id)
        end

        def _schedule_memo_storage_data_converter(action)
          return _storage_data_converter(nil) unless action.is_a?(Temporalio::Client::Schedule::Action::StartWorkflow)

          workflow_type = action.workflow #: String
          _workflow_storage_data_converter(id: action.id, type: workflow_type)
        end

        def list_workflow_page(input)
          req = Api::WorkflowService::V1::ListWorkflowExecutionsRequest.new(
            namespace: @client.namespace,
            query: input.query || '',
            next_page_token: input.next_page_token,
            page_size: input.page_size
          )
          resp = @client.workflow_service.list_workflow_executions(
            req,
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          executions = resp.executions.map do |raw_info|
            Temporalio::Client::WorkflowExecution.new(raw_info, @client.data_converter)
          end
          Temporalio::Client::ListWorkflowPage.new(
            executions: executions,
            next_page_token: resp.next_page_token
          )
        end

        def count_workflows(input)
          resp = @client.workflow_service.count_workflow_executions(
            Api::WorkflowService::V1::CountWorkflowExecutionsRequest.new(
              namespace: @client.namespace,
              query: input.query || ''
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          Temporalio::Client::WorkflowExecutionCount.new(
            resp.count,
            resp.groups.map do |group|
              Temporalio::Client::WorkflowExecutionCount::AggregationGroup.new(
                group.count,
                group.group_values.map { |payload| SearchAttributes._value_from_payload(payload) }
              )
            end
          )
        end

        def describe_workflow(input)
          resp = @client.workflow_service.describe_workflow_execution(
            Api::WorkflowService::V1::DescribeWorkflowExecutionRequest.new(
              namespace: @client.namespace,
              execution: Api::Common::V1::WorkflowExecution.new(
                workflow_id: input.workflow_id,
                run_id: input.run_id || ''
              )
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          Temporalio::Client::WorkflowExecution::Description.new(resp, @client.data_converter)
        end

        def fetch_workflow_history_events(input)
          Enumerator.new do |yielder|
            req = Api::WorkflowService::V1::GetWorkflowExecutionHistoryRequest.new(
              namespace: @client.namespace,
              execution: Api::Common::V1::WorkflowExecution.new(
                workflow_id: input.workflow_id,
                run_id: input.run_id || ''
              ),
              wait_new_event: input.wait_new_event,
              history_event_filter_type: input.event_filter_type,
              skip_archival: input.skip_archival
            )
            loop do
              resp = @client.workflow_service.get_workflow_execution_history(
                req,
                rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
              )
              resp.history&.events&.each { |event| yielder << event }
              break if resp.next_page_token.empty?

              req.next_page_token = resp.next_page_token
            end
          end
        end

        def signal_workflow(input)
          workflow_data_converter = _workflow_storage_data_converter(id: input.workflow_id, run_id: input.run_id)
          @client.workflow_service.signal_workflow_execution(
            Api::WorkflowService::V1::SignalWorkflowExecutionRequest.new(
              namespace: @client.namespace,
              workflow_execution: Api::Common::V1::WorkflowExecution.new(
                workflow_id: input.workflow_id,
                run_id: input.run_id || ''
              ),
              signal_name: input.signal,
              input: workflow_data_converter.to_payloads(input.args, hints: input.arg_hints),
              header: Internal::ProtoUtils.headers_to_proto(input.headers, workflow_data_converter),
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def query_workflow(input)
          workflow_data_converter = _workflow_storage_data_converter(id: input.workflow_id, run_id: input.run_id)
          begin
            resp = @client.workflow_service.query_workflow(
              Api::WorkflowService::V1::QueryWorkflowRequest.new(
                namespace: @client.namespace,
                execution: Api::Common::V1::WorkflowExecution.new(
                  workflow_id: input.workflow_id,
                  run_id: input.run_id || ''
                ),
                query: Api::Query::V1::WorkflowQuery.new(
                  query_type: input.query,
                  query_args: workflow_data_converter.to_payloads(input.args, hints: input.arg_hints),
                  header: Internal::ProtoUtils.headers_to_proto(input.headers, workflow_data_converter)
                ),
                query_reject_condition: input.reject_condition || 0
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          rescue Error::RPCError => e
            # If the status is INVALID_ARGUMENT, we can assume it's a query failed
            # error
            raise Error::WorkflowQueryFailedError, e.message if e.code == Error::RPCError::Code::INVALID_ARGUMENT

            raise
          end
          unless resp.query_rejected.nil?
            raise Error::WorkflowQueryRejectedError.new(status: ProtoUtils.enum_to_int(
              Api::Enums::V1::WorkflowExecutionStatus, resp.query_rejected.status
            ))
          end

          results = @client.data_converter.from_payloads(resp.query_result, hints: Array(input.result_hint))
          warn("Expected 0 or 1 query result, got #{results.size}") if results.size > 1
          results&.first
        end

        def start_workflow_update(input)
          if input.wait_for_stage == Temporalio::Client::WorkflowUpdateWaitStage::ADMITTED
            raise ArgumentError, 'ADMITTED wait stage not supported'
          end

          workflow_data_converter = _workflow_storage_data_converter(id: input.workflow_id, run_id: input.run_id)
          req = Api::WorkflowService::V1::UpdateWorkflowExecutionRequest.new(
            namespace: @client.namespace,
            workflow_execution: Api::Common::V1::WorkflowExecution.new(
              workflow_id: input.workflow_id,
              run_id: input.run_id || ''
            ),
            request: Api::Update::V1::Request.new(
              meta: Api::Update::V1::Meta.new(
                update_id: input.update_id,
                identity: @client.connection.identity
              ),
              input: Api::Update::V1::Input.new(
                name: input.update,
                args: workflow_data_converter.to_payloads(input.args, hints: input.arg_hints),
                header: Internal::ProtoUtils.headers_to_proto(input.headers, workflow_data_converter)
              )
            ),
            wait_policy: Api::Update::V1::WaitPolicy.new(
              lifecycle_stage: input.wait_for_stage
            )
          )

          # Repeatedly try to invoke start until the update reaches user-provided
          # wait stage or is at least ACCEPTED (as of the time of this writing,
          # the user cannot specify sooner than ACCEPTED)
          # @type var resp: untyped
          resp = nil
          expected_stage = ProtoUtils.enum_to_int(Api::Enums::V1::UpdateWorkflowExecutionLifecycleStage,
                                                  req.wait_policy.lifecycle_stage)
          accepted_stage = ProtoUtils.enum_to_int(Api::Enums::V1::UpdateWorkflowExecutionLifecycleStage,
                                                  Temporalio::Client::WorkflowUpdateWaitStage::ACCEPTED)
          loop do
            resp = @client.workflow_service.update_workflow_execution(
              req,
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )

            # We're only done if the response stage is after the requested stage
            # or the response stage is accepted
            actual_stage = ProtoUtils.enum_to_int(Api::Enums::V1::UpdateWorkflowExecutionLifecycleStage, resp.stage)
            break if actual_stage >= expected_stage || actual_stage >= accepted_stage
          rescue Error::RPCError => e
            # Deadline exceeded or cancel is a special error type
            if e.code == Error::RPCError::Code::DEADLINE_EXCEEDED || e.code == Error::RPCError::Code::CANCELED
              raise Error::WorkflowUpdateRPCTimeoutOrCanceledError
            end

            raise
          rescue Error::CanceledError
            raise Error::WorkflowUpdateRPCTimeoutOrCanceledError
          end

          # If the user wants to wait until completed, we must poll until outcome
          # if not already there
          if input.wait_for_stage == Temporalio::Client::WorkflowUpdateWaitStage::COMPLETED && !resp.outcome
            resp.outcome = @client._impl.poll_workflow_update(
              Temporalio::Client::Interceptor::PollWorkflowUpdateInput.new(
                workflow_id: input.workflow_id,
                run_id: input.run_id,
                update_id: input.update_id,
                rpc_options: input.rpc_options
              )
            )
          end

          Temporalio::Client::WorkflowUpdateHandle.new(
            client: @client,
            id: input.update_id,
            workflow_id: input.workflow_id,
            workflow_run_id: input.run_id,
            known_outcome: resp.outcome,
            result_hint: input.result_hint
          )
        end

        def poll_workflow_update(input)
          req = Api::WorkflowService::V1::PollWorkflowExecutionUpdateRequest.new(
            namespace: @client.namespace,
            update_ref: Api::Update::V1::UpdateRef.new(
              workflow_execution: Api::Common::V1::WorkflowExecution.new(
                workflow_id: input.workflow_id,
                run_id: input.run_id || ''
              ),
              update_id: input.update_id
            ),
            identity: @client.connection.identity,
            wait_policy: Api::Update::V1::WaitPolicy.new(
              lifecycle_stage: Temporalio::Client::WorkflowUpdateWaitStage::COMPLETED
            )
          )

          # Continue polling as long as we have no outcome
          loop do
            resp = @client.workflow_service.poll_workflow_execution_update(
              req,
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
            return resp.outcome if resp.outcome
          rescue Error::RPCError => e
            # Deadline exceeded or cancel is a special error type
            if e.code == Error::RPCError::Code::DEADLINE_EXCEEDED || e.code == Error::RPCError::Code::CANCELED
              raise Error::WorkflowUpdateRPCTimeoutOrCanceledError
            end

            raise
          end
        end

        def cancel_workflow(input)
          @client.workflow_service.request_cancel_workflow_execution(
            Api::WorkflowService::V1::RequestCancelWorkflowExecutionRequest.new(
              namespace: @client.namespace,
              workflow_execution: Api::Common::V1::WorkflowExecution.new(
                workflow_id: input.workflow_id,
                run_id: input.run_id || ''
              ),
              first_execution_run_id: input.first_execution_run_id,
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def terminate_workflow(input)
          workflow_data_converter = _workflow_storage_data_converter(id: input.workflow_id, run_id: input.run_id)
          @client.workflow_service.terminate_workflow_execution(
            Api::WorkflowService::V1::TerminateWorkflowExecutionRequest.new(
              namespace: @client.namespace,
              workflow_execution: Api::Common::V1::WorkflowExecution.new(
                workflow_id: input.workflow_id,
                run_id: input.run_id || ''
              ),
              reason: input.reason || '',
              first_execution_run_id: input.first_execution_run_id,
              details: workflow_data_converter.to_payloads(input.details),
              identity: @client.connection.identity
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def create_schedule(input)
          if input.schedule.state.limited_actions && input.schedule.state.remaining_actions.zero?
            raise 'Must set limited actions to false if there are no remaining actions set'
          end
          if !input.schedule.state.limited_actions && !input.schedule.state.remaining_actions.zero?
            raise 'Must set limited actions to true if there are remaining actions set'
          end

          @client.workflow_service.create_schedule(
            Api::WorkflowService::V1::CreateScheduleRequest.new(
              namespace: @client.namespace,
              schedule_id: input.id,
              schedule: input.schedule._to_proto(@client.data_converter, @client.namespace),
              initial_patch: if input.trigger_immediately || !input.backfills.empty?
                               Api::Schedule::V1::SchedulePatch.new(
                                 trigger_immediately: if input.trigger_immediately
                                                        Api::Schedule::V1::TriggerImmediatelyRequest.new(
                                                          overlap_policy: input.schedule.policy.overlap
                                                        )
                                                      end,
                                 backfill_request: input.backfills.map(&:_to_proto)
                               )
                             end,
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid,
              memo: ProtoUtils.memo_to_proto(input.memo, _schedule_memo_storage_data_converter(input.schedule.action)),
              search_attributes: input.search_attributes&._to_proto
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          Temporalio::Client::ScheduleHandle.new(client: @client, id: input.id)
        rescue Error::RPCError => e
          # Unpack and raise already started if that's the error, otherwise default raise
          details = if e.code == Error::RPCError::Code::ALREADY_EXISTS && e.grpc_status.details.first
                      e.grpc_status.details.first.unpack(Api::ErrorDetails::V1::WorkflowExecutionAlreadyStartedFailure)
                    end
          raise Error::ScheduleAlreadyRunningError if details

          raise
        end

        def list_schedules(input)
          Enumerator.new do |yielder|
            req = Api::WorkflowService::V1::ListSchedulesRequest.new(
              namespace: @client.namespace,
              query: input.query || ''
            )
            loop do
              resp = @client.workflow_service.list_schedules(
                req,
                rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
              )
              resp.schedules.each do |raw_entry|
                yielder << Temporalio::Client::Schedule::List::Description.new(
                  raw_entry:,
                  data_converter: @client.data_converter
                )
              end
              break if resp.next_page_token.empty?

              req.next_page_token = resp.next_page_token
            end
          end
        end

        def backfill_schedule(input)
          @client.workflow_service.patch_schedule(
            Api::WorkflowService::V1::PatchScheduleRequest.new(
              namespace: @client.namespace,
              schedule_id: input.id,
              patch: Api::Schedule::V1::SchedulePatch.new(
                backfill_request: input.backfills.map(&:_to_proto)
              ),
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def delete_schedule(input)
          @client.workflow_service.delete_schedule(
            Api::WorkflowService::V1::DeleteScheduleRequest.new(
              namespace: @client.namespace,
              schedule_id: input.id,
              identity: @client.connection.identity
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def describe_schedule(input)
          Temporalio::Client::Schedule::Description.new(
            id: input.id,
            raw_description: @client.workflow_service.describe_schedule(
              Api::WorkflowService::V1::DescribeScheduleRequest.new(
                namespace: @client.namespace,
                schedule_id: input.id
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            ),
            data_converter: @client.data_converter
          )
        end

        def pause_schedule(input)
          @client.workflow_service.patch_schedule(
            Api::WorkflowService::V1::PatchScheduleRequest.new(
              namespace: @client.namespace,
              schedule_id: input.id,
              patch: Api::Schedule::V1::SchedulePatch.new(pause: input.note),
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def trigger_schedule(input)
          @client.workflow_service.patch_schedule(
            Api::WorkflowService::V1::PatchScheduleRequest.new(
              namespace: @client.namespace,
              schedule_id: input.id,
              patch: Api::Schedule::V1::SchedulePatch.new(
                trigger_immediately: Api::Schedule::V1::TriggerImmediatelyRequest.new(
                  overlap_policy: input.overlap || 0
                )
              ),
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def unpause_schedule(input)
          @client.workflow_service.patch_schedule(
            Api::WorkflowService::V1::PatchScheduleRequest.new(
              namespace: @client.namespace,
              schedule_id: input.id,
              patch: Api::Schedule::V1::SchedulePatch.new(unpause: input.note),
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def update_schedule(input)
          # TODO(cretz): This is supposed to be a retry-conflict loop, but we do
          # not yet have a way to know update failure is due to conflict token
          # mismatch
          description = Temporalio::Client::Schedule::Description.new(
            id: input.id,
            raw_description: @client.workflow_service.describe_schedule(
              Api::WorkflowService::V1::DescribeScheduleRequest.new(
                namespace: @client.namespace,
                schedule_id: input.id
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            ),
            data_converter: @client.data_converter
          )
          # Captured before the updater runs, since it may change the described action in place.
          described_action = description.schedule.action._described(description.raw_description.schedule.action)
          update = input.updater.call(Temporalio::Client::Schedule::Update::Input.new(description:))
          # Do nothing if update is nil, fail if not an expected update
          return nil if update.nil?

          unless update.is_a?(Temporalio::Client::Schedule::Update)
            raise TypeError,
                  'Expected result of update block to be a Schedule::Update'
          end

          raw_schedule = update.schedule._to_proto(@client.data_converter, @client.namespace, described_action)
          # Preserve this field without exposing it until server support is established.
          raw_schedule.policies.keep_original_workflow_id =
            description.raw_description.schedule.policies.keep_original_workflow_id

          @client.workflow_service.update_schedule(
            Api::WorkflowService::V1::UpdateScheduleRequest.new(
              namespace: @client.namespace,
              schedule_id: input.id,
              schedule: raw_schedule,
              search_attributes: update.search_attributes&._to_proto,
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def heartbeat_async_activity(input)
          ref = input.task_token_or_id_reference
          async_activity_data_converter = _async_activity_storage_data_converter(ref)
          resp = if ref.is_a?(Temporalio::Client::ActivityIDReference)
                   @client.workflow_service.record_activity_task_heartbeat_by_id(
                     Api::WorkflowService::V1::RecordActivityTaskHeartbeatByIdRequest.new(
                       **Implementation._activity_id_reference_request_fields(ref),
                       namespace: @client.namespace,
                       identity: @client.connection.identity,
                       propagated_nexus_serialization_context: input.nexus_serialization_context,
                       details: async_activity_data_converter.to_payloads(input.details, hints: input.detail_hints)
                     ),
                     rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
                   )
                 else
                   @client.workflow_service.record_activity_task_heartbeat(
                     Api::WorkflowService::V1::RecordActivityTaskHeartbeatRequest.new(
                       task_token: ref,
                       namespace: @client.namespace,
                       identity: @client.connection.identity,
                       propagated_nexus_serialization_context: input.nexus_serialization_context,
                       details: async_activity_data_converter.to_payloads(input.details, hints: input.detail_hints)
                     ),
                     rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
                   )
                 end
          return unless resp.cancel_requested || resp.activity_paused || resp.activity_reset

          raise Error::AsyncActivityCanceledError, Activity::CancellationDetails.new(
            cancel_requested: resp.cancel_requested,
            paused: resp.activity_paused,
            reset: resp.activity_reset
          )
        end

        def complete_async_activity(input)
          ref = input.task_token_or_id_reference
          async_activity_data_converter = _async_activity_storage_data_converter(ref)
          if ref.is_a?(Temporalio::Client::ActivityIDReference)
            @client.workflow_service.respond_activity_task_completed_by_id(
              Api::WorkflowService::V1::RespondActivityTaskCompletedByIdRequest.new(
                **Implementation._activity_id_reference_request_fields(ref),
                namespace: @client.namespace,
                identity: @client.connection.identity,
                propagated_nexus_serialization_context: input.nexus_serialization_context,
                result: async_activity_data_converter.to_payloads([input.result], hints: Array(input.result_hint))
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          else
            @client.workflow_service.respond_activity_task_completed(
              Api::WorkflowService::V1::RespondActivityTaskCompletedRequest.new(
                task_token: ref,
                namespace: @client.namespace,
                identity: @client.connection.identity,
                propagated_nexus_serialization_context: input.nexus_serialization_context,
                result: async_activity_data_converter.to_payloads([input.result], hints: Array(input.result_hint))
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          end
          nil
        end

        def fail_async_activity(input)
          ref = input.task_token_or_id_reference
          async_activity_data_converter = _async_activity_storage_data_converter(ref)
          last_heartbeat_details = if input.last_heartbeat_details.empty?
                                     nil
                                   else
                                     async_activity_data_converter.to_payloads(
                                       input.last_heartbeat_details,
                                       hints: input.last_heartbeat_detail_hints
                                     )
                                   end
          if ref.is_a?(Temporalio::Client::ActivityIDReference)
            @client.workflow_service.respond_activity_task_failed_by_id(
              Api::WorkflowService::V1::RespondActivityTaskFailedByIdRequest.new(
                **Implementation._activity_id_reference_request_fields(ref),
                namespace: @client.namespace,
                identity: @client.connection.identity,
                propagated_nexus_serialization_context: input.nexus_serialization_context,
                failure: async_activity_data_converter.to_failure(input.error),
                last_heartbeat_details:
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          else
            @client.workflow_service.respond_activity_task_failed(
              Api::WorkflowService::V1::RespondActivityTaskFailedRequest.new(
                task_token: ref,
                namespace: @client.namespace,
                identity: @client.connection.identity,
                propagated_nexus_serialization_context: input.nexus_serialization_context,
                failure: async_activity_data_converter.to_failure(input.error),
                last_heartbeat_details:
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          end
          nil
        end

        def report_cancellation_async_activity(input)
          ref = input.task_token_or_id_reference
          async_activity_data_converter = _async_activity_storage_data_converter(ref)
          if ref.is_a?(Temporalio::Client::ActivityIDReference)
            @client.workflow_service.respond_activity_task_canceled_by_id(
              Api::WorkflowService::V1::RespondActivityTaskCanceledByIdRequest.new(
                **Implementation._activity_id_reference_request_fields(ref),
                namespace: @client.namespace,
                identity: @client.connection.identity,
                propagated_nexus_serialization_context: input.nexus_serialization_context,
                details: async_activity_data_converter.to_payloads(input.details, hints: input.detail_hints)
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          else
            @client.workflow_service.respond_activity_task_canceled(
              Api::WorkflowService::V1::RespondActivityTaskCanceledRequest.new(
                task_token: ref,
                namespace: @client.namespace,
                identity: @client.connection.identity,
                propagated_nexus_serialization_context: input.nexus_serialization_context,
                details: async_activity_data_converter.to_payloads(input.details, hints: input.detail_hints)
              ),
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          end
          nil
        end

        def start_activity(input)
          raise ArgumentError, 'activity_id is required' if input.activity_id.nil? || input.activity_id.empty?
          raise ArgumentError, 'task_queue is required' if input.task_queue.nil? || input.task_queue.to_s.empty?
          if input.schedule_to_close_timeout.nil? && input.start_to_close_timeout.nil?
            raise ArgumentError, 'either schedule_to_close_timeout or start_to_close_timeout is required'
          end
          raise ArgumentError, 'start_delay must be non-negative' if input.start_delay&.negative?

          activity_data_converter = _activity_storage_data_converter(id: input.activity_id, type: input.activity)
          req = Api::WorkflowService::V1::StartActivityExecutionRequest.new(
            namespace: @client.namespace,
            identity: @client.connection.identity,
            request_id: SecureRandom.uuid,
            activity_id: input.activity_id,
            activity_type: Api::Common::V1::ActivityType.new(name: input.activity),
            task_queue: Api::TaskQueue::V1::TaskQueue.new(name: input.task_queue.to_s),
            input: activity_data_converter.to_payloads(input.args, hints: input.arg_hints),
            schedule_to_close_timeout: ProtoUtils.seconds_to_duration(input.schedule_to_close_timeout),
            schedule_to_start_timeout: ProtoUtils.seconds_to_duration(input.schedule_to_start_timeout),
            start_to_close_timeout: ProtoUtils.seconds_to_duration(input.start_to_close_timeout),
            heartbeat_timeout: ProtoUtils.seconds_to_duration(input.heartbeat_timeout),
            id_reuse_policy: input.id_reuse_policy,
            id_conflict_policy: input.id_conflict_policy,
            retry_policy: input.retry_policy&._to_proto,
            search_attributes: input.search_attributes&._to_proto,
            user_metadata: ProtoUtils.to_user_metadata(
              input.summary, input.static_details, activity_data_converter
            ),
            header: ProtoUtils.headers_to_proto(input.headers, activity_data_converter),
            priority: input.priority._to_proto,
            start_delay: ProtoUtils.seconds_to_duration(input.start_delay)
          )

          begin
            resp = @client.workflow_service.start_activity_execution(
              req,
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
          rescue Error::RPCError => e
            if e.code == Error::RPCError::Code::ALREADY_EXISTS && e.grpc_status.details.first
              details = e.grpc_status.details.first.unpack(
                Api::ErrorDetails::V1::ActivityExecutionAlreadyStartedFailure
              )
              if details
                raise Error::ActivityAlreadyStartedError.new(
                  activity_id: input.activity_id,
                  activity_type: input.activity,
                  activity_run_id: details.run_id
                )
              end
            end
            raise
          end

          Temporalio::Client::ActivityHandle.new(
            client: @client,
            id: input.activity_id,
            run_id: resp.run_id,
            result_hint: input.result_hint
          )
        end

        def describe_activity(input)
          resp = @client.workflow_service.describe_activity_execution(
            Api::WorkflowService::V1::DescribeActivityExecutionRequest.new(
              namespace: @client.namespace,
              activity_id: input.activity_id,
              run_id: input.activity_run_id || '',
              include_input: input.include_input,
              include_outcome: input.include_outcome,
              include_heartbeat_details: input.include_heartbeat_details,
              include_last_failure: input.include_last_failure
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          Temporalio::Client::ActivityExecution::Description.new(resp, @client.data_converter)
        end

        def cancel_activity(input)
          @client.workflow_service.request_cancel_activity_execution(
            Api::WorkflowService::V1::RequestCancelActivityExecutionRequest.new(
              namespace: @client.namespace,
              activity_id: input.activity_id,
              run_id: input.activity_run_id || '',
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid,
              reason: input.reason
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def terminate_activity(input)
          @client.workflow_service.terminate_activity_execution(
            Api::WorkflowService::V1::TerminateActivityExecutionRequest.new(
              namespace: @client.namespace,
              activity_id: input.activity_id,
              run_id: input.activity_run_id || '',
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid,
              reason: input.reason
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def pause_activity(input)
          @client.workflow_service.pause_activity_execution(
            Api::WorkflowService::V1::PauseActivityExecutionRequest.new(
              namespace: @client.namespace,
              activity_id: input.activity_id,
              run_id: input.activity_run_id || '',
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid,
              reason: input.reason || ''
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def unpause_activity(input)
          @client.workflow_service.unpause_activity_execution(
            Api::WorkflowService::V1::UnpauseActivityExecutionRequest.new(
              namespace: @client.namespace,
              activity_id: input.activity_id,
              run_id: input.activity_run_id || '',
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid,
              reason: input.reason || '',
              jitter: ProtoUtils.seconds_to_duration(input.jitter)
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          nil
        end

        def update_activity_options(input)
          # The handle rejects a repeated option, but an interceptor could still add one.
          paths = input.update_mask&.paths || []
          dupe = paths.tally.find { |_, count| count > 1 }&.first
          raise ArgumentError, "More than one update given for option #{dupe}" if dupe

          resp = @client.workflow_service.update_activity_execution_options(
            Api::WorkflowService::V1::UpdateActivityExecutionOptionsRequest.new(
              namespace: @client.namespace,
              activity_id: input.activity_id,
              run_id: input.activity_run_id || '',
              identity: @client.connection.identity,
              request_id: SecureRandom.uuid,
              activity_options: input.activity_options,
              update_mask: input.update_mask,
              restore_original: input.restore_original
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          Temporalio::Client::ActivityExecutionOptions._from_proto(resp.activity_options)
        end

        def list_activities(input)
          Enumerator.new do |yielder|
            req = Api::WorkflowService::V1::ListActivityExecutionsRequest.new(
              namespace: @client.namespace,
              query: input.query || ''
            )
            loop do
              resp = @client.workflow_service.list_activity_executions(
                req,
                rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
              )
              resp.executions.each do |raw_info|
                yielder << Temporalio::Client::ActivityExecution.new(raw_info)
              end
              break if resp.next_page_token.empty?

              req.next_page_token = resp.next_page_token
            end
          end
        end

        def count_activities(input)
          resp = @client.workflow_service.count_activity_executions(
            Api::WorkflowService::V1::CountActivityExecutionsRequest.new(
              namespace: @client.namespace,
              query: input.query || ''
            ),
            rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
          )
          Temporalio::Client::ActivityExecutionCount.new(
            resp.count,
            resp.groups.map do |group|
              Temporalio::Client::ActivityExecutionCount::AggregationGroup.new(
                group.count,
                group.group_values.map { |payload| SearchAttributes._value_from_payload(payload) }
              )
            end
          )
        end

        # Long-polls PollActivityExecution until the activity reaches a terminal state. Returns the
        # ActivityExecutionOutcome. The server's long-poll deadline may expire before the activity
        # completes; in that case PollActivityExecutionResponse comes back with an unpopulated
        # `outcome` field and the call must be reissued.
        def fetch_activity_outcome(input)
          req = Api::WorkflowService::V1::PollActivityExecutionRequest.new(
            namespace: @client.namespace,
            activity_id: input.activity_id,
            run_id: input.activity_run_id || ''
          )
          loop do
            resp = @client.workflow_service.poll_activity_execution(
              req,
              rpc_options: Implementation.with_default_rpc_options(input.rpc_options)
            )
            return resp.outcome if resp.outcome
          end
        end
      end
    end
  end
end
