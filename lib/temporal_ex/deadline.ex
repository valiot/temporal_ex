defmodule TemporalEx.Deadline do
  @moduledoc false
  # A timeout (milliseconds or `:infinity`) as a point in time, so that every step
  # of a call shares it instead of getting the whole of it again.

  @type t :: integer() | :infinity

  @spec new(timeout()) :: t()
  def new(:infinity), do: :infinity
  def new(timeout), do: now() + timeout

  @spec remaining(t()) :: timeout()
  def remaining(:infinity), do: :infinity
  def remaining(deadline), do: max(deadline - now(), 0)

  defp now, do: System.monotonic_time(:millisecond)
end
