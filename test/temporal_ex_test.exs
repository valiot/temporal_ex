defmodule TemporalExTest do
  use ExUnit.Case, async: true

  import TemporalEx.Test.Live

  alias TemporalEx.{Error, WorkflowHandle}
  alias TemporalEx.Test.Worker

  @moduletag :temporal

  # Not JSON, so whatever goes through it is recognisable.
  defmodule TermConverter do
    @behaviour TemporalEx.DataConverter

    @impl true
    def encoding, do: "binary/erlang"

    @impl true
    def encode(term), do: {:ok, {:erlang.term_to_binary(term), %{"encoding" => encoding()}}}

    @impl true
    def decode(binary, _metadata), do: {:ok, :erlang.binary_to_term(binary)}
  end

  setup do
    %{client: connect(identity: "the client"), queue: unique("queue")}
  end

  describe "start_workflow/4" do
    test "sends every option", %{client: client, queue: queue} do
      {:ok, handle} =
        TemporalEx.start_workflow(client, "Wf", [%{a: 1}],
          id: unique("workflow"),
          task_queue: queue,
          execution_timeout: 90,
          run_timeout: 60,
          task_timeout: 5,
          start_delay: 30,
          retry_policy: [maximum_attempts: 3, initial_interval: 1.5],
          memo: %{team: "core"},
          search_attributes: %{"TemporalChangeVersion" => ["v1"]},
          identity: "me"
        )

      assert [started] = events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_STARTED)
      assert started.workflow_type.name == "Wf"
      assert started.task_queue.name == queue
      assert [%{data: ~s({"a":1})}] = started.input.payloads
      assert started.workflow_execution_timeout.seconds == 90
      assert started.workflow_run_timeout.seconds == 60
      assert started.workflow_task_timeout.seconds == 5
      assert started.first_workflow_task_backoff.seconds == 30
      assert %{maximum_attempts: 3, initial_interval: %{seconds: 1}} = started.retry_policy
      assert started.memo.fields["team"].data == ~s("core")
      assert started.search_attributes.indexed_fields["TemporalChangeVersion"].data == ~s(["v1"])
      assert started.identity == "me"
    end

    test "is signed with the client's identity by default", %{client: client, queue: queue} do
      for opts <- [[], [identity: nil], [identity: ""]] do
        handle = start_workflow(client, queue, opts)

        assert [%{identity: "the client"}] =
                 events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_STARTED)
      end
    end

    test "names the run in the way of a duplicate", %{client: client, queue: queue} do
      %{workflow_id: id, run_id: run_id} = start_workflow(client, queue)

      assert {:error, %Error.WorkflowAlreadyStarted{workflow_id: ^id, run_id: ^run_id}} =
               TemporalEx.start_workflow(client, "Wf", [], id: id, task_queue: queue)
    end

    test "joins the running workflow if :id_conflict_policy says so",
         %{client: client, queue: queue} do
      %{workflow_id: id, run_id: run_id} = start_workflow(client, queue)

      assert {:ok, %{run_id: ^run_id}} =
               TemporalEx.start_workflow(client, "Wf", [],
                 id: id,
                 task_queue: queue,
                 id_conflict_policy: :WORKFLOW_ID_CONFLICT_POLICY_USE_EXISTING
               )
    end

    test "sends search attributes as JSON whatever the data converter", %{queue: queue} do
      handle =
        start_workflow(connect(data_converter: TermConverter), queue,
          memo: %{team: "core"},
          search_attributes: %{"TemporalChangeVersion" => ["v1"]}
        )

      assert [started] = events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_STARTED)
      assert started.search_attributes.indexed_fields["TemporalChangeVersion"].data == ~s(["v1"])
      assert started.memo.fields["team"].metadata["encoding"] == "binary/erlang"
    end
  end

  describe "signal_with_start/6" do
    test "takes the options of start_workflow/4", %{client: client, queue: queue} do
      id = unique("workflow")

      opts = [
        id: id,
        task_queue: queue,
        run_timeout: 60,
        start_delay: 30,
        id_reuse_policy: :WORKFLOW_ID_REUSE_POLICY_REJECT_DUPLICATE
      ]

      assert {:ok, handle} =
               TemporalEx.signal_with_start(client, "Wf", [1], "greet", ["hi"], opts)

      assert [started] = events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_STARTED)
      assert started.first_workflow_task_backoff.seconds == 30
      assert [%{data: "1"}] = started.input.payloads

      assert [%{signal_name: "greet", input: input}] =
               events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_SIGNALED)

      assert [%{data: ~s("hi")}] = input.payloads

      :ok = WorkflowHandle.terminate(handle)

      assert {:error, %Error.WorkflowAlreadyStarted{workflow_id: ^id}} =
               TemporalEx.signal_with_start(client, "Wf", [], "greet", [], opts)
    end
  end

  describe "list_workflows/3 and count_workflows/3" do
    test "page through the matches", %{client: client, queue: queue} do
      ids = for _ <- 1..3, do: start_workflow(client, queue).workflow_id
      query = "TaskQueue = '#{queue}'"

      assert eventually(fn -> TemporalEx.count_workflows(client, query) == {:ok, 3} end)

      assert {:ok, first, token} = TemporalEx.list_workflows(client, query, page_size: 2)

      assert {:ok, rest, _} =
               TemporalEx.list_workflows(client, query, page_size: 2, next_page_token: token)

      assert {length(first), length(rest)} == {2, 1}
      assert Enum.sort(Enum.map(first ++ rest, & &1.execution.workflow_id)) == Enum.sort(ids)
    end
  end

  describe "schedules" do
    test "list_schedules/2 takes a query", %{client: client, queue: queue} do
      id = unique("schedule")

      {:ok, handle} =
        TemporalEx.create_schedule(client, id,
          action: [workflow_type: "Wf", workflow_id: id, task_queue: queue],
          state: [paused: true]
        )

      assert eventually(fn ->
               {:ok, schedules, _} =
                 TemporalEx.list_schedules(client, query: "ScheduleId = '#{id}'")

               Enum.map(schedules, & &1.schedule_id) == [id]
             end)

      :ok = TemporalEx.ScheduleHandle.delete(handle)
    end

    # Temporal accepts it, and the schedule never runs anything.
    test "create_schedule/3 requires an action", %{client: client} do
      for opts <- [[], [action: nil]] do
        assert_raise ArgumentError, ~r/:action/, fn ->
          TemporalEx.create_schedule(client, unique("schedule"), opts)
        end
      end
    end
  end

  test "describe_task_queue/3 shows who polls", %{client: client, queue: queue} do
    assert {:ok, %{pollers: [], stats: %{backlog_count: 0}}} =
             TemporalEx.describe_task_queue(client, queue)

    worker = Task.async(fn -> Worker.poll(client, queue, 3_000) end)

    assert eventually(fn ->
             {:ok, %{pollers: pollers}} = TemporalEx.describe_task_queue(client, queue)
             Enum.map(pollers, & &1.identity) == [Worker.identity()]
           end)

    Task.await(worker)
  end

  test ":namespace overrides the client's on every top-level function",
       %{client: client, queue: queue} do
    opts = [namespace: "nope"]
    start_opts = [id: unique("workflow"), task_queue: queue] ++ opts
    action = [workflow_type: "Wf", workflow_id: "w", task_queue: queue]

    for {name, result} <- [
          start_workflow: TemporalEx.start_workflow(client, "Wf", [], start_opts),
          signal_with_start: TemporalEx.signal_with_start(client, "Wf", [], "s", [], start_opts),
          list_workflows: TemporalEx.list_workflows(client, "", opts),
          count_workflows: TemporalEx.count_workflows(client, "", opts),
          create_schedule: TemporalEx.create_schedule(client, "s", [action: action] ++ opts),
          list_schedules: TemporalEx.list_schedules(client, opts),
          describe_task_queue: TemporalEx.describe_task_queue(client, queue, opts)
        ] do
      assert {^name, {:error, %Error.NamespaceNotFound{namespace: "nope"}}} = {name, result}
    end
  end
end
