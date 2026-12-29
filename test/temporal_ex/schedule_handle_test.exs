defmodule TemporalEx.ScheduleHandleTest do
  use ExUnit.Case, async: true

  import TemporalEx.Test.Live

  alias TemporalEx.{Error, ScheduleHandle}

  @moduletag :temporal

  setup do
    client = connect()
    id = unique("schedule")
    action = [workflow_type: "Wf", workflow_id: id, task_queue: unique("queue"), run_timeout: 60]

    {:ok, handle} =
      TemporalEx.create_schedule(client, id,
        spec: [intervals: [[every: 3600]]],
        action: action,
        policies: [overlap_policy: :buffer_one],
        state: [notes: "as created"],
        memo: %{team: "core"},
        search_attributes: %{"TemporalChangeVersion" => ["v1"]}
      )

    # The test's client is gone by then.
    on_exit(fn -> ScheduleHandle.delete(%{handle | client: connect()}) end)

    %{handle: handle, action: action}
  end

  test "creating it again is ScheduleAlreadyExists", %{handle: handle, action: action} do
    %{client: client, schedule_id: id} = handle

    assert {:error, %Error.ScheduleAlreadyExists{schedule_id: ^id}} =
             TemporalEx.create_schedule(client, id, action: action)
  end

  test "create_schedule/3 stores what it is given", %{handle: handle, action: action} do
    description = describe(handle)
    schedule = description.schedule

    assert [%{interval: %{seconds: 3600}}] = schedule.spec.interval
    assert schedule.policies.overlap_policy == :SCHEDULE_OVERLAP_POLICY_BUFFER_ONE
    assert %{paused: false, notes: "as created"} = schedule.state
    assert {:start_workflow, workflow} = schedule.action.action
    assert workflow.task_queue.name == action[:task_queue]
    assert description.memo.fields["team"].data == ~s("core")
    assert search_attribute(handle, "TemporalChangeVersion") == ~s(["v1"])
  end

  test "pause and unpause work without a note", %{handle: handle} do
    for blank <- [[], [note: nil], [note: ""]] do
      assert :ok = ScheduleHandle.pause(handle, blank)
      assert %{paused: true, notes: "paused"} = describe(handle).schedule.state

      assert :ok = ScheduleHandle.unpause(handle, blank)
      assert %{paused: false, notes: "unpaused"} = describe(handle).schedule.state
    end

    assert :ok = ScheduleHandle.pause(handle, note: "maintenance")
    assert %{paused: true, notes: "maintenance"} = describe(handle).schedule.state
  end

  test "trigger starts the workflow", %{handle: handle} do
    assert :ok = ScheduleHandle.trigger(handle, overlap_policy: :allow_all)
    assert eventually(fn -> describe(handle).info.action_count == 1 end)
  end

  test "patch backfills", %{handle: handle} do
    from = ~U[2026-01-01 00:00:00Z]

    assert :ok =
             ScheduleHandle.patch(handle,
               backfill: [
                 [
                   start_time: from,
                   end_time: DateTime.add(from, 1, :hour),
                   overlap_policy: :allow_all
                 ]
               ]
             )

    assert eventually(fn -> describe(handle).info.action_count >= 1 end)
  end

  test "update replaces the definition and keeps what it leaves out beside it",
       %{handle: handle, action: action} do
    :ok = ScheduleHandle.pause(handle)
    schedule = [spec: [intervals: [[every: 60]]], action: action]

    assert :ok = ScheduleHandle.update(handle, schedule: schedule)

    description = describe(handle)
    assert [%{interval: %{seconds: 60}}] = description.schedule.spec.interval
    assert description.schedule.state.paused == false
    assert description.memo.fields["team"].data == ~s("core")
    assert search_attribute(handle, "TemporalChangeVersion") == ~s(["v1"])
  end

  test "update sets and clears custom search attributes", %{handle: handle, action: action} do
    register_search_attribute("ElixirClientTest")

    update = fn search_attributes ->
      ScheduleHandle.update(handle,
        schedule: [action: action],
        search_attributes: search_attributes
      )
    end

    # A new attribute takes the server a moment.
    assert eventually(fn -> update.(%{"ElixirClientTest" => "x"}) == :ok end)
    assert eventually(fn -> search_attribute(handle, "ElixirClientTest") == ~s("x") end)

    assert :ok = update.(nil)
    assert search_attribute(handle, "ElixirClientTest") == ~s("x")

    assert :ok = update.(%{})
    assert eventually(fn -> search_attribute(handle, "ElixirClientTest") == nil end)
  end

  test "delete removes it", %{handle: handle} do
    assert :ok = ScheduleHandle.delete(handle)

    assert {:error, %Error.ScheduleNotFound{schedule_id: id}} = ScheduleHandle.describe(handle)
    assert id == handle.schedule_id
  end

  test "an unknown schedule is ScheduleNotFound even with 'namespace' in its ID",
       %{handle: handle} do
    unknown = TemporalEx.get_schedule_handle(handle.client, unique("sync namespace"))
    assert {:error, %Error.ScheduleNotFound{}} = ScheduleHandle.describe(unknown)
  end

  defp describe(handle) do
    {:ok, description} = ScheduleHandle.describe(handle)
    description
  end

  defp search_attribute(handle, name) do
    case describe(handle).search_attributes do
      %{indexed_fields: %{^name => payload}} -> payload.data
      _ -> nil
    end
  end
end
