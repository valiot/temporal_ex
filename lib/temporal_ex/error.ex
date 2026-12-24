defmodule TemporalEx.Error do
  @moduledoc """
  Structured error types for Temporal RPC failures.

  Parses gRPC error responses into specific error structs so callers
  can pattern-match on the failure type. They are returned in
  `{:error, struct}` tuples, never raised.

  Classification strategy (in order):

  1. **Typed error details** — Temporal emits structured failure messages
     (e.g. `WorkflowExecutionAlreadyStartedFailure`, `NamespaceNotFoundFailure`)
     in the gRPC error's `details` list. When present, they give an
     unambiguous answer.

  2. **Caller-supplied `:context`** — each TemporalEx call site knows whether
     it just invoked a workflow or schedule RPC, so it passes
     `context: :workflow` or `context: :schedule`. This disambiguates status
     codes (`ALREADY_EXISTS`, `NOT_FOUND`) that aren't covered by a typed
     detail.

  3. **Generic `RPCError`** — when neither signal is available, the error
     is returned as a generic `RPCError` rather than guessing based on the
     free-form message text (which can embed user-controlled values).
  """

  alias Temporal.Api.Errordetails.V1.{
    NamespaceNotFoundFailure,
    QueryFailedFailure,
    WorkflowExecutionAlreadyStartedFailure
  }

  @type context :: :workflow | :schedule | nil

  @type t ::
          %__MODULE__.WorkflowAlreadyStarted{}
          | %__MODULE__.WorkflowNotFound{}
          | %__MODULE__.ScheduleAlreadyExists{}
          | %__MODULE__.ScheduleNotFound{}
          | %__MODULE__.NamespaceNotFound{}
          | %__MODULE__.QueryFailed{}
          | %__MODULE__.QueryRejected{}
          | %__MODULE__.RPCError{}

  defmodule WorkflowAlreadyStarted do
    @moduledoc """
    A workflow with this ID is already running, or has finished and the
    `:id_reuse_policy` does not allow another. `run_id` is the run in the way.
    """
    defstruct [:workflow_id, :run_id, :message]

    @type t :: %__MODULE__{
            workflow_id: String.t() | nil,
            run_id: String.t() | nil,
            message: String.t()
          }
  end

  defmodule WorkflowNotFound do
    @moduledoc """
    The workflow execution does not exist, or it is closed and the operation
    (a signal, a termination) needs it open.
    """
    defstruct [:workflow_id, :run_id, :message]

    @type t :: %__MODULE__{
            workflow_id: String.t() | nil,
            run_id: String.t() | nil,
            message: String.t()
          }
  end

  defmodule ScheduleAlreadyExists do
    @moduledoc """
    A schedule with this ID already exists.

    Temporal reports a duplicate schedule with the typed detail of a duplicate
    workflow, so `TemporalEx.create_schedule/3` answers `WorkflowAlreadyStarted`
    for it. This one appears only when an intermediary drops the error details.
    Match both.
    """
    defstruct [:schedule_id, :message]
    @type t :: %__MODULE__{schedule_id: String.t() | nil, message: String.t()}
  end

  defmodule ScheduleNotFound do
    @moduledoc "The schedule does not exist."
    defstruct [:schedule_id, :message]
    @type t :: %__MODULE__{schedule_id: String.t() | nil, message: String.t()}
  end

  defmodule NamespaceNotFound do
    @moduledoc "The namespace does not exist."
    defstruct [:namespace, :message]
    @type t :: %__MODULE__{namespace: String.t() | nil, message: String.t()}
  end

  defmodule QueryFailed do
    @moduledoc "The workflow's query handler failed, or it has none for this query type."
    defstruct [:message]
    @type t :: %__MODULE__{message: String.t()}
  end

  defmodule QueryRejected do
    @moduledoc """
    The query's `:reject_condition` applied. `status` is the workflow's, e.g.
    `:WORKFLOW_EXECUTION_STATUS_COMPLETED`.
    """
    defstruct [:status, :message]
    @type t :: %__MODULE__{status: atom(), message: String.t()}
  end

  defmodule RPCError do
    @moduledoc """
    Any other gRPC error, or a failure to connect (`code: :unknown`).

    `code` is an atom for `:invalid_argument`, `:deadline_exceeded`,
    `:not_found`, `:already_exists`, `:permission_denied`,
    `:failed_precondition`, `:unavailable` and `:unauthenticated`, and the
    integer gRPC status for the rest (e.g. `8`, RESOURCE_EXHAUSTED).

    `details` is the list of `Google.Protobuf.Any` the server sent, or `nil`.
    """
    defstruct [:code, :message, :details]
    @type t :: %__MODULE__{code: atom() | integer(), message: String.t(), details: term()}
  end

  @codes %{
    3 => :invalid_argument,
    4 => :deadline_exceeded,
    5 => :not_found,
    6 => :already_exists,
    7 => :permission_denied,
    9 => :failed_precondition,
    14 => :unavailable,
    16 => :unauthenticated
  }

  @doc """
  Converts the error of `TemporalEx.Client.rpc/4` into a typed
  `TemporalEx.Error` struct.

  Accepts a `GRPC.RPCError` struct, the message of a failure to connect, or
  either of them in an `{:error, reason}` tuple.

  ## Options

    * `:context` — caller operation kind, one of `:workflow`, `:schedule`, or
      `nil` (default). Used to disambiguate `ALREADY_EXISTS` / `NOT_FOUND`
      status codes when the gRPC error carries no typed detail.
    * `:workflow_id`, `:run_id`, `:schedule_id`, `:namespace` — what the operation
      was about, for the fields of the same name in the error struct.
  """
  @spec from_rpc_error(term(), keyword()) :: t()
  def from_rpc_error(error, opts \\ [])

  def from_rpc_error({:error, error}, opts), do: from_rpc_error(error, opts)

  def from_rpc_error(%{status: status, message: message} = err, opts) do
    from_status(status, message || "", Map.get(err, :details) || [], opts)
  end

  def from_rpc_error(message, _opts) when is_binary(message) do
    %RPCError{code: :unknown, message: message}
  end

  def from_rpc_error(other, _opts) do
    %RPCError{code: :unknown, message: inspect(other), details: other}
  end

  # gRPC status 6 = ALREADY_EXISTS
  defp from_status(6, message, details, opts) do
    already_started = find_detail(details, WorkflowExecutionAlreadyStartedFailure)

    cond do
      already_started != nil ->
        %WorkflowAlreadyStarted{
          workflow_id: opts[:workflow_id],
          run_id: presence(already_started.run_id),
          message: message
        }

      opts[:context] == :workflow ->
        %WorkflowAlreadyStarted{workflow_id: opts[:workflow_id], message: message}

      opts[:context] == :schedule ->
        %ScheduleAlreadyExists{schedule_id: opts[:schedule_id], message: message}

      true ->
        rpc_error(6, message, details)
    end
  end

  # gRPC status 5 = NOT_FOUND
  defp from_status(5, message, details, opts) do
    namespace_not_found = find_detail(details, NamespaceNotFoundFailure)

    cond do
      namespace_not_found != nil ->
        %NamespaceNotFound{
          namespace: presence(namespace_not_found.namespace) || opts[:namespace],
          message: message
        }

      # For intermediaries (Envoy/nginx terminations, gRPC-Web bridges, mesh
      # sidecars) that drop the `grpc-status-details-bin` trailer, and with it
      # the detail above. Every RPC carries a namespace, so a missing one can
      # surface on any call. Only at the start of the message, where the server
      # puts it: further on, "namespace" can be part of a workflow or schedule ID.
      details == [] and message =~ ~r/\Anamespace\b/i ->
        %NamespaceNotFound{namespace: opts[:namespace], message: message}

      opts[:context] == :workflow ->
        %WorkflowNotFound{
          workflow_id: opts[:workflow_id],
          run_id: opts[:run_id],
          message: message
        }

      opts[:context] == :schedule ->
        %ScheduleNotFound{schedule_id: opts[:schedule_id], message: message}

      true ->
        rpc_error(5, message, details)
    end
  end

  # gRPC status 3 = INVALID_ARGUMENT, which is also how a failed query arrives.
  defp from_status(3, message, details, _opts) do
    if find_detail(details, QueryFailedFailure),
      do: %QueryFailed{message: message},
      else: rpc_error(3, message, details)
  end

  defp from_status(status, message, details, _opts), do: rpc_error(status, message, details)

  defp rpc_error(status, message, details) do
    %RPCError{
      code: Map.get(@codes, status, status),
      message: message,
      details: if(details != [], do: details)
    }
  end

  # The first of the `Google.Protobuf.Any` details that holds a `module`
  # message, decoded, or nil.
  defp find_detail(details, module) do
    Enum.find_value(details, fn %{type_url: type_url, value: value} ->
      if type_url |> String.split("/") |> List.last() == module.full_name(),
        do: module.decode(value)
    end)
  end

  defp presence(""), do: nil
  defp presence(value), do: value
end
