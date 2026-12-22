defmodule Ixway.Operator.MaintenanceOperationsTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO
  import Ixway.SystemOneCampaignFixtures

  alias Ixway.{ExtractStubBackend, IntelStubEmbedder}
  alias Ixway.Observe.{Derive, Extract}
  alias Ixway.Operator.{Operation, Operations, OperationWorker}
  alias Mix.Tasks.Ixway.Extract, as: ExtractTask
  alias Mix.Tasks.Ixway.Intel, as: IntelTask
  alias Mix.Tasks.Ixway.Latency.Eval, as: LatencyEval

  setup do
    for key <- [Extract, Ixway.Intel] do
      prior = Application.fetch_env(:ixway, key)
      Application.delete_env(:ixway, key)

      on_exit(fn ->
        case prior do
          {:ok, value} -> Application.put_env(:ixway, key, value)
          :error -> Application.delete_env(:ixway, key)
        end
      end)
    end

    :ok
  end

  test "invalid repair scopes and malformed controls never create an operation or job" do
    for params <- [
          %{scope: "request", value: "not-a-uuid"},
          %{scope: "session", value: ""},
          %{scope: "stale", value: "extra"},
          %{scope: "since", value: "yesterday"},
          %{scope: "since", value: nil},
          %{scope: "undelivered", value: "extra"},
          %{limit: "5more"},
          %{limit: -1},
          %{limit: 3.5},
          %{dry_run: "maybe"}
        ] do
      assert {:error, :invalid_params} =
               Operations.request("reingest", Map.put(params, :confirmation, "reingest"))
    end

    assert Repo.aggregate(Operation, :count) == 0
    refute_enqueued(worker: OperationWorker)
  end

  test "a preview counts only the chosen scope and a repair enqueues just the selected request" do
    ctx = setup_campaign()
    now = DateTime.utc_now()

    older = request(ctx, "shared", %{requested_at: DateTime.add(now, -600), derived_at: now})
    newer = request(ctx, "shared", %{requested_at: now})

    for {row, version} <- [{older, 0}, {newer, Derive.derive_version()}] do
      assert {1, _} =
               Repo.update_all(
                 from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(row.id)),
                 set: [derive_version: version]
               )
    end

    for {scope, value, count} <- [
          {"undelivered", nil, 1},
          {"session", "shared", 2},
          {"session", "absent", 0},
          {"request", older.id, 1},
          {"stale", nil, 1},
          {"since", DateTime.to_iso8601(now), 1},
          {"since", now |> DateTime.add(-86_400) |> DateTime.to_date() |> Date.to_iso8601(), 2}
        ] do
      result = perform("reingest", %{scope: scope, value: value, dry_run: "on"})

      assert %{"scope" => ^scope, "requests" => ^count, "enqueued" => 0, "dry_run" => true} =
               result
    end

    refute_enqueued(worker: Derive)

    assert %{"requests" => 1, "enqueued" => 1} =
             perform("reingest", %{scope: "session", value: "shared", limit: "1"})

    assert_enqueued(worker: Derive, args: %{request_id: older.id})
    refute_enqueued(worker: Derive, args: %{request_id: newer.id})
  end

  test "turn and session extraction use independent controls and dry runs stay local" do
    assert failed("extract", %{}) == "extraction_off"
    assert capture_io(fn -> ExtractTask.run([]) end) =~ "extraction is off"
    Application.put_env(:ixway, Extract, backend: ExtractStubBackend, session_tier: false)
    assert failed("extract", %{sessions: true}) == "session_tier_off"
    assert capture_io(fn -> ExtractTask.run(["--sessions"]) end) =~ "session tier is off"

    assert %{"eligible_turns" => 0, "selected_calls" => 0, "enqueued" => 0} =
             perform("extract", %{dry_run: true})

    assert capture_io(fn -> ExtractTask.run(["--dry-run"]) end) =~ "0 extraction-eligible"

    assert capture_io(fn -> ExtractTask.run(["--limit", "1"]) end) =~
             "enqueued 0 turn(s) and 0 call(s)"

    Application.put_env(:ixway, Extract, backend: ExtractStubBackend, session_tier: true)

    assert %{"settled_sessions" => 0, "unlabeled_digests" => 0, "enqueued" => 0} =
             perform("extract", %{sessions: "1", dry_run: true})

    assert capture_io(fn -> ExtractTask.run(~w(--sessions --dry-run)) end) =~
             "0 distinct digest(s)"

    assert capture_io(fn -> ExtractTask.run(["--sessions"]) end) =~ "enqueued 0 session(s)"
    assert capture_io(fn -> ExtractTask.run(["--relink-outputs"]) end) =~ "0 link(s) written"
    assert ExtractStubBackend.calls() == 0
  end

  test "missing intelligence and insufficient history have distinct results" do
    assert failed("intel_backfill", %{}) == "intel_off"
    assert failed("intel_eval", %{}) == "intel_off"
    assert capture_io(:stderr, fn -> IntelTask.run([]) end) =~ "Nothing enqueued"
    assert capture_io(:stderr, fn -> IntelTask.Eval.run([]) end) =~ "No intel embedder"

    Application.put_env(:ixway, Ixway.Intel, embedder: IntelStubEmbedder)
    assert %{"status" => "insufficient", "train" => 0, "test" => 0} = perform("intel_eval", %{})
    assert capture_io(:stderr, fn -> IntelTask.Eval.run([]) end) =~ "Corpus too small"

    assert %{"enqueued" => 0, "eligible" => 0, "cluster" => nil} =
             perform("intel_backfill", %{limit: "1", dry_run: true, cluster: true})

    assert %{"cluster" => %{"status" => "insufficient", "count" => 0}} =
             perform("intel_backfill", %{cluster: "true"})

    assert capture_io(fn -> IntelTask.run(["--dry-run"]) end) =~ "Dry run"
    assert capture_io(fn -> IntelTask.run(["--cluster"]) end) =~ "Skipped clustering"
    assert capture_io(fn -> LatencyEval.run([]) end) =~ "No backend"
    assert %{"backends" => [], "count" => 0} = perform("latency_eval", %{})
  end

  test "repair operations require confirmation and retain structured results" do
    assert {:error, :confirmation_required} = Operations.request("tool_call_digests", %{})

    assert %{"visited" => 0, "inputs" => 0, "results" => 0, "dry_run" => true} =
             perform("tool_call_digests", %{limit: "2", dry_run: true})

    assert {:error, :confirmation_required} = Operations.request("rollups_rebuild", %{})
    assert %{"rebuilt" => true} = perform("rollups_rebuild", %{})
  end

  defp perform(kind, args) do
    assert %Operation{status: "succeeded", result: result} = execute(kind, args)
    result
  end

  defp failed(kind, args) do
    assert %Operation{status: "failed", error_code: code, result: nil} = execute(kind, args)
    code
  end

  defp execute(kind, args) do
    assert {:ok, operation} = Operations.request(kind, Map.put(args, :confirmation, kind))
    assert_enqueued(worker: OperationWorker, args: %{operation_id: operation.id})
    assert :ok = Operations.perform(operation.id)
    Repo.get!(Operation, operation.id)
  end
end
