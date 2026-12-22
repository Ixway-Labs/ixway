defmodule Ixway.Observe.Composition.Spend do
  @moduledoc """
  Folds attributed tokens and per-request rates into the composition report.
  Keeps partially priced buckets separate from the count of requests with
  unpriced tokens. All reads and scope checks belong to `Ixway.Observe.Composition`.
  """

  @typedoc "One bucket of the spend view. `usd: nil` means unpriced, never $0."
  @type bucket :: %{
          key: String.t(),
          label: String.t(),
          usd: Decimal.t() | nil,
          tokens: non_neg_integer(),
          unpriced_tokens: non_neg_integer(),
          children: [%{name: String.t(), usd: Decimal.t() | nil, tokens: non_neg_integer()}]
        }

  @type summary :: %{
          total_usd: Decimal.t() | nil,
          priced_tokens: non_neg_integer(),
          unpriced_tokens: non_neg_integer(),
          unpriced_requests: non_neg_integer(),
          buckets: [bucket()]
        }

  @doc "Aggregates the selected rows in the dashboard's fixed bucket order."
  @spec summarize(rows :: [map()], rates :: map(), definitions :: [{String.t(), String.t()}]) ::
          summary()
  def summarize(rows, rates, definitions) do
    {folded, unpriced_requests} =
      Enum.reduce(rows, {%{}, MapSet.new()}, fn row, {folded, unpriced} ->
        case rate_for(rates, row) do
          nil ->
            {fold(folded, row, nil), MapSet.put(unpriced, row.request_id)}

          rate ->
            {fold(folded, row, Decimal.mult(rate, row.tokens)), unpriced}
        end
      end)

    buckets =
      for {key, label} <- definitions,
          bucket = folded[key],
          bucket != nil,
          do: shape_spend_bucket(key, label, bucket)

    priced = buckets |> Enum.map(&(&1.tokens - &1.unpriced_tokens)) |> Enum.sum()
    unpriced = buckets |> Enum.map(& &1.unpriced_tokens) |> Enum.sum()

    %{
      total_usd: if(priced > 0, do: sum_usd(buckets)),
      priced_tokens: priced,
      unpriced_tokens: unpriced,
      unpriced_requests: MapSet.size(unpriced_requests),
      buckets: buckets
    }
  end

  defp fold(folded, row, usd) do
    bucket =
      Map.get(folded, row.bucket, %{
        usd: nil,
        tokens: 0,
        unpriced_tokens: 0,
        children: %{}
      })

    bucket =
      bucket
      |> Map.update!(:tokens, &(&1 + row.tokens))
      |> add_usd_or_unpriced(row.tokens, usd)
      |> fold_child(row.child, row.tokens, usd)

    Map.put(folded, row.bucket, bucket)
  end

  defp add_usd_or_unpriced(bucket, tokens, nil),
    do: Map.update!(bucket, :unpriced_tokens, &(&1 + tokens))

  defp add_usd_or_unpriced(bucket, _tokens, usd),
    do: Map.update!(bucket, :usd, &add_decimal(&1, usd))

  defp fold_child(bucket, nil, _tokens, _usd), do: bucket

  defp fold_child(bucket, name, tokens, usd) do
    update_in(bucket.children, fn children ->
      Map.update(
        children,
        name,
        %{name: name, usd: usd, tokens: tokens},
        fn child ->
          %{child | tokens: child.tokens + tokens, usd: add_decimal(child.usd, usd)}
        end
      )
    end)
  end

  @doc "Sums known charges and keeps the total unknown when neither amount was priced."
  @spec add_decimal(total :: Decimal.t() | nil, charge :: Decimal.t() | nil) :: Decimal.t() | nil
  def add_decimal(nil, usd), do: usd
  def add_decimal(acc, nil), do: acc
  def add_decimal(acc, usd), do: Decimal.add(acc, usd)

  defp shape_spend_bucket(key, label, bucket) do
    children =
      bucket.children
      |> Map.values()
      |> Enum.sort_by(&spend_order/1, :desc)

    %{
      key: key,
      label: label,
      usd: bucket.usd,
      tokens: bucket.tokens,
      unpriced_tokens: bucket.unpriced_tokens,
      children: children
    }
  end

  # A table ordered by spend puts the biggest spend first. Sorting on
  # `{usd_or_nil, tokens}` did the opposite: `nil` is an atom, atoms outrank
  # every number in Erlang term order, so reversing floated every UNPRICED
  # component above the most expensive priced one. Unknown money ranks below
  # all known money and by tokens among itself.
  defp spend_order(%{usd: nil, tokens: tokens}), do: {0, 0.0, tokens}
  defp spend_order(%{usd: usd, tokens: tokens}), do: {1, Decimal.to_float(usd), tokens}

  defp sum_usd(buckets) do
    buckets
    |> Enum.map(& &1.usd)
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
  end

  @doc "Returns the rate for this request and direction, or nil when unpriced."
  @spec rate_for(rates :: map(), row :: map()) :: Decimal.t() | nil
  def rate_for(rates, row) do
    side = if row.direction == "input", do: :input, else: :output
    get_in(rates, [row.request_id, side])
  end
end
