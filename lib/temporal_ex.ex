defmodule TemporalEx do
  @moduledoc """
  Ergonomic Temporal client SDK for Elixir.

  Provides a high-level API for interacting with Temporal workflow services.
  Users work with plain Elixir terms — maps, keyword lists, strings — and never
  need to construct protobuf structs. Descriptions, histories and listings come
  back as Temporal's own protobuf structs.

  ## Quick Start

      # Start a client connection
      {:ok, client} = TemporalEx.connect(
        target: "localhost:7233",
        namespace: "default"
      )

      # Start a workflow
      {:ok, handle} = TemporalEx.start_workflow(client, "MyWorkflow", [%{key: "value"}],
        id: "my-workflow-123",
        task_queue: "my-task-queue"
      )

      # Interact with the workflow
      :ok = TemporalEx.WorkflowHandle.signal(handle, "my-signal", [%{data: 1}])
      {:ok, description} = TemporalEx.WorkflowHandle.describe(handle)
      {:ok, [result]} = TemporalEx.WorkflowHandle.result(handle)
  """

  alias Temporal.Api.Workflowservice.V1.{
    SignalWithStartWorkflowExecutionRequest,
    StartWorkflowExecutionRequest
  }

  alias TemporalEx.{Client, ScheduleHandle, WorkflowHandle}
  alias TemporalEx.Converter.{Common, Payload, Schedule}
  alias TemporalEx.Converter.TaskQueue, as: TaskQueueConverter
  alias TemporalEx.Error

  @doc """
  Starts a client process linked to the caller. It connects on the first RPC.

  To run it under your own supervisor, use `TemporalEx.Client` as a child.

  Takes the options of `TemporalEx.Client.start_link/1`.

  ## Examples

      {:ok, client} = TemporalEx.connect(target: "localhost:7233", namespace: "default")

      {:ok, client} = TemporalEx.connect(
        target: "my-ns.tmprl.cloud:7233",
        namespace: "my-ns",
        api_key: "my-api-key"
      )
  """
  @spec connect(keyword()) :: {:ok, pid()} | {:error, term()}
  def connect(opts \\ []) do
    Client.start_link(opts)
  end

  @doc """
  Starts a new workflow execution.

  ## Arguments

    * `client` — Client pid or registered name
    * `workflow_type` — Workflow type name string
    * `args` — List of arguments to pass to the workflow
    * `opts` — Keyword list of options

  ## Options (required)

    * `:id` — Unique workflow ID
    * `:task_queue` — Task queue to schedule the workflow on

  ## Options (optional)

    * `:execution_timeout` — Max total workflow execution time in seconds
    * `:run_timeout` — Max single run time in seconds
    * `:task_timeout` — Max workflow task processing time in seconds
    * `:retry_policy` — Keyword list or map with retry config
    * `:memo` — Map of memo fields
    * `:search_attributes` — Map of search attribute fields
    * `:start_delay` — Delay before starting the workflow in seconds
    * `:request_id` — Idempotency key (default: generated). Pass your own to make
      repeated calls to this function start one workflow
    * `:identity` — Caller identity (default: the client's)
    * `:id_reuse_policy` — What to do when a finished workflow has this ID:
      `:WORKFLOW_ID_REUSE_POLICY_ALLOW_DUPLICATE` (the server's default),
      `:WORKFLOW_ID_REUSE_POLICY_ALLOW_DUPLICATE_FAILED_ONLY` or
      `:WORKFLOW_ID_REUSE_POLICY_REJECT_DUPLICATE`
    * `:id_conflict_policy` — What to do when a running workflow has this ID:
      `:WORKFLOW_ID_CONFLICT_POLICY_FAIL` (the server's default),
      `:WORKFLOW_ID_CONFLICT_POLICY_USE_EXISTING` or
      `:WORKFLOW_ID_CONFLICT_POLICY_TERMINATE_EXISTING`
    * `:cron_schedule` — Cron schedule string
    * `:namespace` — Override the client's namespace
    * `:timeout` — RPC timeout in ms (default: the client's `:call_timeout`)

  Returns a handle to the run it started. See `TemporalEx.WorkflowHandle` for
  what that means once the workflow continues as new.

  ## Examples

      {:ok, handle} = TemporalEx.start_workflow(client, "ProcessOrder", [%{order_id: 123}],
        id: "order-123",
        task_queue: "orders"
      )
  """
  @spec start_workflow(GenServer.server(), String.t(), list(), keyword()) ::
          {:ok, WorkflowHandle.t()} | {:error, Error.t()}
  def start_workflow(client, workflow_type, args, opts) when is_list(opts) do
    fields = start_fields(client, workflow_type, args, opts)

    start(client, :start_workflow_execution, struct!(StartWorkflowExecutionRequest, fields), opts)
  end

  @doc """
  Returns a `WorkflowHandle` for an existing workflow execution.

  This does not make any RPC calls — it simply creates the handle struct.
  Without a `run_id` it means whichever run of the workflow is current.

  ## Examples

      handle = TemporalEx.get_workflow_handle(client, "my-workflow-123")
      {:ok, desc} = TemporalEx.WorkflowHandle.describe(handle)
  """
  @spec get_workflow_handle(GenServer.server(), String.t(), String.t() | nil) ::
          WorkflowHandle.t()
  def get_workflow_handle(client, workflow_id, run_id \\ nil) do
    %WorkflowHandle{
      client: client,
      workflow_id: workflow_id,
      run_id: run_id,
      namespace: Client.namespace(client)
    }
  end

  @doc """
  Starts a workflow with an initial signal atomically.

  If the workflow is already running, only the signal is delivered.

  ## Arguments

    * `client` — Client pid or registered name
    * `workflow_type` — Workflow type name string
    * `args` — List of workflow arguments
    * `signal_name` — Signal name to send
    * `signal_args` — List of signal arguments
    * `opts` — Same options as `start_workflow/4`. Temporal refuses
      `id_conflict_policy: :WORKFLOW_ID_CONFLICT_POLICY_FAIL` here
  """
  @spec signal_with_start(GenServer.server(), String.t(), list(), String.t(), list(), keyword()) ::
          {:ok, WorkflowHandle.t()} | {:error, Error.t()}
  def signal_with_start(client, workflow_type, args, signal_name, signal_args, opts)
      when is_list(opts) do
    signal_fields = [
      signal_name: signal_name,
      signal_input:
        if(signal_args == [],
          do: nil,
          else: Payload.encode(signal_args, Client.data_converter(client))
        )
    ]

    fields = signal_fields ++ start_fields(client, workflow_type, args, opts)

    start(
      client,
      :signal_with_start_workflow_execution,
      struct!(SignalWithStartWorkflowExecutionRequest, fields),
      opts
    )
  end

  # One list for both start requests, so that neither can miss an option.
  defp start_fields(client, workflow_type, args, opts) do
    converter = Client.data_converter(client)

    [
      namespace: namespace(client, opts),
      workflow_id: Keyword.fetch!(opts, :id),
      workflow_type: Common.workflow_type(workflow_type),
      task_queue: Common.task_queue(Keyword.fetch!(opts, :task_queue)),
      input: if(args == [], do: nil, else: Payload.encode(args, converter)),
      workflow_execution_timeout: Common.to_duration(Keyword.get(opts, :execution_timeout)),
      workflow_run_timeout: Common.to_duration(Keyword.get(opts, :run_timeout)),
      workflow_task_timeout: Common.to_duration(Keyword.get(opts, :task_timeout)),
      retry_policy: Common.to_retry_policy(Keyword.get(opts, :retry_policy)),
      memo: Common.to_memo(Keyword.get(opts, :memo), converter),
      search_attributes: Common.to_search_attributes(Keyword.get(opts, :search_attributes)),
      workflow_start_delay: Common.to_duration(Keyword.get(opts, :start_delay)),
      request_id: Keyword.get(opts, :request_id, ""),
      identity: Keyword.get(opts, :identity, ""),
      workflow_id_reuse_policy:
        Keyword.get(opts, :id_reuse_policy, :WORKFLOW_ID_REUSE_POLICY_UNSPECIFIED),
      workflow_id_conflict_policy:
        Keyword.get(opts, :id_conflict_policy, :WORKFLOW_ID_CONFLICT_POLICY_UNSPECIFIED),
      cron_schedule: Keyword.get(opts, :cron_schedule, "")
    ]
  end

  defp start(client, rpc_name, request, opts) do
    case Client.rpc(client, rpc_name, request, rpc_opts(request.namespace, opts)) do
      {:ok, response} ->
        handle = %WorkflowHandle{
          client: client,
          workflow_id: request.workflow_id,
          run_id: response.run_id,
          namespace: request.namespace
        }

        {:ok, handle}

      {:error, err} ->
        {:error,
         Error.from_rpc_error(err,
           context: :workflow,
           workflow_id: request.workflow_id,
           namespace: request.namespace
         )}
    end
  end

  @doc """
  Lists workflow executions matching a visibility query.

  Returns Temporal's `WorkflowExecutionInfo` structs and the token of the next
  page, `""` after the last one.

  ## Options

    * `:page_size` — Maximum number of results per page (default: 100)
    * `:next_page_token` — Token for pagination
    * `:namespace` — Override the client's namespace
    * `:timeout` — RPC timeout in ms (default: the client's `:call_timeout`)

  ## Examples

      {:ok, workflows, token} = TemporalEx.list_workflows(client, "WorkflowType = 'MyWorkflow'")
  """
  @spec list_workflows(GenServer.server(), String.t(), keyword()) ::
          {:ok, list(), binary()} | {:error, Error.t()}
  def list_workflows(client, query, opts \\ []) do
    namespace = namespace(client, opts)

    request = %Temporal.Api.Workflowservice.V1.ListWorkflowExecutionsRequest{
      namespace: namespace,
      page_size: Keyword.get(opts, :page_size, 100),
      next_page_token: Keyword.get(opts, :next_page_token, ""),
      query: query
    }

    case Client.rpc(client, :list_workflow_executions, request, rpc_opts(namespace, opts)) do
      {:ok, response} ->
        {:ok, response.executions, response.next_page_token}

      {:error, err} ->
        {:error, Error.from_rpc_error(err, context: :workflow, namespace: namespace)}
    end
  end

  @doc """
  Counts workflow executions matching a visibility query.

  ## Options

    * `:namespace` — Override the client's namespace
    * `:timeout` — RPC timeout in ms (default: the client's `:call_timeout`)

  ## Examples

      {:ok, count} = TemporalEx.count_workflows(client, "WorkflowType = 'MyWorkflow'")
  """
  @spec count_workflows(GenServer.server(), String.t(), keyword()) ::
          {:ok, integer()} | {:error, Error.t()}
  def count_workflows(client, query, opts \\ []) do
    namespace = namespace(client, opts)

    request = %Temporal.Api.Workflowservice.V1.CountWorkflowExecutionsRequest{
      namespace: namespace,
      query: query
    }

    case Client.rpc(client, :count_workflow_executions, request, rpc_opts(namespace, opts)) do
      {:ok, response} ->
        {:ok, response.count}

      {:error, err} ->
        {:error, Error.from_rpc_error(err, context: :workflow, namespace: namespace)}
    end
  end

  @doc """
  Returns system information from the Temporal server.

  ## Options

    * `:timeout` — RPC timeout in ms (default: the client's `:call_timeout`)

  ## Examples

      {:ok, info} = TemporalEx.get_system_info(client)
      {:ok, info} = TemporalEx.get_system_info(client, timeout: 1_000)
  """
  @spec get_system_info(GenServer.server(), keyword()) :: {:ok, struct()} | {:error, Error.t()}
  def get_system_info(client, opts \\ []) do
    request = %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}

    case Client.rpc(client, :get_system_info, request, Keyword.take(opts, [:timeout])) do
      {:ok, response} -> {:ok, response}
      {:error, err} -> {:error, Error.from_rpc_error(err)}
    end
  end

  @doc """
  Describes a task queue: who is polling it right now, and (by default) its
  backlog/throughput stats.

  A worker has separate pollers per task type, so a queue is described per
  type — `:workflow` (default), `:activity`, or `:nexus`. To see both
  sides of one queue name, call it once per type.

  Returns a plain map — see `TemporalEx.Converter.TaskQueue.from_describe_response/1`
  for the shape. An empty `pollers` list is the direct answer to "why is my
  work sitting Scheduled": nothing is listening on that queue/type.

  ## Options

    * `:type` — `:workflow` (default) | `:activity` | `:nexus`
    * `:report_stats` — include backlog/rate stats (default `true`)
    * `:namespace` — override the client's namespace
    * `:timeout` — RPC timeout in ms (default: the client's `:call_timeout`)

  ## Examples

      {:ok, %{pollers: pollers, stats: stats}} =
        TemporalEx.describe_task_queue(client, "warppipe-demo-ric")

      {:ok, %{pollers: activity_pollers}} =
        TemporalEx.describe_task_queue(client, "warppipe-demo-ric-cpu", type: :activity)
  """
  @spec describe_task_queue(GenServer.server(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def describe_task_queue(client, task_queue_name, opts \\ []) do
    namespace = namespace(client, opts)
    request = TaskQueueConverter.to_describe_request(namespace, task_queue_name, opts)

    case Client.rpc(client, :describe_task_queue, request, rpc_opts(namespace, opts)) do
      {:ok, response} ->
        {:ok, TaskQueueConverter.from_describe_response(response)}

      {:error, err} ->
        {:error, Error.from_rpc_error(err, namespace: namespace)}
    end
  end

  # ── Schedules ──────────────────────────────────────────────────────

  @doc """
  Creates a new Temporal Schedule.

  ## Arguments

    * `client` — Client pid or registered name
    * `schedule_id` — Unique schedule identifier
    * `opts` — Schedule configuration

  ## Options (required)

    * `:action` — What to run (keyword list):
      * `:workflow_type` — Workflow type name (required)
      * `:workflow_id` — Workflow ID (required)
      * `:task_queue` — Task queue name (required)
      * `:args` — List of workflow arguments
      * and the rest of `TemporalEx.Converter.Schedule.to_schedule_action/2`

  ## Options (optional)

    * `:spec` — When the schedule triggers (keyword list). Without it the
      schedule runs only when it is triggered:
      * `:intervals` — List of interval specs: `[[every: 60]]` (seconds) or `[[every: 60, offset: 10]]`
      * `:calendars` — List of calendar specs: `[[hour: "8", minute: "30"]]`
      * `:cron_expressions` — List of cron strings: `["0 */5 * * *"]`
      * `:timezone` — Timezone name: `"America/Chicago"`
      * `:jitter` — Max random jitter in seconds
      * `:start_time` / `:end_time` — `DateTime` bounds
      * and the rest of `TemporalEx.Converter.Schedule.to_schedule_spec/1`

    * `:policies` — Scheduling policies (keyword list):
      * `:overlap_policy` — `:skip`, `:buffer_one`, `:buffer_all`, `:cancel_other`, `:terminate_other`, `:allow_all`
      * `:catchup_window` — Seconds
      * `:pause_on_failure` — Boolean
      * `:keep_original_workflow_id` — Boolean, see
        `TemporalEx.Converter.Schedule.to_schedule_policies/1`

    * `:state` — Initial state:
      * `:paused` — Boolean
      * `:notes` — String
      * `:limited_actions` / `:remaining_actions` — Boolean and integer: stop
        after that many runs

    * `:memo` — Map of memo fields
    * `:search_attributes` — Map of search attributes
    * `:identity` — Caller identity (default: the client's)
    * `:request_id` — Idempotency key (default: generated)
    * `:namespace` — Override the client's namespace
    * `:timeout` — RPC timeout in ms (default: the client's `:call_timeout`)

  ## Examples

      {:ok, handle} = TemporalEx.create_schedule(client, "my-schedule",
        spec: [intervals: [[every: 60]]],
        action: [
          workflow_type: "MyWorkflow",
          workflow_id: "my-workflow",
          task_queue: "my-queue",
          args: [%{key: "value"}]
        ],
        policies: [overlap_policy: :skip]
      )
  """
  @spec create_schedule(GenServer.server(), String.t(), keyword()) ::
          {:ok, ScheduleHandle.t()} | {:error, Error.t()}
  def create_schedule(client, schedule_id, opts) when is_list(opts) do
    converter = Client.data_converter(client)
    namespace = namespace(client, opts)

    # Temporal accepts a schedule without an action, and it never runs anything.
    action =
      Keyword.get(opts, :action) || raise ArgumentError, "create_schedule/3 needs an :action"

    schedule_opts = [
      spec: Keyword.get(opts, :spec),
      action: action,
      policies: Keyword.get(opts, :policies),
      state: Keyword.get(opts, :state)
    ]

    request = %Temporal.Api.Workflowservice.V1.CreateScheduleRequest{
      namespace: namespace,
      schedule_id: schedule_id,
      schedule: Schedule.to_schedule(schedule_opts, converter),
      memo: Common.to_memo(Keyword.get(opts, :memo), converter),
      search_attributes: Common.to_search_attributes(Keyword.get(opts, :search_attributes)),
      identity: Keyword.get(opts, :identity, ""),
      request_id: Keyword.get(opts, :request_id, "")
    }

    case Client.rpc(client, :create_schedule, request, rpc_opts(namespace, opts)) do
      {:ok, _response} ->
        handle = %ScheduleHandle{
          client: client,
          schedule_id: schedule_id,
          namespace: namespace
        }

        {:ok, handle}

      {:error, err} ->
        {:error,
         Error.from_rpc_error(err,
           context: :schedule,
           schedule_id: schedule_id,
           namespace: namespace
         )}
    end
  end

  @doc """
  Returns a `ScheduleHandle` for an existing schedule.

  This does not make any RPC calls — it simply creates the handle struct.

  ## Examples

      handle = TemporalEx.get_schedule_handle(client, "my-schedule")
      {:ok, desc} = TemporalEx.ScheduleHandle.describe(handle)
  """
  @spec get_schedule_handle(GenServer.server(), String.t()) :: ScheduleHandle.t()
  def get_schedule_handle(client, schedule_id) do
    %ScheduleHandle{
      client: client,
      schedule_id: schedule_id,
      namespace: Client.namespace(client)
    }
  end

  @doc """
  Lists schedules matching an optional query.

  Returns Temporal's `ScheduleListEntry` structs and the token of the next page,
  `""` after the last one.

  ## Options

    * `:query` — Visibility query, e.g. `"TemporalSchedulePaused = true"`
      (default: all schedules)
    * `:page_size` — Maximum results per page (default: 100)
    * `:next_page_token` — Pagination token
    * `:namespace` — Override the client's namespace
    * `:timeout` — RPC timeout in ms (default: the client's `:call_timeout`)

  ## Examples

      {:ok, schedules, token} = TemporalEx.list_schedules(client)
  """
  @spec list_schedules(GenServer.server(), keyword()) ::
          {:ok, list(), binary()} | {:error, Error.t()}
  def list_schedules(client, opts \\ []) do
    namespace = namespace(client, opts)

    request = %Temporal.Api.Workflowservice.V1.ListSchedulesRequest{
      namespace: namespace,
      maximum_page_size: Keyword.get(opts, :page_size, 100),
      next_page_token: Keyword.get(opts, :next_page_token, ""),
      query: Keyword.get(opts, :query, "")
    }

    case Client.rpc(client, :list_schedules, request, rpc_opts(namespace, opts)) do
      {:ok, response} ->
        {:ok, response.schedules, response.next_page_token}

      {:error, err} ->
        {:error, Error.from_rpc_error(err, context: :schedule, namespace: namespace)}
    end
  end

  defp namespace(client, opts), do: Keyword.get(opts, :namespace) || Client.namespace(client)

  defp rpc_opts(namespace, opts) do
    [namespace: namespace] ++ Keyword.take(opts, [:timeout])
  end
end
