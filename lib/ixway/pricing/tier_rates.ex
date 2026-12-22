defmodule Ixway.Pricing.TierRates do
  @moduledoc """
  Per-request tier rates, read from the request's own recorded cost line items.

  A settled request carries line items for its billed meters (`usage_type`):
  `input` (uncached input), `cache_write` / `cache_write_5m` / `cache_write_1h`,
  `cache_read` and `output`. `build/1` turns those lines into
  `%{usage_type => %Tier{tokens, usd, unit}}`:

    * `tokens` - the billed token count, or `nil` when the line did not record one;
    * `usd` - what the line cost, or `nil` when the line carries no price;
    * `unit` - USD per single token, or `nil` when it cannot be derived.

  Reasoning tokens are a subset of output tokens and have no meter of their
  own (`Ixway.Pricing`), so there is no reasoning tier unless a line item
  names one; a line that does is carried through like any other.

  A tier with tokens and no price stays unpriced (`usd: nil`, `unit: nil`). It
  is never `0`: callers that need a rate must handle `:unknown`. A tier the
  request was not billed in is simply absent - this module is pure and does not
  consult the price table.

  Money is `Decimal`, as everywhere else in pricing. When a line recorded its
  tariff (`usd_per_million`) that is its unit price. Across marginal bands
  and message sampling iterations the effective unit price is total USD / total
  tokens. Compaction iterations run outside the visible message. Their billed
  charges stay on the receipt. If the top-level cache counts differ from the
  message iterations, only the output tier can be attributed to the message.
  """

  defmodule Tier do
    @moduledoc "One billed meter of one request."
    @enforce_keys [:usage_type]
    defstruct [:usage_type, :tokens, :usd, :unit]

    @type t :: %__MODULE__{
            usage_type: String.t(),
            tokens: non_neg_integer() | nil,
            usd: Decimal.t() | nil,
            unit: Decimal.t() | nil
          }
  end

  @type t :: %{String.t() => Tier.t()}

  @cache_read "cache_read"
  @uncached_input "input"

  @doc """
  Builds the tier map from a request's `cost_line_items` (string-keyed JSONB
  maps). `nil` and `[]` give `%{}`. Repeated meters sum their recorded
  tokens and USD. Missing evidence on any contributing line keeps that sum unknown.
  """
  @spec build(line_items :: [map()] | nil, usage :: map() | nil) :: t()
  def build(line_items, usage \\ nil)
  def build(nil, _usage), do: %{}

  def build(line_items, usage) when is_list(line_items) do
    if Enum.any?(line_items, &(&1["iteration_type"] == "compaction")) do
      tiers = line_items |> Enum.filter(&(&1["iteration_type"] == "message")) |> sum_lines()
      if message_cache_matches?(usage, tiers), do: tiers, else: Map.take(tiers, ["output"])
    else
      sum_lines(line_items)
    end
  end

  defp message_cache_matches?(usage, tiers) when is_map(usage) do
    Enum.all?(~w(cache_read cache_write cache_write_5m cache_write_1h), fn meter ->
      tokens =
        case tiers[meter] do
          nil -> 0
          tier -> tier.tokens
        end

      tokens == (usage[meter <> "_tokens"] || 0)
    end)
  end

  defp message_cache_matches?(_usage, _tiers), do: false

  defp sum_lines(line_items) do
    Enum.reduce(line_items, %{}, fn item, tiers ->
      usage_type = item["usage_type"]
      line = tier(usage_type, item)
      Map.update(tiers, usage_type, line, &combine(&1, line))
    end)
  end

  defp combine(left, right) do
    tokens = if left.tokens && right.tokens, do: left.tokens + right.tokens
    usd = if left.usd && right.usd, do: Decimal.add(left.usd, right.usd)
    %{left | tokens: tokens, usd: usd, unit: unit(nil, tokens, usd)}
  end

  @doc """
  The request's cache-read price as a fraction of its uncached-input price.

  `:unknown` unless both meters were billed with a derivable, positive unit
  price on this request. Callers must abstain or report the unknown rather than
  substitute a constant.
  """
  @spec cache_read_ratio(tiers :: t()) :: {:ok, Decimal.t()} | :unknown
  def cache_read_ratio(tiers) when is_map(tiers) do
    with %Tier{unit: %Decimal{} = read, usd: %Decimal{}} <- Map.get(tiers, @cache_read),
         %Tier{unit: %Decimal{} = input, usd: %Decimal{}} <- Map.get(tiers, @uncached_input),
         true <- Decimal.gt?(input, 0) do
      {:ok, Decimal.div(read, input)}
    else
      _unknown -> :unknown
    end
  end

  defp tier(usage_type, item) do
    tokens = integer(item["tokens"])
    usd = decimal(item["usd"])

    %Tier{
      usage_type: usage_type,
      tokens: tokens,
      usd: usd,
      unit: unit(decimal(item["usd_per_million"]), tokens, usd)
    }
  end

  defp unit(%Decimal{} = per_million, _tokens, _usd), do: Decimal.div(per_million, 1_000_000)

  defp unit(nil, tokens, %Decimal{} = usd) when is_integer(tokens) and tokens > 0,
    do: Decimal.div(usd, tokens)

  defp unit(_per_million, _tokens, _usd), do: nil

  defp integer(value) when is_integer(value), do: value
  defp integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp integer(_missing), do: nil

  defp decimal(%Decimal{} = value), do: value
  defp decimal(value) when is_binary(value), do: Decimal.new(value)
  defp decimal(value) when is_integer(value), do: Decimal.new(value)
  defp decimal(_missing), do: nil
end
