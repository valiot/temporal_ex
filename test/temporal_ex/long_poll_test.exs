defmodule TemporalEx.LongPollTest do
  # Takes 21 seconds, because the server holds a long poll for 20. In a module of
  # its own it runs alongside the others.
  use ExUnit.Case, async: true

  import TemporalEx.Test.Live

  alias TemporalEx.Test.Worker
  alias TemporalEx.WorkflowHandle

  @moduletag :temporal

  test "WorkflowHandle.result/2 goes on when the server ends a poll without an answer" do
    client = connect()
    queue = unique("queue")
    handle = start_workflow(client, queue)

    worker =
      Task.async(fn ->
        Process.sleep(20_500)
        Worker.complete(client, queue, [{"json/plain", "1"}])
      end)

    assert {:ok, [1]} = WorkflowHandle.result(handle, timeout: :infinity)
    Task.await(worker)
  end
end
