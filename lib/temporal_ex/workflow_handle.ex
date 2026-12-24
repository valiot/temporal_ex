defmodule TemporalEx.WorkflowHandle do
  @moduledoc """
  A handle to a running or completed workflow execution.

  Carries the client reference, workflow ID, run ID, and namespace so
  that callers never need to pass the client or IDs again after
  obtaining a handle from `TemporalEx.start_workflow/4` or
  `TemporalEx.get_workflow_handle/3`.

  ## Which run a handle means

  `TemporalEx.get_workflow_handle/3` without a run ID means whichever run of the
  workflow is current:

      handle = TemporalEx.get_workflow_handle(client, "my-workflow-123")

  With a run ID it means that run, and only `result/2` goes on from there. A handle
  that `TemporalEx.start_workflow/4` or `TemporalEx.signal_with_start/6` returns
  also knows which workflow its run belongs to. When that workflow goes on in a new
  run, because it continues as new, is retried, runs again on its cron schedule or
  is reset:

    * `cancel/2` and `terminate/2` reach the current run. While another workflow
      with the same ID is running, they answer `TemporalEx.Error.WorkflowNotFound`
      and leave it alone
    * `result/2` follows to the last run, but not across a reset
    * `signal/4`, `query/4`, `describe/2`, `get_history/2` and `delete/2` stay with
      the run in the handle. A signal answers `WorkflowNotFound` once it is over
    * `reset/2` starts from that run, and terminates whichever run has the ID, even
      one of another workflow

  What makes the difference is `first_execution_run_id`, the run ID of the
  workflow's first run: `cancel/2` and `terminate/2` go by it, and not by
  `run_id`, on any handle that has it. Temporal before 1.32 does not return it when
  the call joined a running workflow. Such a handle means one run.

  ## Timeouts

  Every function takes `:timeout`, the RPC timeout in ms (default: the client's
  `:call_timeout`). In `result/2` it bounds the whole wait instead.
  """

  alias Temporal.Api.Workflowservice.V1.{
    GetWorkflowExecutionHistoryRequest,
    GetWorkflowExecutionHistoryReverseRequest
  }

  alias TemporalEx.Client
  alias TemporalEx.Converter.{Common, Payload}
  alias TemporalEx.Deadline
  alias TemporalEx.Error

  @enforce_keys [:client, :workflow_id]
  defstruct [:client, :workflow_id, :run_id, :namespace, :first_execution_run_id]

  @type t :: %__MODULE__{
          client: GenServer.server(),
          workflow_id: String.t(),
          run_id: String.t() | nil,
          namespace: String.t() | nil,
          first_execution_run_id: String.t() | nil
        }

  # The handle for the answer to a start. Temporal before 1.32 does not return the
  # first run, but a run that the call started is the first one.
  @doc false
  def from_start(client, request, response) do
    first_execution_run_id =
      case response do
        %{first_execution_run_id: "", started: true, run_id: run_id} -> run_id
        %{first_execution_run_id: ""} -> nil
        %{first_execution_run_id: run_id} -> run_id
      end

    %__MODULE__{
      client: client,
      workflow_id: request.workflow_id,
      run_id: response.run_id,
      first_execution_run_id: first_execution_run_id,
      namespace: request.namespace
    }
  end

  @default_result_timeout 30_000

  # Since 1.29 Temporal answers a long poll this long before the poll's own timeout.
  @poll_answer_margin 1_000
  # Between two polls, in case a server answers them at once.
  @poll_pause 200

  @doc """
  Describes the workflow execution.

  Returns Temporal's `DescribeWorkflowExecutionResponse`: status, start time,
  close time, type, task queue, etc.
  """
  @spec describe(t(), keyword()) :: {:ok, struct()} | {:error, Error.t()}
  def describe(%__MODULE__{} = handle, opts \\ []) do
    request = %Temporal.Api.Workflowservice.V1.DescribeWorkflowExecutionRequest{
      namespace: resolve_namespace(handle),
      execution: Common.workflow_execution(handle.workflow_id, handle.run_id)
    }

    rpc(handle, :describe_workflow_execution, request, opts)
  end

  @doc """
  Sends a signal to the workflow execution.

  ## Options

    * `:identity` — Caller identity (default: the client's)
    * `:request_id` — Idempotency key (default: generated). Pass your own to
      make repeated calls to this function count as one signal
  """
  @spec signal(t(), String.t(), list(), keyword()) :: :ok | {:error, Error.t()}
  def signal(%__MODULE__{} = handle, signal_name, args \\ [], opts \\ []) do
    request = %Temporal.Api.Workflowservice.V1.SignalWorkflowExecutionRequest{
      namespace: resolve_namespace(handle),
      workflow_execution: Common.workflow_execution(handle.workflow_id, handle.run_id),
      signal_name: signal_name,
      input: if(args == [], do: nil, else: Payload.encode(args, resolve_converter(handle))),
      identity: Keyword.get(opts, :identity, ""),
      request_id: Keyword.get(opts, :request_id, "")
    }

    with {:ok, _response} <- rpc(handle, :signal_workflow_execution, request, opts), do: :ok
  end

  @doc """
  Queries the workflow execution.

  Returns the answer as a list of decoded payloads (a handler that returns `7`
  gives `{:ok, [7]}`), or `{:ok, nil}` when the handler returned none. A payload
  that the client's data converter cannot decode gives the converter's
  `{:error, reason}`.

  ## Options

    * `:reject_condition` — When to reject the query: `:not_open` or
      `:not_completed_cleanly`. A rejected query returns
      `TemporalEx.Error.QueryRejected`
  """
  @spec query(t(), String.t(), list(), keyword()) ::
          {:ok, [term()] | nil} | {:error, Error.t() | term()}
  def query(%__MODULE__{} = handle, query_type, args \\ [], opts \\ []) do
    converter = resolve_converter(handle)

    query_struct = %Temporal.Api.Query.V1.WorkflowQuery{
      query_type: query_type,
      query_args: if(args == [], do: nil, else: Payload.encode(args, converter))
    }

    request = %Temporal.Api.Workflowservice.V1.QueryWorkflowRequest{
      namespace: resolve_namespace(handle),
      execution: Common.workflow_execution(handle.workflow_id, handle.run_id),
      query: query_struct,
      query_reject_condition: query_reject_condition(Keyword.get(opts, :reject_condition))
    }

    case rpc(handle, :query_workflow, request, opts) do
      {:ok, %{query_rejected: %{status: status}}} ->
        {:error,
         %Error.QueryRejected{status: status, message: "query rejected: workflow is #{status}"}}

      {:ok, %{query_result: nil}} ->
        {:ok, nil}

      {:ok, %{query_result: payloads}} ->
        Payload.safe_decode(payloads, converter)

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Requests cancellation of the workflow execution.

  Answers `:ok` for a closed workflow too, where it has no effect. If its ID was
  given to another workflow that is running, a handle from
  `TemporalEx.start_workflow/4` or `TemporalEx.signal_with_start/6` gets
  `TemporalEx.Error.WorkflowNotFound`.

  ## Options

    * `:identity` — Caller identity (default: the client's)
    * `:request_id` — Idempotency key (default: generated)
  """
  @spec cancel(t(), keyword()) :: :ok | {:error, Error.t()}
  def cancel(%__MODULE__{} = handle, opts \\ []) do
    request = %Temporal.Api.Workflowservice.V1.RequestCancelWorkflowExecutionRequest{
      namespace: resolve_namespace(handle),
      workflow_execution: Common.workflow_execution(handle.workflow_id, handle.run_id),
      identity: Keyword.get(opts, :identity, ""),
      request_id: Keyword.get(opts, :request_id, ""),
      first_execution_run_id: handle.first_execution_run_id || ""
    }

    with {:ok, _response} <- rpc(handle, :request_cancel_workflow_execution, request, opts),
         do: :ok
  end

  @doc """
  Terminates the workflow execution.

  When the connection is lost before the reply, this returns an error although the
  workflow may have been terminated. It is not sent again, because Temporal could
  not tell the copy from a new request.

  ## Options

    * `:reason` — Human-readable termination reason
    * `:details` — Additional data to record with the termination
    * `:identity` — Caller identity (default: the client's)
  """
  @spec terminate(t(), keyword()) :: :ok | {:error, Error.t()}
  def terminate(%__MODULE__{} = handle, opts \\ []) do
    details = Keyword.get(opts, :details)

    details_payloads =
      if details, do: Payload.encode(List.wrap(details), resolve_converter(handle))

    request = %Temporal.Api.Workflowservice.V1.TerminateWorkflowExecutionRequest{
      namespace: resolve_namespace(handle),
      workflow_execution: Common.workflow_execution(handle.workflow_id, handle.run_id),
      reason: Keyword.get(opts, :reason, ""),
      details: details_payloads,
      identity: Keyword.get(opts, :identity, ""),
      first_execution_run_id: handle.first_execution_run_id || ""
    }

    with {:ok, _response} <- rpc(handle, :terminate_workflow_execution, request, opts), do: :ok
  end

  @doc """
  Deletes the workflow execution, its history included.

  A running workflow is terminated first. When the connection is lost before the
  reply, it may have been deleted although this returns an error.
  """
  @spec delete(t(), keyword()) :: :ok | {:error, Error.t()}
  def delete(%__MODULE__{} = handle, opts \\ []) do
    request = %Temporal.Api.Workflowservice.V1.DeleteWorkflowExecutionRequest{
      namespace: resolve_namespace(handle),
      workflow_execution: Common.workflow_execution(handle.workflow_id, handle.run_id)
    }

    with {:ok, _response} <- rpc(handle, :delete_workflow_execution, request, opts), do: :ok
  end

  @doc """
  Fetches one page of the workflow execution history.

  Returns `{:ok, %{history: history, next_page_token: token, archived: boolean}}`,
  where `history` is Temporal's `History` struct. A page can hold fewer events
  than `:page_size` asks for (the server stops at about 256 by default), so read
  on with `:next_page_token` until the token comes back as `""`.

  ## Options

    * `:reverse` — If `true`, returns events in reverse chronological order (default: `false`)
    * `:page_size` — Approximate number of events per page (default: 1000)
    * `:next_page_token` — Token for pagination

  The remaining options have no effect together with `:reverse`:

    * `:wait_new_event` — If `true`, long-polls for new events (default:
      `false`). Give it a `:timeout` longer than the wait you want
    * `:filter_type` — `:HISTORY_EVENT_FILTER_TYPE_ALL_EVENT` (default) or
      `:HISTORY_EVENT_FILTER_TYPE_CLOSE_EVENT`, which waits for the workflow to
      close even without `:wait_new_event`
    * `:skip_archival` — If `true`, does not look in the archive for a history
      past its retention (default: `false`)
  """
  @spec get_history(t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def get_history(%__MODULE__{} = handle, opts \\ []) do
    {rpc_name, request} =
      if Keyword.get(opts, :reverse, false),
        do: {:get_workflow_execution_history_reverse, reverse_history_request(handle, opts)},
        else: {:get_workflow_execution_history, history_request(handle, opts)}

    with {:ok, response} <- rpc(handle, rpc_name, request, opts) do
      {:ok,
       %{
         history: response.history,
         next_page_token: response.next_page_token,
         archived: Map.get(response, :archived, false)
       }}
    end
  end

  @doc """
  Waits for the workflow to close and returns its result.

  Returns `{:ok, results}` with the decoded payloads as a list: a workflow that
  returned `42` gives `{:ok, [42]}`. One that returned nothing gives `{:ok, []}`,
  or `{:ok, [nil]}` if its SDK sends an explicit null, as Python's does for
  `None`. Otherwise one of:

    * `{:error, {:workflow_failed, failure}}` — `failure` is Temporal's `Failure` struct
    * `{:error, :workflow_canceled}`, `{:error, :workflow_terminated}` or
      `{:error, :workflow_timed_out}`
    * `{:error, {:continued_as_new, run_id}}` — only with `follow_runs: false`
    * `{:error, :no_close_event}` — still running when `:timeout` ran out
    * `{:error, reason}` from the client's data converter, when it cannot decode
      the result
    * `{:error, error}` with a `t:TemporalEx.Error.t/0`

  ## Options

    * `:timeout` — How long to wait for the workflow to close, in milliseconds or
      `:infinity` (default: 30000). `0` looks without waiting. A Temporal before
      1.29 adds a second, and a server that does not answer adds two
    * `:follow_runs` — If `true`, goes on to the next run when this one
      continues as new, is retried, or runs again on its cron schedule
      (default: `true`)
  """
  @spec result(t(), keyword()) :: {:ok, [term()]} | {:error, Error.t() | term()}
  def result(%__MODULE__{} = handle, opts \\ []) do
    deadline = Deadline.new(Keyword.get(opts, :timeout) || @default_result_timeout)
    await_result(handle, deadline, Keyword.get(opts, :follow_runs, true))
  end

  @doc """
  Resets the workflow execution to a specific point.

  Returns the ID of the new run it creates. Whichever run has the workflow ID at
  that moment is terminated, even one of another workflow.

  `cancel/2` and `terminate/2` on a handle from `TemporalEx.start_workflow/4` or
  `TemporalEx.signal_with_start/6` then reach the new run. Everything else on the
  handle still means the old one, `result/2` included.

  ## Options

    * `:workflow_task_finish_event_id` — Event ID to reset to (required)
    * `:reason` — Reset reason
    * `:identity` — Caller identity (default: the client's)
    * `:request_id` — Idempotency key (default: generated)
    * `:reset_reapply_type` — How to reapply signals (default: `:RESET_REAPPLY_TYPE_SIGNAL`)
  """
  @spec reset(t(), keyword()) :: {:ok, String.t()} | {:error, Error.t()}
  def reset(%__MODULE__{} = handle, opts) do
    request = %Temporal.Api.Workflowservice.V1.ResetWorkflowExecutionRequest{
      namespace: resolve_namespace(handle),
      workflow_execution: Common.workflow_execution(handle.workflow_id, handle.run_id),
      reason: Keyword.get(opts, :reason, ""),
      workflow_task_finish_event_id: Keyword.fetch!(opts, :workflow_task_finish_event_id),
      identity: Keyword.get(opts, :identity, ""),
      request_id: Keyword.get(opts, :request_id, ""),
      reset_reapply_type: Keyword.get(opts, :reset_reapply_type, :RESET_REAPPLY_TYPE_SIGNAL)
    }

    with {:ok, response} <- rpc(handle, :reset_workflow_execution, request, opts),
         do: {:ok, response.run_id}
  end

  # ── Private ─────────────────────────────────────────────────────────

  defp resolve_namespace(handle) do
    handle.namespace || Client.namespace(handle.client)
  end

  defp resolve_converter(handle) do
    Client.data_converter(handle.client)
  end

  defp rpc(handle, rpc_name, request, opts) do
    rpc_opts = [namespace: request.namespace, timeout: Keyword.get(opts, :timeout)]

    with {:error, err} <- Client.rpc(handle.client, rpc_name, request, rpc_opts) do
      {:error,
       Error.from_rpc_error(err,
         context: :workflow,
         workflow_id: handle.workflow_id,
         run_id: handle.run_id,
         namespace: request.namespace
       )}
    end
  end

  defp query_reject_condition(nil), do: :QUERY_REJECT_CONDITION_UNSPECIFIED
  defp query_reject_condition(:not_open), do: :QUERY_REJECT_CONDITION_NOT_OPEN

  defp query_reject_condition(:not_completed_cleanly),
    do: :QUERY_REJECT_CONDITION_NOT_COMPLETED_CLEANLY

  defp query_reject_condition(value) when is_atom(value), do: value

  defp history_request(handle, opts) do
    %GetWorkflowExecutionHistoryRequest{
      namespace: resolve_namespace(handle),
      execution: Common.workflow_execution(handle.workflow_id, handle.run_id),
      maximum_page_size: Keyword.get(opts, :page_size, 1000),
      next_page_token: Keyword.get(opts, :next_page_token, ""),
      wait_new_event: Keyword.get(opts, :wait_new_event, false),
      history_event_filter_type:
        Keyword.get(opts, :filter_type, :HISTORY_EVENT_FILTER_TYPE_UNSPECIFIED),
      skip_archival: Keyword.get(opts, :skip_archival, false)
    }
  end

  defp reverse_history_request(handle, opts) do
    %GetWorkflowExecutionHistoryReverseRequest{
      namespace: resolve_namespace(handle),
      execution: Common.workflow_execution(handle.workflow_id, handle.run_id),
      maximum_page_size: Keyword.get(opts, :page_size, 1000),
      next_page_token: Keyword.get(opts, :next_page_token, "")
    }
  end

  # For a run that a retry or a cron schedule follows, Temporal reports "continued
  # as new" instead of the real close event, because this client does not send the
  # `supported-features: follows-next-run-id` header. A client that does has to
  # read `new_execution_run_id` from the other close events as well.
  defp await_result(handle, deadline, follow_runs?) do
    with {:ok, event} <- await_close_event(handle, deadline, "") do
      case event.attributes do
        {:workflow_execution_continued_as_new_event_attributes, attrs} when follow_runs? ->
          await_result(%{handle | run_id: attrs.new_execution_run_id}, deadline, follow_runs?)

        attributes ->
          close_event_result(attributes, handle)
      end
    end
  end

  # The server holds each poll for up to 20s, then answers without an event and
  # with a token to go on from.
  defp await_close_event(handle, deadline, page_token) do
    request =
      history_request(handle,
        page_size: 1,
        next_page_token: page_token,
        wait_new_event: true,
        filter_type: :HISTORY_EVENT_FILTER_TYPE_CLOSE_EVENT,
        skip_archival: true
      )

    case rpc(handle, :get_workflow_execution_history, request, timeout: poll_timeout(deadline)) do
      {:ok, %{history: %{events: [event | _]}}} ->
        {:ok, event}

      {:ok, response} ->
        poll_again(handle, deadline, response.next_page_token)

      # Temporal before 1.29 lets a poll run out of time without an answer. So does
      # a server that is gone, hence the question whether this one still answers.
      {:error, %Error.RPCError{code: :deadline_exceeded}} ->
        with {:ok, _description} <- describe(handle, timeout: @poll_answer_margin) do
          poll_again(handle, deadline, page_token)
        end

      {:error, _} = error ->
        error
    end
  end

  defp poll_again(handle, deadline, page_token) do
    if Deadline.remaining(deadline) == 0 do
      {:error, :no_close_event}
    else
      Process.sleep(poll_pause(deadline))
      await_close_event(handle, deadline, page_token)
    end
  end

  # With the margin added, the server answers when the caller's time is up.
  defp poll_timeout(:infinity), do: :infinity
  defp poll_timeout(deadline), do: Deadline.remaining(deadline) + @poll_answer_margin

  defp poll_pause(:infinity), do: @poll_pause
  defp poll_pause(deadline), do: min(Deadline.remaining(deadline), @poll_pause)

  defp close_event_result(attributes, handle) do
    case attributes do
      {:workflow_execution_completed_event_attributes, attrs} ->
        Payload.safe_decode(attrs.result, resolve_converter(handle))

      {:workflow_execution_failed_event_attributes, attrs} ->
        {:error, {:workflow_failed, attrs.failure}}

      {:workflow_execution_canceled_event_attributes, _attrs} ->
        {:error, :workflow_canceled}

      {:workflow_execution_terminated_event_attributes, _attrs} ->
        {:error, :workflow_terminated}

      {:workflow_execution_timed_out_event_attributes, _attrs} ->
        {:error, :workflow_timed_out}

      {:workflow_execution_continued_as_new_event_attributes, attrs} ->
        {:error, {:continued_as_new, attrs.new_execution_run_id}}

      _ ->
        {:error, :unknown_close_event}
    end
  end
end
