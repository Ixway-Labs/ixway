defmodule Ixway.Pricing.Counterfactual do
  @moduledoc """
  Always-on counterfactual re-pricing against the declared baseline
  (docs/architecture.md#purpose-and-audiences).

  Methodology v1: re-price the request's *actual measured usage* at the
  baseline model's rates, tier-for-tier — cache reads at the baseline
  cache-read rate, writes at write rates, uncached input at the input rate.
  We never simulate the baseline model's tokenizer; that cross-tokenizer
  approximation is a stated contract term.

  Every result carries its inputs (usage, price-row ids, timestamp) and a
  `methodology_version`, so a methodology correction re-derives history
  instead of mutating it.

  ## Versions

  1. Re-priced at the baseline model's rates with no provider, so only rows
     scoped to no provider applied. On an installation that has run Refresh
     provider pricing every catalogue row is provider-scoped, and such a
     baseline was unpriced.
  2. Used by `Ixway.Billing.Captured` for a baseline from an approved
     agreement, not by this module.
  3. Re-priced at the rates of the provider the baseline names
     (`Ixway.Gateway.Baseline`'s `backend`), recorded as
     `inputs["baseline_backend"]`. A baseline that names no provider still
     reads only unscoped rows.
  4. The requested basis (ADR-0270, `Ixway.Pricing.BaselineBasis`): the
     request is re-priced at the model its client asked for, or at the
     declared baseline standing in for it. Each row records which in
     `inputs["baseline_basis"]` (`requested` or `declared_fallback`), the
     model asked for in `inputs["requested_model"]`, and why a fallback or an
     unpriced baseline was chosen in `inputs["fallback_reason"]` or
     `inputs["unpriced_reason"]`. A version 3 row written in declared mode
     records `inputs["baseline_basis"] = "declared_override"`.
  """

  # Version 3 for the declared baseline, 4 for the requested basis. A row
  # with no basis is a caller from before ADR-0270, which priced at the
  # declared baseline.
  @declared_version 3
  @requested_version 4
  @requested_bases ~w(requested declared_fallback)

  alias Ixway.Pricing

  @type result :: %{
          baseline_model: String.t(),
          baseline_cost_usd: Decimal.t() | nil,
          saving_usd: Decimal.t() | nil,
          unpriced: boolean(),
          methodology_version: pos_integer(),
          inputs: map()
        }

  @doc """
  Computes the counterfactual for one request. Returns nil when no baseline
  is declared — no baseline, no counterfactual, never a guessed one.

  `saving_usd` is `baseline_cost − actual_cost`, present only when both
  sides are priced; an unpriced actual (such as a local Ollama leg) records the
  baseline cost and leaves the saving null rather than implying actual = $0.
  """
  @spec compute(
          baseline :: map() | nil,
          usage :: Pricing.usage() | nil,
          actual_cost_usd :: Decimal.t() | nil,
          at :: DateTime.t()
        ) :: result() | nil
  def compute(baseline, usage, actual_cost_usd, at)

  def compute(nil, _usage, _actual, _at), do: nil

  def compute(%{model: baseline_model} = baseline, usage, actual_cost_usd, at) do
    if in_force?(baseline, at) do
      costing = Pricing.cost(baseline_model, usage, at, Map.get(baseline, :backend))
      result(baseline, costing, usage, actual_cost_usd, at)
    else
      # The baseline declaration postdates this request; record nothing
      # rather than pricing against a baseline that was not yet in force.
      nil
    end
  end

  @doc """
  The unpriced counterfactual for a baseline that is known to have no price,
  such as a routing profile's name: recorded with its inputs, never priced,
  so a wildcard row can never price a name that is not a model.
  """
  @spec unpriced(baseline :: map(), usage :: Pricing.usage() | nil, at :: DateTime.t()) ::
          result()
  def unpriced(%{model: _} = baseline, usage, at) do
    costing = %{cost_usd: nil, unpriced: true, line_items: [], row_ids: []}
    result(baseline, costing, usage, nil, at)
  end

  defp result(%{model: baseline_model} = baseline, costing, usage, actual_cost_usd, at) do
    basis = Map.get(baseline, :basis)

    %{
      baseline_model: baseline_model,
      baseline_cost_usd: costing.cost_usd,
      saving_usd: saving(costing.cost_usd, actual_cost_usd),
      unpriced: costing.unpriced,
      methodology_version:
        if(basis in @requested_bases, do: @requested_version, else: @declared_version),
      inputs:
        %{
          "usage" => usage,
          "at" => DateTime.to_iso8601(at),
          # The baseline *declaration reference* is recorded among the
          # inputs, so a re-declaration re-derives history rather than
          # restating it. Only the model name was recorded, which cannot
          # distinguish two declarations naming the same model.
          "baseline_ref" => Map.get(baseline, :ref),
          "baseline_backend" => Map.get(baseline, :backend),
          "baseline_effective_from" => encode_time(Map.get(baseline, :effective_from)),
          "baseline_cap_usd" => encode_decimal(Map.get(baseline, :monthly_cap_usd)),
          "baseline_cap_tokens" => Map.get(baseline, :monthly_cap_tokens),
          "baseline_row_ids" => Enum.map(costing.row_ids, &encode_id/1),
          "line_items" =>
            Enum.map(costing.line_items, fn item ->
              %{
                "usage_type" => item.usage_type,
                "tokens" => item.tokens,
                "usd_per_million" => Decimal.to_string(item.usd_per_million)
              }
            end)
        }
        |> Map.merge(basis_inputs(baseline))
    }
  end

  # The basis fields exist only on rows that chose a basis (ADR-0270), so a
  # caller from before it records exactly what it always did.
  defp basis_inputs(baseline) do
    for {key, input} <- [
          basis: "baseline_basis",
          requested_model: "requested_model",
          fallback_reason: "fallback_reason",
          unpriced_reason: "unpriced_reason"
        ],
        # Strings only: `Ixway.Gateway.Baseline`'s `basis` is the mode, an atom,
        # and a declaration passed straight in names no row basis.
        value = Map.get(baseline, key),
        is_binary(value),
        into: %{},
        do: {input, value}
  end

  # A declaration prices only the window it was in force for. `effective_to`
  # is what lets a re-declaration close the previous one rather than overwrite
  # it, so history keeps pricing against the baseline both parties had agreed
  # to at the time.
  defp in_force?(baseline, at) do
    from = Map.get(baseline, :effective_from)
    to = Map.get(baseline, :effective_to)

    (is_nil(from) or DateTime.compare(from, at) != :gt) and
      (is_nil(to) or DateTime.compare(to, at) == :gt)
  end

  defp encode_time(nil), do: nil
  defp encode_time(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp encode_decimal(nil), do: nil
  defp encode_decimal(%Decimal{} = value), do: Decimal.to_string(value, :normal)

  defp saving(nil, _actual), do: nil
  defp saving(_baseline, nil), do: nil
  defp saving(baseline_cost, actual_cost), do: Decimal.sub(baseline_cost, actual_cost)

  defp encode_id(<<_::binary-size(16)>> = raw) do
    case Ecto.UUID.load(raw) do
      {:ok, uuid} -> uuid
      :error -> Base.encode16(raw, case: :lower)
    end
  end

  defp encode_id(id) when is_binary(id), do: id
end
