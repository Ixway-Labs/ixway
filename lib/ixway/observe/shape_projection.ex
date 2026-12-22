defmodule Ixway.Observe.ShapeProjection do
  @moduledoc """
  The projected token impact of each shaping family on *this* deployment's
  recorded traffic — the first of the two numbers beside every toggle.

  The would-compress report, re-read per family over a recent
  window of the priced slice: bytes the family would have touched, bytes it
  would have left, and the saving as a share of that slice's eligible
  bytes. A family the report never saw on this traffic projects nothing,
  and the surface says "no recorded traffic" rather than 0%.

  Off the request path; the settings page computes it in a task so the
  page renders before the estimator has walked the window.
  """

  alias Ixway.Observe.WouldCompress

  @default_days 14

  @type projection :: %{
          family: atom(),
          bytes_before: non_neg_integer(),
          bytes_after: non_neg_integer(),
          saving_pct: float(),
          share_of_eligible_pct: float(),
          resends: non_neg_integer()
        }

  @type t :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          eligible_bytes: non_neg_integer(),
          tokens_saved_tier_weighted: non_neg_integer(),
          families: %{atom() => projection()}
        }

  @doc "Per-family projections over the last `days` of priced traffic."
  @spec per_family(days :: pos_integer()) :: t()
  def per_family(days \\ @default_days) do
    to = DateTime.utc_now()
    from = DateTime.add(to, -days * 86_400, :second)
    report = WouldCompress.report(from, to)

    priced = Enum.find(report.slices, &(&1.slice == :priced)) || empty_slice()
    eligible = priced.bytes_before

    families =
      Map.new(priced.families, fn {family, totals} ->
        saved = totals.bytes_before - totals.bytes_after

        {family,
         %{
           family: family,
           bytes_before: totals.bytes_before,
           bytes_after: totals.bytes_after,
           saving_pct: pct(saved, totals.bytes_before),
           share_of_eligible_pct: pct(saved, eligible),
           resends: totals.resends
         }}
      end)

    %{
      from: from,
      to: to,
      eligible_bytes: eligible,
      tokens_saved_tier_weighted: priced.tokens_saved_tier_weighted,
      families: families
    }
  end

  defp pct(_part, 0), do: 0.0
  defp pct(part, whole), do: Float.round(part * 100 / whole, 2)

  defp empty_slice do
    %{bytes_before: 0, bytes_after: 0, tokens_saved_tier_weighted: 0, families: %{}}
  end
end
