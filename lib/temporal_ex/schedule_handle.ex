defmodule TemporalEx.ScheduleHandle do
  @moduledoc """
  A handle to a Temporal Schedule.

  Carries the client reference, schedule ID, and namespace so that
  callers never need to pass the client or IDs again after obtaining
  a handle from `TemporalEx.create_schedule/3` or
  `TemporalEx.get_schedule_handle/2`.

  Every function takes `:timeout`, the RPC timeout in ms (default: the client's
  `:call_timeout`).
  """

  alias TemporalEx.Client
  alias TemporalEx.Converter.Common
  alias TemporalEx.Converter.Schedule, as: ScheduleConverter
  alias TemporalEx.Error

  @enforce_keys [:client, :schedule_id]
  defstruct [:client, :schedule_id, :namespace]

  @type t :: %__MODULE__{
          client: GenServer.server(),
          schedule_id: String.t(),
          namespace: String.t() | nil
        }

  @doc """
  Describes the schedule, returning its spec, action, policies, state, and info.

  ## Examples

      {:ok, description} = TemporalEx.ScheduleHandle.describe(handle)
  """
  @spec describe(t(), keyword()) :: {:ok, struct()} | {:error, Error.t()}
  def describe(%__MODULE__{} = handle, opts \\ []) do
    request = %Temporal.Api.Workflowservice.V1.DescribeScheduleRequest{
      namespace: resolve_namespace(handle),
      schedule_id: handle.schedule_id
    }

    rpc(handle, :describe_schedule, request, opts)
  end

  @doc """
  Replaces the schedule's definition.

  The new definition takes the place of the old one as a whole. What
  `:schedule` leaves out goes back to its default: without `:state` a paused
  schedule starts running again and loses its notes, and without `:policies` its
  overlap policy becomes `:skip`. To change one part, send the others again as
  `describe/2` shows them.

  ## Options

    * `:schedule` — Schedule definition keyword list, with the `:spec`,
      `:action`, `:policies` and `:state` of `TemporalEx.create_schedule/3` (required)
    * `:conflict_token` — Conflict token from a previous describe (for
      optimistic locking). Some Temporal servers answer an update with a stale
      token with `:ok` and drop it, so describe again to know whether it applied
    * `:identity` — Caller identity (default: the client's)
    * `:request_id` — Idempotency key (default: generated)
    * `:search_attributes` — Map of search attribute fields. Omit (or pass `nil`)
      to leave existing attributes untouched. Pass `%{}` to clear all custom ones.
    * `:memo` — Map of memo fields. Omit (or pass `nil`) to leave existing memo
      untouched. Pass `%{}` to clear all memo fields. Servers that keep
      schedules in workflows, the default, refuse an update that has either
      ("memo updates are not supported on workflow-backed schedules").
  """
  @spec update(t(), keyword()) :: :ok | {:error, Error.t()}
  def update(%__MODULE__{} = handle, opts) do
    converter = resolve_converter(handle)

    request = %Temporal.Api.Workflowservice.V1.UpdateScheduleRequest{
      namespace: resolve_namespace(handle),
      schedule_id: handle.schedule_id,
      schedule: ScheduleConverter.to_schedule(Keyword.fetch!(opts, :schedule), converter),
      conflict_token: Keyword.get(opts, :conflict_token, ""),
      identity: Keyword.get(opts, :identity, ""),
      request_id: Keyword.get(opts, :request_id, ""),
      search_attributes: update_search_attributes(Keyword.get(opts, :search_attributes)),
      memo: update_memo(Keyword.get(opts, :memo), converter)
    }

    with {:ok, _response} <- rpc(handle, :update_schedule, request, opts), do: :ok
  end

  @doc """
  Patches the schedule to pause, unpause, trigger immediately, or backfill.

  ## Options

    * `:pause` — String note to pause with. Temporal takes `""` as "do not pause"
    * `:unpause` — String note to unpause with. Temporal takes `""` as "do not unpause"
    * `:trigger_immediately` — `true` or keyword list with `:overlap_policy`
    * `:backfill` — List of `[start_time: DateTime, end_time: DateTime, overlap_policy: atom]`
    * `:identity` — Caller identity (default: the client's)
    * `:request_id` — Idempotency key (default: generated)
  """
  @spec patch(t(), keyword()) :: :ok | {:error, Error.t()}
  def patch(%__MODULE__{} = handle, opts \\ []) do
    request = %Temporal.Api.Workflowservice.V1.PatchScheduleRequest{
      namespace: resolve_namespace(handle),
      schedule_id: handle.schedule_id,
      patch: ScheduleConverter.to_schedule_patch(opts),
      identity: Keyword.get(opts, :identity, ""),
      request_id: Keyword.get(opts, :request_id, "")
    }

    with {:ok, _response} <- rpc(handle, :patch_schedule, request, opts), do: :ok
  end

  @doc """
  Pauses the schedule.

  ## Options

    * `:note` — Note to record on the schedule (default `"paused"`, also for
      `nil` and `""`).
    * Any option accepted by `patch/2` (`:identity`, `:request_id`, `:timeout`).

  ## Examples

      :ok = TemporalEx.ScheduleHandle.pause(handle)
      :ok = TemporalEx.ScheduleHandle.pause(handle, note: "Pausing for maintenance")
      :ok = TemporalEx.ScheduleHandle.pause(handle, note: "Pausing", identity: "ops")
  """
  @spec pause(t(), keyword()) :: :ok | {:error, Error.t()}
  def pause(%__MODULE__{} = handle, opts \\ []) when is_list(opts) do
    {note, rest} = Keyword.pop(opts, :note)
    patch(handle, Keyword.put(rest, :pause, note_or(note, "paused")))
  end

  @doc """
  Unpauses the schedule.

  ## Options

    * `:note` — Note to record on the schedule (default `"unpaused"`, also for
      `nil` and `""`).
    * Any option accepted by `patch/2` (`:identity`, `:request_id`, `:timeout`).

  ## Examples

      :ok = TemporalEx.ScheduleHandle.unpause(handle)
      :ok = TemporalEx.ScheduleHandle.unpause(handle, note: "Resuming after maintenance")
      :ok = TemporalEx.ScheduleHandle.unpause(handle, identity: "ops")
  """
  @spec unpause(t(), keyword()) :: :ok | {:error, Error.t()}
  def unpause(%__MODULE__{} = handle, opts \\ []) when is_list(opts) do
    {note, rest} = Keyword.pop(opts, :note)
    patch(handle, Keyword.put(rest, :unpause, note_or(note, "unpaused")))
  end

  @doc """
  Triggers the schedule to run immediately.

  ## Options

    * `:overlap_policy` — Override overlap policy for this trigger
    * Any option accepted by `patch/2` (`:identity`, `:request_id`, `:timeout`).
  """
  @spec trigger(t(), keyword()) :: :ok | {:error, Error.t()}
  def trigger(%__MODULE__{} = handle, opts \\ []) do
    trigger_opts =
      case Keyword.get(opts, :overlap_policy) do
        nil -> true
        policy -> [overlap_policy: policy]
      end

    patch(handle, Keyword.merge(opts, trigger_immediately: trigger_opts))
  end

  @doc """
  Deletes the schedule. Workflows it already started keep running.

  When the connection is lost before the reply, it may have been deleted although
  this returns an error.

  ## Options

    * `:identity` — Caller identity (default: the client's)
  """
  @spec delete(t(), keyword()) :: :ok | {:error, Error.t()}
  def delete(%__MODULE__{} = handle, opts \\ []) do
    request = %Temporal.Api.Workflowservice.V1.DeleteScheduleRequest{
      namespace: resolve_namespace(handle),
      schedule_id: handle.schedule_id,
      identity: Keyword.get(opts, :identity, "")
    }

    with {:ok, _response} <- rpc(handle, :delete_schedule, request, opts), do: :ok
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
         context: :schedule,
         schedule_id: handle.schedule_id,
         namespace: request.namespace
       )}
    end
  end

  # Temporal takes an empty note as "no pause requested" and answers `:ok`.
  defp note_or(blank, default) when blank in [nil, ""], do: default
  defp note_or(note, _default), do: note

  # Presence-aware encoding for UpdateScheduleRequest. Temporal distinguishes
  # "field not set" (keep existing value) from "field set to empty message"
  # (clear existing value), so we cannot collapse `%{}` to `nil` the way the
  # shared `Common.to_*` helpers do.

  defp update_search_attributes(map) when map == %{},
    do: %Temporal.Api.Common.V1.SearchAttributes{indexed_fields: %{}}

  defp update_search_attributes(map), do: Common.to_search_attributes(map)

  defp update_memo(map, _converter) when map == %{},
    do: %Temporal.Api.Common.V1.Memo{fields: %{}}

  defp update_memo(map, converter), do: Common.to_memo(map, converter)
end
