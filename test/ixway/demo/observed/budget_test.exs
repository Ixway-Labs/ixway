defmodule Ixway.Demo.Observed.BudgetTest do
  use ExUnit.Case, async: true
  alias Ixway.Demo.Observed.{Budget, Journal, Rehearsal}

  setup do
    root = Path.join(System.tmp_dir!(), "observed-budget-#{Ecto.UUID.generate()}")
    on_exit(fn -> File.rm_rf!(root) end)
    journal = start_supervised!({Journal, root: root})
    %{journal: journal, root: root}
  end

  test "racing workload and analysis share one durable in-flight slot", %{journal: journal} do
    assert :ok = Budget.configure(journal, Rehearsal.limits())

    replies =
      ["workload", "analysis"]
      |> Task.async_stream(fn lane -> Budget.reserve(journal, lane, lane, 12) end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(replies, &match?({:ok, _}, &1)) == 1
    assert {:error, :concurrency} in replies
    assert length(Journal.snapshot(journal)["budget"]["reservations"]) == 1
  end

  test "restart keeps ambiguity, exposure and occurrence counters", %{
    journal: journal,
    root: root
  } do
    limits =
      Map.merge(Rehearsal.limits(), %{"total_microdollars" => 800_000, "occurrence_requests" => 1})

    assert :ok = Budget.configure(journal, limits)
    {:ok, id} = Budget.reserve(journal, "workload", "H01", 10)
    assert :ok = Budget.stop(journal)
    assert {:error, :ambiguous_requests} = Budget.resume(journal)
    stop_supervised!(Journal)
    resumed = start_supervised!({Journal, root: root})
    assert :ok = Budget.configure(resumed, limits)
    assert {:error, :admission_stopped} = Budget.reserve(resumed, "analysis", "analysis", 10)

    assert :ok =
             Budget.settle(resumed, id, %{
               "http_status" => 500,
               "gateway_request_id" => "retained-failure"
             })

    assert :ok = Budget.resume(resumed)
    assert {:error, :occurrence_requests} = Budget.reserve(resumed, "workload", "H01", 10)
    {:ok, second} = Budget.reserve(resumed, "analysis", "analysis", 10)
    Budget.settle(resumed, second, %{"http_status" => 200})
    assert {:error, :exposure} = Budget.reserve(resumed, "workload", "H02", 10)
    assert length(Journal.snapshot(resumed)["budget"]["reservations"]) == 2
  end

  test "unknown pricing, bytes and changed budgets refuse admission", %{journal: journal} do
    limits = Map.put(Rehearsal.limits(), "request_microdollars", nil)
    assert :ok = Budget.configure(journal, limits)
    assert {:error, :unbounded_price} = Budget.reserve(journal, "workload", "H01", 1)
    assert {:error, :budget_mismatch} = Budget.configure(journal, Rehearsal.limits())
  end

  test "corrupt durable tail refuses recovery without deleting evidence", %{
    journal: _journal,
    root: root
  } do
    stop_supervised!(Journal)
    File.write!(Path.join(root, "journal.jsonl"), "partial admission")
    Process.flag(:trap_exit, true)
    assert {:error, :torn_journal_requires_reconciliation} = Journal.start_link(root: root)
    assert File.read!(Path.join(root, "journal.jsonl")) == "partial admission"
  end
end
