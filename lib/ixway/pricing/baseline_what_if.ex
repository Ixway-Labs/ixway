defmodule Ixway.Pricing.BaselineWhatIf do
  @moduledoc """
  Settings › Model Pricing › Baseline's what-if: recent recorded usage re-priced
  at a baseline, the one in force and a draft side by side, so a change can
  be judged before it is saved.

  Read-only. It changes nothing already settled: a settled request keeps the
  baseline it was priced against (ADR-0017). It re-prices each request's
  recorded usage at the baseline's rates now, meter for meter, the way
  `Ixway.Pricing.Counterfactual` does, at most `#{20_000}` of the most recent
  requests in the window.
  """

  import Ecto.Query

  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing
  alias Ixway.Repo

  @limit 20_000

  @type result :: %{
          requests: non_neg_integer(),
          baseline_cost: Decimal.t() | nil,
          saving: Decimal.t() | nil,
          with_saving: non_neg_integer(),
          baseline_unpriced: non_neg_integer()
        }

  @doc """
  Each baseline (`%{model:, backend:}`, or `nil` for none) applied to the
  requests since `since`. Also returns whether the window held more requests
  than were read.
  """
  @spec compare([map() | nil], since :: DateTime.t()) :: {[result() | nil], boolean()}
  def compare(baselines, since) do
    rows =
      Repo.all(
        from r in RequestRecord,
          where: r.requested_at >= ^since,
          order_by: [desc: r.requested_at],
          limit: ^(@limit + 1),
          select: %{usage: r.usage, cost: r.cost_usd, unpriced: r.unpriced}
      )

    {rows, truncated?} =
      if length(rows) > @limit, do: {Enum.take(rows, @limit), true}, else: {rows, false}

    now = DateTime.utc_now()
    {Enum.map(baselines, &apply_baseline(&1, rows, now)), truncated?}
  end

  defp apply_baseline(nil, _rows, _now), do: nil

  defp apply_baseline(%{model: model} = baseline, rows, now) do
    backend = Map.get(baseline, :backend)

    Enum.reduce(
      rows,
      %{requests: 0, baseline_cost: nil, saving: nil, with_saving: 0, baseline_unpriced: 0},
      fn row, acc ->
        costing = Pricing.cost(model, row.usage, now, backend)
        acc = %{acc | requests: acc.requests + 1}

        cond do
          costing.unpriced ->
            %{acc | baseline_unpriced: acc.baseline_unpriced + 1}

          row.unpriced or is_nil(row.cost) ->
            %{acc | baseline_cost: add(acc.baseline_cost, costing.cost_usd)}

          true ->
            %{
              acc
              | baseline_cost: add(acc.baseline_cost, costing.cost_usd),
                saving: add(acc.saving, Decimal.sub(costing.cost_usd, row.cost)),
                with_saving: acc.with_saving + 1
            }
        end
      end
    )
  end

  defp add(nil, value), do: value
  defp add(sum, value), do: Decimal.add(sum, value)
end
