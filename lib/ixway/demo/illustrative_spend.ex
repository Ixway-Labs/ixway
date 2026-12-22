defmodule Ixway.Demo.IllustrativeSpend do
  @moduledoc """
  Pure, illustrative finance over actual replay ledger rows.

  Pass rows carrying `resolved_model` and the stored `usage` map. No prices or
  settled costs are written. Rates are invented USD per million scripted tokens,
  not a provider quote, invoice or savings claim. Input counts exclude cache
  tokens; cache reads and 5-minute writes are separate usage buckets. One-hour
  cache writes and inclusive input counts are unsupported. Missing counts or
  unknown models are uncovered, with a nil amount rather than a zero fallback.
  """

  @version "larkspur-fictional-usd-v2"

  @doc "Returns the fictional model rates used to illustrate spend on replayed requests."
  @spec rate_card() :: map()
  def rate_card do
    %{
      version: @version,
      currency: "USD",
      basis: "illustrative fictional USD per million scripted tokens",
      buckets: ~w(input_tokens output_tokens cache_read_tokens cache_write_5m_tokens),
      models: %{
        "ixway-demo/efficient-v2" => rates("1", "4", "0.1", "1.25"),
        "ixway-demo/capable-v2" => rates("3", "12", "0.3", "3.75")
      }
    }
  end

  @doc "Reconciles illustrative coverage and underlying ledger pricing without changing either."
  @spec compute(rows :: [map()]) :: map()
  def compute(rows) when is_list(rows) do
    card = rate_card()
    entries = Enum.map(rows, &entry(&1, card.models))
    covered = Enum.filter(entries, & &1.covered)

    %{
      label: "Illustrative fictional spend — scripted usage, not provider charges",
      rate_card: card,
      requests: length(entries),
      covered_requests: length(covered),
      uncovered_requests: length(entries) - length(covered),
      ledger_pricing:
        Enum.frequencies_by(rows, fn row ->
          case Map.get(row, :unpriced) do
            true -> :unpriced
            false -> :priced
            nil -> :unknown
          end
        end),
      illustrative_usd:
        if(covered == [],
          do: nil,
          else: Enum.reduce(covered, Decimal.new(0), &Decimal.add(&1.illustrative_usd, &2))
        ),
      entries: entries,
      assumptions:
        "Only fully counted requests on this fictional rate card contribute; partial coverage is disclosed. Ledger costs remain UNPRICED."
    }
  end

  defp entry(row, models) do
    model = Map.get(row, :resolved_model)
    usage = Map.get(row, :usage) || %{}

    counts =
      Enum.map(
        ~w(input_tokens output_tokens cache_read_tokens cache_write_5m_tokens),
        &Map.get(usage, &1)
      )

    base = %{request_id: Map.get(row, :id), model: model, covered: false, illustrative_usd: nil}

    case Map.fetch(models, model) do
      {:ok, rates} ->
        if supported_usage?(usage, counts) do
          amount = amount(counts, rates)

          Map.merge(base, %{covered: true, illustrative_usd: amount, reason: nil})
        else
          Map.put(base, :reason, :missing_invalid_or_unsupported_usage)
        end

      :error ->
        Map.put(base, :reason, :model_not_on_fictional_rate_card)
    end
  end

  defp supported_usage?(usage, counts) do
    Enum.all?(counts, &valid_count?/1) and usage["input_includes_cached"] == false and
      usage["cache_write_1h_tokens"] in [nil, 0] and usage["cache_write_tokens"] in [nil, 0] and
      usage["usage_complete"] != false
  end

  defp valid_count?(count), do: is_integer(count) and count >= 0

  defp amount(counts, rates) do
    Enum.zip(counts, rates)
    |> Enum.reduce(Decimal.new(0), fn {count, rate}, sum ->
      Decimal.add(sum, Decimal.mult(Decimal.new(count), rate))
    end)
    |> Decimal.div(Decimal.new(1_000_000))
  end

  defp rates(input, output, read, write),
    do: Enum.map([input, output, read, write], &Decimal.new/1)
end
