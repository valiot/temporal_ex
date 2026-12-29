defmodule TemporalEx.Test.Worker do
  @moduledoc false
  # A workflow worker reduced to its wire protocol: each function takes the next
  # task of a queue and answers it. With it a test can end a workflow in every way
  # Temporal knows, and return payloads as the SDKs of other languages do.
  #
  # Payloads are given as `{encoding, data}` pairs.

  alias Temporal.Api.Command.V1, as: Command
  alias Temporal.Api.Common.V1.{Payload, Payloads, WorkflowType}
  alias Temporal.Api.Failure.V1.Failure
  alias Temporal.Api.Taskqueue.V1.TaskQueue
  alias Temporal.Api.Workflowservice.V1, as: Service
  alias TemporalEx.Client

  @identity "test worker"

  def identity, do: @identity

  def complete(client, queue, payloads) do
    run_task(client, queue, [
      %Command.Command{
        command_type: :COMMAND_TYPE_COMPLETE_WORKFLOW_EXECUTION,
        attributes:
          {:complete_workflow_execution_command_attributes,
           %Command.CompleteWorkflowExecutionCommandAttributes{result: payloads(payloads)}}
      }
    ])
  end

  def fail(client, queue, message) do
    run_task(client, queue, [
      %Command.Command{
        command_type: :COMMAND_TYPE_FAIL_WORKFLOW_EXECUTION,
        attributes:
          {:fail_workflow_execution_command_attributes,
           %Command.FailWorkflowExecutionCommandAttributes{failure: %Failure{message: message}}}
      }
    ])
  end

  def cancel(client, queue) do
    run_task(client, queue, [
      %Command.Command{
        command_type: :COMMAND_TYPE_CANCEL_WORKFLOW_EXECUTION,
        attributes:
          {:cancel_workflow_execution_command_attributes,
           %Command.CancelWorkflowExecutionCommandAttributes{}}
      }
    ])
  end

  def continue_as_new(client, queue) do
    run_task(client, queue, [
      %Command.Command{
        command_type: :COMMAND_TYPE_CONTINUE_AS_NEW_WORKFLOW_EXECUTION,
        attributes:
          {:continue_as_new_workflow_execution_command_attributes,
           %Command.ContinueAsNewWorkflowExecutionCommandAttributes{
             workflow_type: %WorkflowType{name: "Wf"},
             task_queue: %TaskQueue{name: queue}
           }}
      }
    ])
  end

  # Answers the workflow task without ending the workflow.
  def keep_running(client, queue), do: run_task(client, queue, [])

  def answer_query(client, queue, {:ok, payloads}) do
    respond_to_query(client, queue,
      completed_type: :QUERY_RESULT_TYPE_ANSWERED,
      query_result: payloads(payloads)
    )
  end

  def answer_query(client, queue, {:error, message}) do
    respond_to_query(client, queue,
      completed_type: :QUERY_RESULT_TYPE_FAILED,
      error_message: message
    )
  end

  # Takes no task: only shows up as a poller of the queue.
  def poll(client, queue, timeout \\ 10_000) do
    request = %Service.PollWorkflowTaskQueueRequest{
      namespace: "default",
      task_queue: %TaskQueue{name: queue},
      identity: @identity
    }

    Client.rpc(client, :poll_workflow_task_queue, request, timeout: timeout)
  end

  defp run_task(client, queue, commands) do
    {:ok, %{task_token: token}} = poll(client, queue)
    if token == "", do: raise("no workflow task on #{queue}")

    request = %Service.RespondWorkflowTaskCompletedRequest{
      namespace: "default",
      task_token: token,
      identity: @identity,
      commands: commands
    }

    {:ok, _} = Client.rpc(client, :respond_workflow_task_completed, request)
    :ok
  end

  defp respond_to_query(client, queue, answer) do
    {:ok, %{task_token: token}} = poll(client, queue)
    if token == "", do: raise("no query on #{queue}")

    request =
      struct!(
        Service.RespondQueryTaskCompletedRequest,
        [namespace: "default", task_token: token] ++ answer
      )

    {:ok, _} = Client.rpc(client, :respond_query_task_completed, request)
    :ok
  end

  defp payloads(pairs) do
    %Payloads{
      payloads:
        for {encoding, data} <- pairs do
          %Payload{metadata: %{"encoding" => encoding}, data: data}
        end
    }
  end
end
