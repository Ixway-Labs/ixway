defmodule Ixway.Billing.Captured do
  @moduledoc """
  Pure baseline calculation from the agreement captured before dispatch.
  The billing evidence is placed inside counterfactual.inputs, already covered
  by the versioned ledger hash. Changing a live setting cannot reprice it.
  """
  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.BillingPolicy

  @doc "Calculates the baseline from the agreement pinned in the routing decision and the recorded usage."
  @spec compute(map(), map() | nil, Decimal.t() | nil) :: map() | nil
  def compute(
        %{routing_decision: %{feature_values: %{billing: agreement}}} = envelope,
        usage,
        actual
      ) do
    body = agreement["body"]
    features = envelope.routing_decision.feature_values
    economics = features[:economics] || %{}

    route =
      Tariffs.key(%{
        backend: to_string(envelope.backend_id),
        model: to_string(envelope.resolved_model)
      })

    tariff = get_in(economics, ["tariffs", route])
    approved = body["actual_tariffs"][route]
    terms = economics["terms"] || %{}

    baseline_terms =
      Map.put(body["baseline_terms"], "request_coverage", terms["request_coverage"] == true)

    baseline = body["baseline"]["body"]["tariff"]

    priced =
      if valid?(agreement, envelope),
        do: Tariff.cost(baseline, usage, baseline_terms),
        else: %{cost_usd: nil}

    approved_actual = approved?(approved, tariff)
    saving = saving(approved_actual, actual, priced.cost_usd)

    %{
      baseline_model: body["baseline"]["body"]["route"]["model"],
      baseline_cost_usd: priced.cost_usd,
      saving_usd: saving,
      unpriced: is_nil(priced.cost_usd),
      methodology_version: 2,
      inputs: %{
        "usage" => usage,
        "at" => DateTime.to_iso8601(envelope.requested_at),
        "baseline_ref" => body["contract_ref"],
        "billing" => %{
          "agreement" => agreement,
          "actual_tariff" => if(approved_actual, do: approved),
          "terms" => terms,
          "baseline_terms" => baseline_terms,
          "pricing_version" => Tariff.version()
        },
        "baseline_breakdown" => Map.get(priced, :breakdown)
      }
    }
  end

  def compute(_, _, _), do: nil

  defp valid?(agreement, envelope) do
    BillingPolicy.active?(agreement["body"], envelope.requested_at) and
      agreement["scope_id"] == BillingPolicy.scope(envelope.key) and
      agreement["body"]["pricing_version"] == Tariff.version()
  end

  defp approved?(nil, _), do: false
  defp approved?(_, nil), do: false
  defp approved?(approved, tariff), do: approved["body"]["tariff"] == tariff
  defp saving(true, %Decimal{} = actual, %Decimal{} = baseline), do: Decimal.sub(baseline, actual)
  defp saving(_, _, _), do: nil

  @doc "Binds settlement facts used for qualification into the hash-protected evidence."
  @spec qualify(map() | nil, map(), map()) :: map() | nil
  def qualify(%{inputs: %{"billing" => _}} = counterfactual, envelope, verdict) do
    put_in(counterfactual, [:inputs, "billing", "observation"], %{
      "request_class" => to_string(verdict.class),
      "interrupted" => envelope.interrupted == true,
      "attempts" => length(envelope.routing_decision.attempts),
      "successful" => envelope.status == :ok
    })
  end

  def qualify(counterfactual, _, _), do: counterfactual

  @doc "Reproduces both sides using the hash-protected captured evidence."
  @spec reproduce(map()) :: {:ok, map()} | {:error, atom()}
  def reproduce(row) do
    billing = get_in(row.counterfactual || %{}, ["inputs", "billing"])

    with %{"agreement" => agreement, "actual_tariff" => actual} when is_map(actual) <- billing,
         true <- billing["pricing_version"] == Tariff.version(),
         true <- get_in(billing, ["observation", "request_class"]) == row.request_class,
         true <- agreement["scope_id"] == row.project_id,
         true <- BillingPolicy.active?(agreement["body"], row.requested_at),
         true <-
           actual["subject"] == Tariffs.key(%{backend: row.backend_id, model: row.resolved_model}),
         true <- agreement["body"]["actual_tariffs"][actual["subject"]] == actual,
         %{unpriced: false, cost_usd: cost} <-
           Tariff.cost(actual["body"]["tariff"], row.usage, billing["terms"]),
         %{unpriced: false, cost_usd: baseline} <-
           Tariff.cost(
             agreement["body"]["baseline"]["body"]["tariff"],
             row.usage,
             billing["baseline_terms"]
           ),
         true <- equal?(cost, row.cost_usd) and equal?(baseline, row.baseline_cost_usd),
         true <- equal?(Decimal.sub(baseline, cost), row.saving_usd) do
      {:ok,
       %{
         cost: cost,
         baseline: baseline,
         saving: Decimal.sub(baseline, cost),
         agreement: agreement
       }}
    else
      _ -> {:error, :unqualified_pricing}
    end
  end

  defp equal?(_, nil), do: false
  defp equal?(a, b), do: Decimal.equal?(a, b)
end
