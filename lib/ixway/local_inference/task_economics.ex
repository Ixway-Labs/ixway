defmodule Ixway.LocalInference.TaskEconomics do
  @moduledoc "Recorded finite-trial costs, with all offered tasks and incomplete ledger coverage retained."
  alias Ixway.LocalInference.Helper

  @doc "Reports trial costs across all offered tasks and preserves gaps in request accounting."
  @spec summarize(map(), [map()], non_neg_integer()) :: map()
  def summarize(run, rows, expected_requests) do
    offered = length(Helper.cases(run.payload["split"]))
    outcomes = Map.values(run.outcomes["cases"] || %{})
    completed = Enum.count(outcomes, &(&1["state"] == "passed"))
    priced = Enum.filter(rows, &(not &1.unpriced and is_struct(&1.cost_usd, Decimal)))
    known = subtotal(priced)
    missing = max(expected_requests - length(rows), 0)
    unknown = length(rows) - length(priced) + missing
    total = if unknown == 0 and expected_requests > 0, do: known
    failed = Enum.filter(priced, &(&1.status != "ok" or &1.interrupted))

    %{
      offered_tasks: offered,
      reported_passed_tasks: completed,
      unfinished_or_failed_tasks: offered - completed,
      request_records: length(rows),
      missing_request_records: missing,
      unknown_or_unpriced_requests: unknown,
      basis_coverage: Enum.frequencies_by(rows, &basis/1),
      known_subtotal_usd: decimal(known),
      total_usd: decimal(total),
      failed_request_known_usd: decimal(subtotal(failed)),
      cost_per_reported_passed_task_usd:
        if(total && completed > 0, do: total |> Decimal.div(Decimal.new(completed)) |> decimal()),
      artifact_status: :recorded_outcome_not_revalidated,
      rescue: :not_permitted_by_local_trial,
      judge_compute: :not_permitted_by_local_trial,
      attempt_cost_coverage: :not_independently_reconciled,
      physical_hardware_cost: :unpriced_without_qualified_allocation_and_power,
      invoice_reconciliation: :not_performed
    }
  end

  defp basis(%{unpriced: true}), do: :unpriced
  defp basis(%{cost_usd: nil}), do: :unknown

  defp basis(%{cost_basis: basis}) when basis in ["route_tariff", "system_one_declared"],
    do: :tariff

  defp basis(_), do: :calculated_or_estimated
  defp subtotal([]), do: nil
  defp subtotal(rows), do: Enum.reduce(rows, Decimal.new(0), &Decimal.add(&1.cost_usd, &2))
  defp decimal(nil), do: nil
  defp decimal(value), do: Decimal.to_string(value)
end
