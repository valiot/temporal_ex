defmodule TemporalEx.WorkflowHandleTest do
  use ExUnit.Case, async: true

  import TemporalEx.Test.Live

  alias TemporalEx.{Error, WorkflowHandle}
  alias TemporalEx.Test.{TcpProxy, Worker}

  @moduletag :temporal

  setup do
    %{client: connect(), queue: unique("queue")}
  end

  describe "signal/4" do
    test "delivers the arguments and the identity", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)

      assert :ok = WorkflowHandle.signal(handle, "greet", ["hi", 2], identity: "me")

      assert [signal] = events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_SIGNALED)
      assert signal.signal_name == "greet"
      assert signal.identity == "me"
      assert Enum.map(signal.input.payloads, & &1.data) == [~s("hi"), "2"]
    end
  end

  describe "query/4" do
    setup %{client: client, queue: queue} do
      handle = start_workflow(client, queue)
      :ok = Worker.keep_running(client, queue)
      %{handle: handle}
    end

    test "returns the answer as a list", %{client: client, queue: queue, handle: handle} do
      worker =
        Task.async(fn -> Worker.answer_query(client, queue, {:ok, [{"json/plain", "7"}]}) end)

      assert {:ok, [7]} = WorkflowHandle.query(handle, "state")
      Task.await(worker)
    end

    test "a failing handler gives QueryFailed", %{client: client, queue: queue, handle: handle} do
      worker = Task.async(fn -> Worker.answer_query(client, queue, {:error, "no such query"}) end)

      assert {:error, %Error.QueryFailed{message: "no such query"}} =
               WorkflowHandle.query(handle, "state")

      Task.await(worker)
    end

    test "an answer it cannot decode gives the converter's error",
         %{client: client, queue: queue, handle: handle} do
      answer = {:ok, [{"binary/encrypted", <<1, 2, 3>>}]}
      worker = Task.async(fn -> Worker.answer_query(client, queue, answer) end)

      assert {:error, {:decode_failed, _}} = WorkflowHandle.query(handle, "state")
      Task.await(worker)
    end

    test "a query refused by :reject_condition gives QueryRejected", %{handle: handle} do
      :ok = WorkflowHandle.terminate(handle)

      assert {:error, %Error.QueryRejected{status: :WORKFLOW_EXECUTION_STATUS_TERMINATED}} =
               WorkflowHandle.query(handle, "state", [], reject_condition: :not_open)
    end
  end

  describe "cancel/2, terminate/2 and delete/2" do
    test "cancel records the request", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)

      assert :ok = WorkflowHandle.cancel(handle, identity: "me")

      assert [%{identity: "me"}] =
               events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_CANCEL_REQUESTED)
    end

    test "terminate records its reason, details and identity", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)

      assert :ok =
               WorkflowHandle.terminate(handle, reason: "why", details: %{a: 1}, identity: "me")

      assert [event] = events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_TERMINATED)
      assert %{reason: "why", identity: "me"} = event
      assert [%{data: ~s({"a":1})}] = event.details.payloads
    end

    test "follow a workflow that continued as new", %{client: client, queue: queue} do
      started = start_workflow(client, queue)
      :ok = Worker.continue_as_new(client, queue)
      current = TemporalEx.get_workflow_handle(client, started.workflow_id)

      assert :ok = WorkflowHandle.cancel(started)
      assert [_] = events(current, :EVENT_TYPE_WORKFLOW_EXECUTION_CANCEL_REQUESTED)

      # A signal joins the chain at its second run.
      {:ok, joined} =
        TemporalEx.signal_with_start(client, "Wf", [], "s", [],
          id: started.workflow_id,
          task_queue: queue
        )

      assert joined.first_execution_run_id == started.run_id
      :ok = Worker.continue_as_new(client, queue)

      assert :ok = WorkflowHandle.terminate(joined)
      assert {:error, :workflow_terminated} = WorkflowHandle.result(started)
    end

    test "do not reach a later workflow with the same ID", %{client: client, queue: queue} do
      old = start_workflow(client, queue)
      :ok = WorkflowHandle.terminate(old)
      new = start_workflow(client, queue, id: old.workflow_id)

      assert {:error, %Error.WorkflowNotFound{}} = WorkflowHandle.cancel(old)
      assert {:error, %Error.WorkflowNotFound{}} = WorkflowHandle.terminate(old)

      assert [] = events(new, :EVENT_TYPE_WORKFLOW_EXECUTION_CANCEL_REQUESTED)
      assert :ok = WorkflowHandle.terminate(new)
    end

    test "reach the new run after a reset", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)
      :ok = Worker.keep_running(client, queue)
      {:ok, run_id} = WorkflowHandle.reset(handle, workflow_task_finish_event_id: 4)

      assert :ok = WorkflowHandle.terminate(handle)

      new_run = TemporalEx.get_workflow_handle(client, handle.workflow_id, run_id)
      assert {:error, :workflow_terminated} = WorkflowHandle.result(new_run)
    end

    test "with a run_id alone mean that run", %{client: client, queue: queue} do
      started = start_workflow(client, queue)
      :ok = Worker.continue_as_new(client, queue)
      run = TemporalEx.get_workflow_handle(client, started.workflow_id, started.run_id)

      assert :ok = WorkflowHandle.cancel(run)
      assert {:error, %Error.WorkflowNotFound{}} = WorkflowHandle.terminate(run)

      current = TemporalEx.get_workflow_handle(client, started.workflow_id)
      assert [] = events(current, :EVENT_TYPE_WORKFLOW_EXECUTION_CANCEL_REQUESTED)
      :ok = WorkflowHandle.terminate(current)
    end

    test "a closed workflow is WorkflowNotFound to a signal", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)
      :ok = WorkflowHandle.terminate(handle)

      assert {:error, %Error.WorkflowNotFound{} = error} = WorkflowHandle.signal(handle, "s")
      assert error.workflow_id == handle.workflow_id
      assert error.run_id == handle.run_id
    end

    test "delete removes a running workflow", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)

      assert :ok = WorkflowHandle.delete(handle)

      assert eventually(fn ->
               match?({:error, %Error.WorkflowNotFound{}}, WorkflowHandle.describe(handle))
             end)
    end
  end

  # What Temporal before 1.32 sends, which does not return the first run.
  test "from_start/3 takes the run it started for the first one" do
    alias Temporal.Api.Workflowservice.V1.StartWorkflowExecutionResponse, as: Response
    request = %{workflow_id: "w", namespace: "default"}

    started = %Response{run_id: "r1", started: true}
    assert WorkflowHandle.from_start(self(), request, started).first_execution_run_id == "r1"

    joined = %Response{run_id: "r2", started: false}
    assert WorkflowHandle.from_start(self(), request, joined).first_execution_run_id == nil
  end

  # The server puts the ID in the message, and "Namespace … is not found" is how
  # it reports a missing namespace.
  test "an unknown workflow is WorkflowNotFound even with 'namespace' in its ID",
       %{client: client} do
    id = unique("sync namespace")

    assert {:error, %Error.WorkflowNotFound{workflow_id: ^id}} =
             client |> TemporalEx.get_workflow_handle(id) |> WorkflowHandle.describe()
  end

  describe "get_history/2" do
    test "pages forwards and backwards", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)
      for n <- 1..3, do: :ok = WorkflowHandle.signal(handle, "s", [n])

      forwards = all_event_ids(handle, page_size: 2)
      assert forwards == Enum.sort(forwards)
      assert length(forwards) >= 5

      assert all_event_ids(handle, page_size: 2, reverse: true) == Enum.reverse(forwards)
    end
  end

  describe "reset/2" do
    test "needs only the event to reset to", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)
      :ok = Worker.keep_running(client, queue)
      [_] = events(handle, :EVENT_TYPE_WORKFLOW_TASK_COMPLETED)

      assert {:ok, run_id} = WorkflowHandle.reset(handle, workflow_task_finish_event_id: 4)
      assert run_id != handle.run_id

      :ok = WorkflowHandle.terminate(%{handle | run_id: run_id})
    end
  end

  describe "result/2" do
    test "decodes what each SDK returns", %{client: client, queue: queue} do
      for {payloads, result} <- [
            {[{"json/plain", ~s({"a":1})}], [%{"a" => 1}]},
            {[{"json/plain", "1"}, {"json/plain", "2"}], [1, 2]},
            # A Python workflow that returns None, and one that returns bytes.
            {[{"binary/null", ""}], [nil]},
            {[{"binary/plain", "123"}], ["123"]},
            {[], []}
          ] do
        handle = start_workflow(client, queue)
        :ok = Worker.complete(client, queue, payloads)

        assert {payloads, WorkflowHandle.result(handle)} == {payloads, {:ok, result}}
      end
    end

    test "returns the converter's error for a payload it cannot decode",
         %{client: client, queue: queue} do
      handle = start_workflow(client, queue)
      :ok = Worker.complete(client, queue, [{"binary/encrypted", <<1, 2, 3>>}])

      assert {:error, {:decode_failed, _}} = WorkflowHandle.result(handle)
    end

    test "tells how a workflow ended", %{client: client, queue: queue} do
      failed = start_workflow(client, queue)
      :ok = Worker.fail(client, queue, "boom")
      assert {:error, {:workflow_failed, %{message: "boom"}}} = WorkflowHandle.result(failed)

      canceled = start_workflow(client, queue)
      :ok = WorkflowHandle.cancel(canceled)
      :ok = Worker.cancel(client, queue)
      assert {:error, :workflow_canceled} = WorkflowHandle.result(canceled)

      terminated = start_workflow(client, queue)
      :ok = WorkflowHandle.terminate(terminated)
      assert {:error, :workflow_terminated} = WorkflowHandle.result(terminated)

      timed_out = start_workflow(client, queue, run_timeout: 1)
      assert {:error, :workflow_timed_out} = WorkflowHandle.result(timed_out)
    end

    test "follows a workflow that continues as new", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)
      :ok = Worker.continue_as_new(client, queue)
      :ok = Worker.complete(client, queue, [{"json/plain", "42"}])

      assert {:ok, [42]} = WorkflowHandle.result(handle)

      assert {:error, {:continued_as_new, run_id}} =
               WorkflowHandle.result(handle, follow_runs: false)

      assert {:ok, [42]} = WorkflowHandle.result(%{handle | run_id: run_id}, follow_runs: false)
    end

    test "waits for the last attempt of a workflow with a retry policy",
         %{client: client, queue: queue} do
      handle =
        start_workflow(client, queue, retry_policy: [initial_interval: 0.1, maximum_attempts: 2])

      :ok = Worker.fail(client, queue, "first attempt")
      :ok = Worker.complete(client, queue, [{"json/plain", ~s("second attempt")}])

      assert {:ok, ["second attempt"]} = WorkflowHandle.result(handle)
    end

    # Not a second earlier, which is when the server ends a long poll.
    test "waits until the timeout runs out", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)

      for timeout <- [300, 1_200] do
        {elapsed_us, result} =
          :timer.tc(fn -> WorkflowHandle.result(handle, timeout: timeout) end)

        assert result == {:error, :no_close_event}
        assert div(elapsed_us, 1_000) in timeout..(timeout + 900)
      end
    end

    test "with a timeout of 0 looks without waiting", %{client: client, queue: queue} do
      handle = start_workflow(client, queue)
      assert {:error, :no_close_event} = WorkflowHandle.result(handle, timeout: 0)

      :ok = Worker.complete(client, queue, [{"json/plain", "1"}])
      assert {:ok, [1]} = WorkflowHandle.result(handle, timeout: 0)
    end
  end

  # Temporal before 1.29 does not answer a poll that runs out of time.
  describe "result/2 when a poll is not answered" do
    setup %{client: client, queue: queue} do
      {:ok, proxy} = start_supervised({TcpProxy, 7233})
      handle = start_workflow(client, queue)
      handle = %{handle | client: connect(target: "127.0.0.1:#{TcpProxy.port(proxy)}")}
      {:ok, _} = WorkflowHandle.describe(handle)
      %{handle: handle, proxy: proxy}
    end

    test "says that the workflow is running if the server still answers",
         %{handle: handle, proxy: proxy} do
      # The poll gives up after a second, and the next question after two.
      :ok = TcpProxy.delay_replies(proxy, 1_200)

      {elapsed_us, result} = :timer.tc(fn -> WorkflowHandle.result(handle, timeout: 0) end)

      assert result == {:error, :no_close_event}
      assert div(elapsed_us, 1_000) >= 1_000
    end

    test "says that the server does not answer otherwise", %{handle: handle, proxy: proxy} do
      :ok = TcpProxy.blackhole(proxy)

      assert {:error, %Error.RPCError{code: :deadline_exceeded}} =
               WorkflowHandle.result(handle, timeout: 0)
    end
  end

  defp all_event_ids(handle, opts, token \\ "") do
    {:ok, page} = WorkflowHandle.get_history(handle, [next_page_token: token] ++ opts)
    ids = Enum.map(page.history.events, & &1.event_id)

    if page.next_page_token == "",
      do: ids,
      else: ids ++ all_event_ids(handle, opts, page.next_page_token)
  end
end
