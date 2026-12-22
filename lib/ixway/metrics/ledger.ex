defmodule Ixway.Metrics.Ledger do
  @moduledoc """
  The priced feed into `Ixway.Metrics`: tokens, spend, savings, and unpriced
  counts, folded from the rows `Ixway.Observe.Writer` has just committed.

  These cannot come from the gateway feed. Usage is extracted from response
  bytes off the request path and pricing happens later still, so at the
  moment a request settles there is no token count and no cost to count —
  only bytes. The ledger row is the first place both exist, and it is also
  the number the dashboard, the reconciliation report, and the savings chain
  agree on, which is the point: `/metrics` and `/spend` must not be two
  different answers to one question.

  Called from the writer's batch side effects, inside its `isolate/2`, so a
  fault here costs a batch's metrics and never a ledger row.

  What follows from the split: spend lags requests by the ingest queue, and
  diverges permanently by whatever `ixway_observe_envelope_dropped_total`
  counts.
  """

  alias Ixway.Metrics

  # `Ixway.Pricing`'s normalized usage shape, string-keyed. Cache writes are
  # summed across their two TTLs rather than exported as two label values:
  # the 5m/1h split is a pricing input, and a metric that made it a label
  # would invite summing tokens that are priced differently.
  @token_kinds [
    {"input", ["input_tokens"]},
    {"output", ["output_tokens"]},
    {"cache_read", ["cache_read_tokens"]},
    {"cache_write", ["cache_write_tokens", "cache_write_5m_tokens", "cache_write_1h_tokens"]},
    {"reasoning", ["reasoning_tokens"]}
  ]

  @doc "Folds a committed writer batch — a list of `{settlement, row}` pairs."
  @spec record_batch([{struct(), map()}]) :: :ok
  def record_batch(inserted) do
    Enum.each(inserted, fn {_settlement, row} -> record_row(row) end)
  end

  @doc "Folds one committed ledger row."
  @spec record_row(map()) :: :ok
  def record_row(row) do
    labels = [
      model: row[:resolved_model] || row[:requested_model] || "unknown",
      backend: row[:backend_id] || "none"
    ]

    Metrics.inc("ixway_ledger_rows_total")

    for {kind, fields} <- @token_kinds, tokens = usage_total(row[:usage], fields), tokens > 0 do
      Metrics.inc("ixway_tokens_total", [{:kind, kind} | labels], tokens)
    end

    add_usd("ixway_spend_usd_total", labels, row[:cost_usd])
    add_usd("ixway_savings_usd_total", labels, row[:saving_usd])

    if row[:unpriced], do: Metrics.inc("ixway_unpriced_requests_total", labels)

    :ok
  end

  defp add_usd(_name, _labels, nil), do: :ok

  defp add_usd(name, labels, %Decimal{} = amount) do
    Metrics.add_micro(name, labels, Decimal.to_float(amount))
  end

  defp add_usd(name, labels, amount) when is_number(amount) do
    Metrics.add_micro(name, labels, amount)
  end

  # A missing count means unknown, never zero (the `Ixway.Pricing` rule), so
  # an absent field contributes nothing rather than a zero observation — a
  # zero would read on a dashboard as "we know it was none".
  defp usage_total(usage, fields) when is_map(usage) do
    Enum.reduce(fields, 0, fn field, sum ->
      case Map.get(usage, field) do
        value when is_integer(value) -> sum + value
        _unknown -> sum
      end
    end)
  end

  defp usage_total(_usage, _fields), do: 0
end
