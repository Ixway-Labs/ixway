defmodule Ixway.LocalInference.TaskEconomicsTest do
  use ExUnit.Case, async: true
  alias Ixway.LocalInference.TaskEconomics

  defp run,
    do: %{
      payload: %{"split" => "development"},
      outcomes: %{
        "cases" => %{"dev-a" => %{"state" => "passed"}, "dev-b" => %{"state" => "unknown"}}
      }
    }

  defp charge,
    do: %{
      cost_usd: Decimal.new("0.02"),
      cost_basis: "route_tariff",
      unpriced: false,
      status: "ok",
      interrupted: false
    }

  test "unpriced and missing work cannot become a zero total or a completed task" do
    report =
      TaskEconomics.summarize(run(), [charge(), %{charge() | unpriced: true, cost_usd: nil}], 3)

    assert report.offered_tasks == 2 and report.reported_passed_tasks == 1
    assert report.missing_request_records == 1 and report.unknown_or_unpriced_requests == 2
    assert report.known_subtotal_usd == "0.02"
    assert report.total_usd == nil and report.cost_per_reported_passed_task_usd == nil
    assert report.basis_coverage == %{tariff: 1, unpriced: 1}
  end

  test "failed local requests remain charged and explicit tariffs remain independently valid" do
    report = TaskEconomics.summarize(run(), [charge(), %{charge() | status: "error"}], 2)
    assert report.total_usd == "0.04" and report.failed_request_known_usd == "0.02"
    assert report.cost_per_reported_passed_task_usd == "0.04"
    assert report.physical_hardware_cost == :unpriced_without_qualified_allocation_and_power
    assert report.invoice_reconciliation == :not_performed
  end
end
