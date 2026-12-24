defmodule TemporalEx.Converter.Common do
  @moduledoc """
  Helpers for building common Temporal protobuf types from plain Elixir values.
  """

  alias TemporalEx.Converter.Payload

  @nanos_per_second 1_000_000_000

  @doc """
  Generates a fresh request ID suitable for Temporal RPC idempotency keys.

  Returns 32 lowercase hex characters (128 bits of entropy from
  `:crypto.strong_rand_bytes/1`).
  """
  @spec request_id() :: String.t()
  def request_id do
    Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  end

  @doc """
  Builds a `Temporal.Api.Common.V1.WorkflowType` struct.
  """
  @spec workflow_type(String.t()) :: Temporal.Api.Common.V1.WorkflowType.t()
  def workflow_type(name) when is_binary(name) do
    %Temporal.Api.Common.V1.WorkflowType{name: name}
  end

  @doc """
  Builds a `Temporal.Api.Taskqueue.V1.TaskQueue` struct.
  """
  @spec task_queue(String.t()) :: Temporal.Api.Taskqueue.V1.TaskQueue.t()
  def task_queue(name) when is_binary(name) do
    %Temporal.Api.Taskqueue.V1.TaskQueue{name: name}
  end

  @doc """
  Builds a `Temporal.Api.Common.V1.WorkflowExecution` struct.
  """
  @spec workflow_execution(String.t(), String.t() | nil) ::
          Temporal.Api.Common.V1.WorkflowExecution.t()
  def workflow_execution(workflow_id, run_id \\ nil) do
    %Temporal.Api.Common.V1.WorkflowExecution{
      workflow_id: workflow_id,
      run_id: run_id || ""
    }
  end

  @doc """
  Converts a duration in seconds (integer or float) to a `Google.Protobuf.Duration`.
  Accepts nil, returning nil.
  """
  @spec to_duration(number() | nil) :: Google.Protobuf.Duration.t() | nil
  def to_duration(nil), do: nil

  def to_duration(seconds) when is_integer(seconds) do
    %Google.Protobuf.Duration{seconds: seconds, nanos: 0}
  end

  # Rounded before it is split: rounding the fraction alone can give a whole
  # second of nanos, which is not a valid Duration.
  def to_duration(seconds) when is_float(seconds) do
    nanos = round(seconds * @nanos_per_second)

    %Google.Protobuf.Duration{
      seconds: div(nanos, @nanos_per_second),
      nanos: rem(nanos, @nanos_per_second)
    }
  end

  @doc """
  Converts a `Google.Protobuf.Duration` to seconds as a float.
  Returns nil for nil input.
  """
  @spec from_duration(Google.Protobuf.Duration.t() | nil) :: float() | nil
  def from_duration(nil), do: nil

  def from_duration(%Google.Protobuf.Duration{seconds: seconds, nanos: nanos}) do
    seconds + nanos / @nanos_per_second
  end

  @doc """
  Converts a `Google.Protobuf.Timestamp` to a DateTime.
  Returns nil for nil input.
  """
  @spec from_timestamp(Google.Protobuf.Timestamp.t() | nil) :: DateTime.t() | nil
  def from_timestamp(nil), do: nil

  def from_timestamp(%Google.Protobuf.Timestamp{seconds: seconds, nanos: nanos}) do
    {:ok, dt} = DateTime.from_unix(seconds, :second)

    if nanos > 0 do
      microseconds = div(nanos, 1_000)
      %{dt | microsecond: {microseconds, 6}}
    else
      dt
    end
  end

  @doc """
  Converts a DateTime to a `Google.Protobuf.Timestamp`.
  Returns nil for nil input.
  """
  @spec to_timestamp(DateTime.t() | nil) :: Google.Protobuf.Timestamp.t() | nil
  def to_timestamp(nil), do: nil

  def to_timestamp(%DateTime{} = dt) do
    seconds = DateTime.to_unix(dt, :second)
    {micros, _precision} = dt.microsecond
    nanos = micros * 1_000

    %Google.Protobuf.Timestamp{seconds: seconds, nanos: nanos}
  end

  @doc """
  Builds a `Temporal.Api.Common.V1.RetryPolicy` from a keyword list or map.

  Supported keys: `:initial_interval`, `:backoff_coefficient`,
  `:maximum_interval`, `:maximum_attempts`, `:non_retryable_error_types`.
  The intervals are in seconds. Temporal fills in what is left out.
  """
  @spec to_retry_policy(keyword() | map() | nil) :: Temporal.Api.Common.V1.RetryPolicy.t() | nil
  def to_retry_policy(nil), do: nil

  def to_retry_policy(opts) when is_list(opts) do
    to_retry_policy(Map.new(opts))
  end

  def to_retry_policy(opts) when is_map(opts) do
    %Temporal.Api.Common.V1.RetryPolicy{
      initial_interval: to_duration(Map.get(opts, :initial_interval)),
      backoff_coefficient: Map.get(opts, :backoff_coefficient, 0.0),
      maximum_interval: to_duration(Map.get(opts, :maximum_interval)),
      maximum_attempts: Map.get(opts, :maximum_attempts, 0),
      non_retryable_error_types: Map.get(opts, :non_retryable_error_types, [])
    }
  end

  @doc """
  Builds a `Temporal.Api.Common.V1.Memo` from a map, encoding values
  using the given data converter.
  """
  @spec to_memo(map() | nil, module()) :: Temporal.Api.Common.V1.Memo.t() | nil
  def to_memo(nil, _converter), do: nil
  def to_memo(map, _converter) when map == %{}, do: nil

  def to_memo(map, converter) when is_map(map) do
    %Temporal.Api.Common.V1.Memo{fields: encode_values(map, converter)}
  end

  @doc """
  Builds a `Temporal.Api.Common.V1.SearchAttributes` from a map.

  The values are always encoded as JSON, whatever data converter the client
  uses: Temporal has to read them to index them, and refuses any other encoding.
  """
  @spec to_search_attributes(map() | nil) :: Temporal.Api.Common.V1.SearchAttributes.t() | nil
  def to_search_attributes(nil), do: nil
  def to_search_attributes(map) when map == %{}, do: nil

  def to_search_attributes(map) when is_map(map) do
    %Temporal.Api.Common.V1.SearchAttributes{
      indexed_fields: encode_values(map, TemporalEx.DataConverter.Json)
    }
  end

  defp encode_values(map, converter) do
    Map.new(map, fn {key, value} ->
      {to_string(key), Payload.encode_single(value, converter)}
    end)
  end
end
