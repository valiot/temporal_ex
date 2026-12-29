defmodule TemporalEx.ErrorTest do
  use ExUnit.Case, async: true

  alias TemporalEx.Error

  alias Temporal.Api.Errordetails.V1.{
    NamespaceNotFoundFailure,
    NotFoundFailure,
    QueryFailedFailure,
    WorkflowExecutionAlreadyStartedFailure
  }

  # ── Helpers ─────────────────────────────────────────────────────────

  defp detail(message), do: Protobuf.Any.pack(message)

  # ── Detail-driven classification (most authoritative) ───────────────

  describe "from_rpc_error/2 — error details" do
    test "WorkflowExecutionAlreadyStartedFailure → WorkflowAlreadyStarted with the run's ID" do
      error =
        Error.from_rpc_error(
          %{
            status: 6,
            message: "already started",
            details: [detail(%WorkflowExecutionAlreadyStartedFailure{run_id: "run-1"})]
          },
          context: :workflow,
          workflow_id: "wf-1"
        )

      assert error == %Error.WorkflowAlreadyStarted{
               workflow_id: "wf-1",
               run_id: "run-1",
               message: "already started"
             }
    end

    test "NamespaceNotFoundFailure → NamespaceNotFound with the namespace" do
      error =
        Error.from_rpc_error(%{
          status: 5,
          message: "namespace missing",
          details: [detail(%NamespaceNotFoundFailure{namespace: "nope"})]
        })

      assert error == %Error.NamespaceNotFound{namespace: "nope", message: "namespace missing"}
    end

    # Temporal reports it as INVALID_ARGUMENT.
    test "QueryFailedFailure → QueryFailed" do
      error =
        Error.from_rpc_error(%{
          status: 3,
          message: "query exploded",
          details: [detail(%QueryFailedFailure{})]
        })

      assert %Error.QueryFailed{message: "query exploded"} = error
    end

    test "are kept in an RPCError, whatever the status" do
      details = [detail(%NotFoundFailure{})]

      for status <- [3, 5, 7, 8, 9, 14] do
        error = Error.from_rpc_error(%{status: status, message: "m", details: details})
        assert %Error.RPCError{details: ^details} = error
      end

      assert %Error.RPCError{details: nil} = Error.from_rpc_error(%{status: 8, message: "m"})
    end

    # What Temporal sends for a duplicate schedule.
    test "WorkflowExecutionAlreadyStartedFailure about a schedule → ScheduleAlreadyExists" do
      error =
        Error.from_rpc_error(
          %{
            status: 6,
            message: "already started",
            details: [detail(%WorkflowExecutionAlreadyStartedFailure{})]
          },
          context: :schedule,
          schedule_id: "s-1"
        )

      assert error == %Error.ScheduleAlreadyExists{schedule_id: "s-1", message: "already started"}
    end
  end

  # ── Context-driven disambiguation ───────────────────────────────────

  describe "from_rpc_error/2 — :workflow context" do
    test "ALREADY_EXISTS → WorkflowAlreadyStarted" do
      error = Error.from_rpc_error(%{status: 6, message: "already started"}, context: :workflow)
      assert %Error.WorkflowAlreadyStarted{message: "already started"} = error
    end

    test "NOT_FOUND → WorkflowNotFound with the IDs asked for" do
      error =
        Error.from_rpc_error(%{status: 5, message: "not found"},
          context: :workflow,
          workflow_id: "wf-1",
          run_id: "run-1"
        )

      assert error == %Error.WorkflowNotFound{
               workflow_id: "wf-1",
               run_id: "run-1",
               message: "not found"
             }
    end

    test "does not misclassify as schedule when workflow id contains 'schedule'" do
      # Regression: previously `message =~ ~r/schedule/i` would misclassify
      # ordinary workflow errors whose ID included the word "schedule".
      error =
        Error.from_rpc_error(
          %{
            status: 6,
            message: "Workflow execution 'daily-schedule-sync' is already running"
          },
          context: :workflow
        )

      assert %Error.WorkflowAlreadyStarted{} = error
    end
  end

  describe "from_rpc_error/2 — :schedule context" do
    @opts [context: :schedule, schedule_id: "s-1"]

    test "ALREADY_EXISTS → ScheduleAlreadyExists" do
      error = Error.from_rpc_error(%{status: 6, message: "already exists"}, @opts)
      assert error == %Error.ScheduleAlreadyExists{schedule_id: "s-1", message: "already exists"}
    end

    test "NOT_FOUND → ScheduleNotFound" do
      error = Error.from_rpc_error(%{status: 5, message: "not found"}, @opts)
      assert error == %Error.ScheduleNotFound{schedule_id: "s-1", message: "not found"}
    end
  end

  # ── Namespace fallback when typed details are stripped ──────────────

  describe "from_rpc_error/2 — NOT_FOUND namespace fallback" do
    # When the `grpc-status-details-bin` trailer is stripped by an
    # intermediary (proxy re-serialization, gRPC-Web bridge, gRPC-to-JSON
    # gateway, etc.) the typed failure detail is missing. Because every
    # workflow/schedule RPC carries a namespace, a missing namespace
    # surfaces as status 5 on any call and must not be silently
    # reclassified as a workflow or schedule not-found.
    test "message mentioning 'namespace' beats :workflow context" do
      error =
        Error.from_rpc_error(
          %{status: 5, message: "Namespace 'prod' not found."},
          context: :workflow,
          namespace: "prod"
        )

      assert error == %Error.NamespaceNotFound{
               namespace: "prod",
               message: "Namespace 'prod' not found."
             }
    end

    test "message mentioning 'namespace' beats :schedule context" do
      error =
        Error.from_rpc_error(
          %{status: 5, message: "Namespace 'prod' not found."},
          context: :schedule
        )

      assert %Error.NamespaceNotFound{} = error
    end

    test "typed NamespaceNotFoundFailure detail still wins over context" do
      error =
        Error.from_rpc_error(
          %{
            status: 5,
            message: "not found",
            details: [detail(%NamespaceNotFoundFailure{})]
          },
          context: :workflow
        )

      assert %Error.NamespaceNotFound{} = error
    end

    # The server quotes the ID it was asked for.
    test "a 'namespace' in the workflow ID is not a missing namespace" do
      message = "workflow not found for ID: sync-namespace-7"

      for details <- [[], [detail(%NotFoundFailure{})]] do
        error =
          Error.from_rpc_error(%{status: 5, message: message, details: details},
            context: :workflow
          )

        assert %Error.WorkflowNotFound{} = error
      end
    end

    test "context still wins when message does not mention namespace" do
      error =
        Error.from_rpc_error(
          %{status: 5, message: "workflow execution not found"},
          context: :workflow
        )

      assert %Error.WorkflowNotFound{} = error
    end
  end

  # ── No context, no details — generic fallbacks ──────────────────────

  describe "from_rpc_error/2 — no context, no details" do
    test "ALREADY_EXISTS → generic RPCError (no more guessing from message)" do
      error = Error.from_rpc_error(%{status: 6, message: "already exists"})
      assert %Error.RPCError{code: :already_exists, message: "already exists"} = error
    end

    test "NOT_FOUND → generic RPCError" do
      error = Error.from_rpc_error(%{status: 5, message: "not found"})
      assert %Error.RPCError{code: :not_found, message: "not found"} = error
    end

    # Temporal's answer to a query on a workflow whose task keeps failing: no
    # query handler ran, so it is not a QueryFailed.
    test "FAILED_PRECONDITION → generic RPCError" do
      message = "Unable to query workflow due to Workflow Task in failed state."
      error = Error.from_rpc_error(%{status: 9, message: message})
      assert %Error.RPCError{code: :failed_precondition, message: ^message} = error
    end

    test "an error without a message has an empty one" do
      for status <- [5, 6, 9, 14] do
        assert %Error.RPCError{message: ""} =
                 Error.from_rpc_error(%{status: status, message: nil})
      end
    end
  end

  # ── Other status codes are context-agnostic ─────────────────────────

  describe "from_rpc_error/2 — mapped status codes" do
    test "INVALID_ARGUMENT (3) → RPCError" do
      error = Error.from_rpc_error(%{status: 3, message: "invalid arg"})
      assert %Error.RPCError{code: :invalid_argument, message: "invalid arg"} = error
    end

    test "PERMISSION_DENIED (7) → RPCError" do
      error = Error.from_rpc_error(%{status: 7, message: "denied"})
      assert %Error.RPCError{code: :permission_denied, message: "denied"} = error
    end

    test "UNAVAILABLE (14) → RPCError" do
      error = Error.from_rpc_error(%{status: 14, message: "server unavailable"})
      assert %Error.RPCError{code: :unavailable, message: "server unavailable"} = error
    end

    test "DEADLINE_EXCEEDED (4) → RPCError" do
      error = Error.from_rpc_error(%{status: 4, message: "deadline exceeded"})
      assert %Error.RPCError{code: :deadline_exceeded, message: "deadline exceeded"} = error
    end

    test "UNAUTHENTICATED (16) → RPCError" do
      error = Error.from_rpc_error(%{status: 16, message: "unauthenticated"})
      assert %Error.RPCError{code: :unauthenticated, message: "unauthenticated"} = error
    end

    test "unknown status code → RPCError with raw code" do
      error = Error.from_rpc_error(%{status: 99, message: "something weird"})
      assert %Error.RPCError{code: 99, message: "something weird"} = error
    end
  end

  # ── Non-RPC-struct error shapes ─────────────────────────────────────

  describe "from_rpc_error/2 — alternative input shapes" do
    test "handles {:error, %{status:, message:}} tuples with context" do
      error =
        Error.from_rpc_error(
          {:error, %{status: 6, message: "already started"}},
          context: :workflow
        )

      assert %Error.WorkflowAlreadyStarted{} = error
    end

    # What Client.rpc/4 returns when it cannot connect.
    test "keeps a plain message as it is" do
      for error <- ["connection failed", {:error, "connection failed"}] do
        assert Error.from_rpc_error(error, context: :workflow) ==
                 %Error.RPCError{code: :unknown, message: "connection failed"}
      end
    end

    test "handles {:error, term} tuples" do
      error = Error.from_rpc_error({:error, :timeout})
      assert %Error.RPCError{code: :unknown, details: :timeout} = error
    end

    test "handles arbitrary terms" do
      error = Error.from_rpc_error(:something_unexpected)
      assert %Error.RPCError{code: :unknown} = error
    end
  end
end
