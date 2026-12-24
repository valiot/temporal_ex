defmodule TemporalEx.Converter.Schedule do
  @moduledoc """
  Helpers for building Temporal Schedule protobuf types from plain Elixir values.
  """

  alias Temporal.Api.Schedule.V1, as: Proto
  alias TemporalEx.Converter.{Common, Payload}

  @doc """
  Builds a `Temporal.Api.Schedule.V1.Schedule` from keyword options.

  ## Options

    * `:spec` — Schedule spec (keyword list, see `to_schedule_spec/1`)
    * `:action` — Schedule action (keyword list, see `to_schedule_action/2`)
    * `:policies` — Schedule policies (keyword list, see `to_schedule_policies/1`)
    * `:state` — Schedule state (keyword list, see `to_schedule_state/1`)
  """
  @spec to_schedule(keyword(), module()) :: Proto.Schedule.t()
  def to_schedule(opts, converter) when is_list(opts) do
    %Temporal.Api.Schedule.V1.Schedule{
      spec: to_schedule_spec(Keyword.get(opts, :spec)),
      action: to_schedule_action(Keyword.get(opts, :action), converter),
      policies: to_schedule_policies(Keyword.get(opts, :policies)),
      state: to_schedule_state(Keyword.get(opts, :state))
    }
  end

  @doc """
  Builds a `Temporal.Api.Schedule.V1.ScheduleSpec` from keyword options.

  ## Options

    * `:intervals` — List of interval specs `[every: seconds]` or `[every: seconds, offset: seconds]`
    * `:calendars` — List of string-based calendar spec keyword lists (see `to_calendar_spec/1`)
    * `:structured_calendars` — List of structured calendar spec keyword lists (see `to_structured_calendar_spec/1`)
    * `:exclude_calendars` — List of (deprecated string-based) calendar specs to exclude (blackout windows)
    * `:exclude_structured_calendars` — List of structured calendar specs to exclude
    * `:cron_expressions` — List of cron expression strings
    * `:start_time` — `DateTime` when the schedule becomes active
    * `:end_time` — `DateTime` when the schedule stops
    * `:jitter` — Max random jitter in seconds
    * `:timezone` — Timezone name string (e.g., `"America/Chicago"`)

  Exclusion fields mark blackout windows: the schedule does **not** fire
  when the current time matches an excluded calendar. Time fields left out of
  one mean `0`, as in any other calendar, so `[day_of_week: [0]]` excludes only
  Sunday at 00:00:00. To exclude the whole day, spell the time out:

      exclude_structured_calendars: [
        [
          day_of_week: [0],
          hour: [[start: 0, end: 23]],
          minute: [[start: 0, end: 59]],
          second: [[start: 0, end: 59]]
        ]
      ]
  """
  @spec to_schedule_spec(keyword() | nil) :: Proto.ScheduleSpec.t() | nil
  def to_schedule_spec(nil), do: nil

  def to_schedule_spec(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.ScheduleSpec{
      interval: Keyword.get(opts, :intervals, []) |> Enum.map(&to_interval_spec/1),
      calendar: Keyword.get(opts, :calendars, []) |> Enum.map(&to_calendar_spec/1),
      structured_calendar:
        Keyword.get(opts, :structured_calendars, [])
        |> Enum.map(&to_structured_calendar_spec/1),
      exclude_calendar:
        Keyword.get(opts, :exclude_calendars, []) |> Enum.map(&to_calendar_spec/1),
      exclude_structured_calendar:
        Keyword.get(opts, :exclude_structured_calendars, [])
        |> Enum.map(&to_structured_calendar_spec/1),
      cron_string: Keyword.get(opts, :cron_expressions, []),
      start_time: Common.to_timestamp(Keyword.get(opts, :start_time)),
      end_time: Common.to_timestamp(Keyword.get(opts, :end_time)),
      jitter: Common.to_duration(Keyword.get(opts, :jitter)),
      timezone_name: Keyword.get(opts, :timezone, "")
    }
  end

  @doc """
  Builds a `Temporal.Api.Schedule.V1.IntervalSpec`.

  Accepts a keyword list with `:every` (required, seconds) and `:offset` (optional, seconds),
  or a bare number of seconds.
  """
  @spec to_interval_spec(keyword() | number()) :: Proto.IntervalSpec.t()
  def to_interval_spec(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.IntervalSpec{
      interval: Common.to_duration(Keyword.fetch!(opts, :every)),
      phase: Common.to_duration(Keyword.get(opts, :offset))
    }
  end

  def to_interval_spec(seconds) when is_number(seconds) do
    %Temporal.Api.Schedule.V1.IntervalSpec{
      interval: Common.to_duration(seconds),
      phase: nil
    }
  end

  @doc """
  Builds a `Temporal.Api.Schedule.V1.CalendarSpec` from keyword options.

  ## Options

  All fields are cron-like strings (e.g., `"0"`, `"*/5"`, `"1,15"`):

    * `:second`, `:minute`, `:hour`
    * `:day_of_month`, `:month`, `:year`
    * `:day_of_week`
    * `:comment`

  Left out, `:second`, `:minute` and `:hour` mean `"0"` and the others "every".
  """
  @spec to_calendar_spec(keyword()) :: Proto.CalendarSpec.t()
  def to_calendar_spec(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.CalendarSpec{
      second: Keyword.get(opts, :second, ""),
      minute: Keyword.get(opts, :minute, ""),
      hour: Keyword.get(opts, :hour, ""),
      day_of_month: Keyword.get(opts, :day_of_month, ""),
      month: Keyword.get(opts, :month, ""),
      year: Keyword.get(opts, :year, ""),
      day_of_week: Keyword.get(opts, :day_of_week, ""),
      comment: Keyword.get(opts, :comment, "")
    }
  end

  # Wildcard ranges per Temporal calendar semantics: an empty range list
  # matches nothing, so omitted fields must be filled with explicit
  # wildcards. The defaults mirror cron — time fields default to 0
  # (midnight), date fields to their full range — except `:year`, which
  # is left empty (Temporal treats empty year as "all years").
  @second_default [%Temporal.Api.Schedule.V1.Range{start: 0, end: 0, step: 1}]
  @minute_default [%Temporal.Api.Schedule.V1.Range{start: 0, end: 0, step: 1}]
  @hour_default [%Temporal.Api.Schedule.V1.Range{start: 0, end: 0, step: 1}]
  @day_of_month_default [%Temporal.Api.Schedule.V1.Range{start: 1, end: 31, step: 1}]
  @month_default [%Temporal.Api.Schedule.V1.Range{start: 1, end: 12, step: 1}]
  @day_of_week_default [%Temporal.Api.Schedule.V1.Range{start: 0, end: 6, step: 1}]

  @doc """
  Builds a `Temporal.Api.Schedule.V1.StructuredCalendarSpec` from keyword options.

  Each field accepts a list of ranges (see `to_range/1`), for example
  `minute: [[start: 0, end: 59, step: 5]]` or a shorthand `hour: [9]` meaning
  "exactly hour 9". Omitted (or empty-list) fields are filled with cron-style
  wildcards so the spec actually matches: time fields default to `0`, date
  fields to their full range, and `:year` defaults to "all years".

  ## Options

    * `:second`, `:minute`, `:hour`
    * `:day_of_month`, `:month`, `:year`
    * `:day_of_week` (0 = Sunday, 6 = Saturday)
    * `:comment`

  ## Examples

      # Every 15 minutes throughout each day, every day (without the hours it
      # would be 00:00, 00:15, 00:30 and 00:45 only):
      Schedule.to_structured_calendar_spec(
        hour: [[start: 0, end: 23]], minute: [[start: 0, end: 59, step: 15]]
      )

      # 09:30 every weekday:
      Schedule.to_structured_calendar_spec(
        hour: [9], minute: [30], day_of_week: [[start: 1, end: 5]]
      )
  """
  @spec to_structured_calendar_spec(keyword()) :: Proto.StructuredCalendarSpec.t()
  def to_structured_calendar_spec(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.StructuredCalendarSpec{
      second: ranges_or_default(opts, :second, @second_default),
      minute: ranges_or_default(opts, :minute, @minute_default),
      hour: ranges_or_default(opts, :hour, @hour_default),
      day_of_month: ranges_or_default(opts, :day_of_month, @day_of_month_default),
      month: ranges_or_default(opts, :month, @month_default),
      year: Keyword.get(opts, :year, []) |> Enum.map(&to_range/1),
      day_of_week: ranges_or_default(opts, :day_of_week, @day_of_week_default),
      comment: Keyword.get(opts, :comment, "")
    }
  end

  defp ranges_or_default(opts, key, default) do
    case Keyword.get(opts, key, []) do
      [] -> default
      ranges -> Enum.map(ranges, &to_range/1)
    end
  end

  @doc """
  Builds a `Temporal.Api.Schedule.V1.Range`.

  Accepts a keyword list with `:start`, `:end` (defaults to `:start`), and
  `:step` (defaults to 1), or a bare integer as shorthand for an exact match
  (`5` is equivalent to `[start: 5, end: 5, step: 1]`).
  """
  @spec to_range(keyword() | integer()) :: Proto.Range.t()
  def to_range(opts) when is_list(opts) do
    start = Keyword.fetch!(opts, :start)

    %Temporal.Api.Schedule.V1.Range{
      start: start,
      end: Keyword.get(opts, :end, start),
      step: Keyword.get(opts, :step, 1)
    }
  end

  def to_range(value) when is_integer(value) do
    %Temporal.Api.Schedule.V1.Range{start: value, end: value, step: 1}
  end

  @doc """
  Builds a `Temporal.Api.Schedule.V1.ScheduleAction` with a start_workflow action.

  ## Options

    * `:workflow_type` — Workflow type name (required)
    * `:task_queue` — Task queue name (required)
    * `:workflow_id` — Workflow ID (required)
    * `:args` — List of workflow arguments
    * `:execution_timeout` — Max total time in seconds
    * `:run_timeout` — Max single run time in seconds
    * `:task_timeout` — Max task processing time in seconds
    * `:retry_policy` — Retry policy keyword list
    * `:memo` — Memo map
    * `:search_attributes` — Search attributes map
  """
  @spec to_schedule_action(keyword() | nil, module()) :: Proto.ScheduleAction.t() | nil
  def to_schedule_action(nil, _converter), do: nil

  def to_schedule_action(opts, converter) when is_list(opts) do
    args = Keyword.get(opts, :args, [])

    workflow_info = %Temporal.Api.Workflow.V1.NewWorkflowExecutionInfo{
      workflow_id: Keyword.fetch!(opts, :workflow_id),
      workflow_type: Common.workflow_type(Keyword.fetch!(opts, :workflow_type)),
      task_queue: Common.task_queue(Keyword.fetch!(opts, :task_queue)),
      input: if(args == [], do: nil, else: Payload.encode(args, converter)),
      workflow_execution_timeout: Common.to_duration(Keyword.get(opts, :execution_timeout)),
      workflow_run_timeout: Common.to_duration(Keyword.get(opts, :run_timeout)),
      workflow_task_timeout: Common.to_duration(Keyword.get(opts, :task_timeout)),
      retry_policy: Common.to_retry_policy(Keyword.get(opts, :retry_policy)),
      memo: Common.to_memo(Keyword.get(opts, :memo), converter),
      search_attributes: Common.to_search_attributes(Keyword.get(opts, :search_attributes))
    }

    %Temporal.Api.Schedule.V1.ScheduleAction{
      action: {:start_workflow, workflow_info}
    }
  end

  @doc """
  Builds a `Temporal.Api.Schedule.V1.SchedulePolicies` from keyword options.

  ## Options

    * `:overlap_policy` — Overlap policy atom, see `to_overlap_policy/1`
    * `:catchup_window` — Catchup window in seconds
    * `:pause_on_failure` — Boolean
    * `:keep_original_workflow_id` — Boolean. When `true`, each scheduled run
      uses the action's configured workflow ID verbatim instead of appending
      a timestamp suffix. Required for deployments that rely on fixed
      workflow IDs for conflict or reuse semantics.
  """
  @spec to_schedule_policies(keyword() | nil) :: Proto.SchedulePolicies.t() | nil
  def to_schedule_policies(nil), do: nil

  def to_schedule_policies(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.SchedulePolicies{
      overlap_policy: to_overlap_policy(Keyword.get(opts, :overlap_policy)),
      catchup_window: Common.to_duration(Keyword.get(opts, :catchup_window)),
      pause_on_failure: Keyword.get(opts, :pause_on_failure, false),
      keep_original_workflow_id: Keyword.get(opts, :keep_original_workflow_id, false)
    }
  end

  @doc """
  Builds a `Temporal.Api.Schedule.V1.ScheduleState` from keyword options.

  ## Options

    * `:paused` — Boolean
    * `:notes` — String
    * `:limited_actions` — Boolean
    * `:remaining_actions` — Integer
  """
  @spec to_schedule_state(keyword() | nil) :: Proto.ScheduleState.t() | nil
  def to_schedule_state(nil), do: nil

  def to_schedule_state(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.ScheduleState{
      paused: Keyword.get(opts, :paused, false),
      notes: Keyword.get(opts, :notes, ""),
      limited_actions: Keyword.get(opts, :limited_actions, false),
      remaining_actions: Keyword.get(opts, :remaining_actions, 0)
    }
  end

  @doc """
  Builds a `Temporal.Api.Schedule.V1.SchedulePatch` from keyword options.

  ## Options

    * `:pause` — String note for pausing
    * `:unpause` — String note for unpausing
    * `:trigger_immediately` — Boolean or keyword list with `:overlap_policy`
    * `:backfill` — List of backfill request keyword lists
  """
  @spec to_schedule_patch(keyword()) :: Proto.SchedulePatch.t()
  def to_schedule_patch(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.SchedulePatch{
      pause: Keyword.get(opts, :pause, ""),
      unpause: Keyword.get(opts, :unpause, ""),
      trigger_immediately: to_trigger_immediately(Keyword.get(opts, :trigger_immediately)),
      backfill_request: Keyword.get(opts, :backfill, []) |> Enum.map(&to_backfill_request/1)
    }
  end

  defp to_trigger_immediately(nil), do: nil
  defp to_trigger_immediately(false), do: nil
  defp to_trigger_immediately(true), do: %Temporal.Api.Schedule.V1.TriggerImmediatelyRequest{}

  defp to_trigger_immediately(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.TriggerImmediatelyRequest{
      overlap_policy: to_overlap_policy(Keyword.get(opts, :overlap_policy))
    }
  end

  defp to_backfill_request(opts) when is_list(opts) do
    %Temporal.Api.Schedule.V1.BackfillRequest{
      start_time: Common.to_timestamp(Keyword.fetch!(opts, :start_time)),
      end_time: Common.to_timestamp(Keyword.fetch!(opts, :end_time)),
      overlap_policy: to_overlap_policy(Keyword.get(opts, :overlap_policy))
    }
  end

  @doc """
  Converts a friendly overlap policy atom to the protobuf enum value: `:skip`,
  `:buffer_one`, `:buffer_all`, `:cancel_other`, `:terminate_other` or
  `:allow_all`. The enum values themselves pass through.
  """
  @spec to_overlap_policy(atom()) :: atom()
  def to_overlap_policy(nil), do: :SCHEDULE_OVERLAP_POLICY_UNSPECIFIED
  def to_overlap_policy(:skip), do: :SCHEDULE_OVERLAP_POLICY_SKIP
  def to_overlap_policy(:buffer_one), do: :SCHEDULE_OVERLAP_POLICY_BUFFER_ONE
  def to_overlap_policy(:buffer_all), do: :SCHEDULE_OVERLAP_POLICY_BUFFER_ALL
  def to_overlap_policy(:cancel_other), do: :SCHEDULE_OVERLAP_POLICY_CANCEL_OTHER
  def to_overlap_policy(:terminate_other), do: :SCHEDULE_OVERLAP_POLICY_TERMINATE_OTHER
  def to_overlap_policy(:allow_all), do: :SCHEDULE_OVERLAP_POLICY_ALLOW_ALL
  def to_overlap_policy(value) when is_atom(value), do: value
end
