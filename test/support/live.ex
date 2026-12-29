defmodule TemporalEx.Test.Live do
  @moduledoc false
  # Helpers for the tests that run against the Temporal dev server on
  # localhost:7233. Such tests are tagged :temporal and skipped without one
  # (test_helper.exs).

  alias Temporal.Api.Operatorservice.V1.{AddSearchAttributesRequest, OperatorService}
  alias TemporalEx.Converter.Common
  alias TemporalEx.WorkflowHandle

  def connect(opts \\ []) do
    {:ok, client} = TemporalEx.connect(Keyword.merge([target: "localhost:7233"], opts))
    client
  end

  # The server outlives the test run, so nothing may be named twice.
  def unique(prefix), do: "#{prefix}-#{Common.request_id()}"

  # A workflow that no test closes ends by itself after a minute.
  def start_workflow(client, queue, opts \\ []) do
    defaults = [id: unique("workflow"), task_queue: queue, run_timeout: 60]

    {:ok, handle} = TemporalEx.start_workflow(client, "Wf", [], Keyword.merge(defaults, opts))
    handle
  end

  # The attributes of the workflow's events of one type, oldest first.
  def events(handle, type) do
    {:ok, %{history: history}} = WorkflowHandle.get_history(handle)
    for %{event_type: ^type, attributes: {_, attributes}} <- history.events, do: attributes
  end

  # Adds a custom keyword attribute, unless an earlier run did.
  def register_search_attribute(name) do
    {:ok, channel} = GRPC.Stub.connect("localhost:7233")

    OperatorService.Stub.add_search_attributes(channel, %AddSearchAttributesRequest{
      namespace: "default",
      search_attributes: %{name => :INDEXED_VALUE_TYPE_KEYWORD}
    })

    GRPC.Stub.disconnect(channel)
  end

  # What Temporal applies in the background: listings, schedules, deletions.
  def eventually(check, attempts \\ 100) do
    cond do
      result = check.() -> result
      attempts == 0 -> raise "condition not met within 10s"
      true -> Process.sleep(100) && eventually(check, attempts - 1)
    end
  end
end
