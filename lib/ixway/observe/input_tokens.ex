defmodule Ixway.Observe.InputTokens do
  @moduledoc """
  **Input** in the hour rollups: total input, uncached input and cache
  writes, folded beside the provider's raw `input_tokens` meter so Overview,
  Spend and People can state Input exactly as the request rows do.

  The raw meter is not one quantity — Anthropic's excludes everything read
  from or written to the prompt cache, OpenAI-style usage
  (`input_includes_cached`) includes it — so these are folded with the same
  discriminator pricing applies, per request, before anything is summed:

    * `total_input_tokens` — **Input**: uncached input plus cache reads plus
      cache writes (`Ixway.Pricing.total_input/1`).
    * `uncached_input_tokens` — **Uncached input**: neither read from nor
      written to the cache (`Ixway.Pricing.uncached_input/1`).
    * `cache_write_tokens` — **Cache write**: every write tier summed
      (`cache_writes/1`).

  The same definition is spelled three ways and kept together here, as
  `Ixway.Observe.CostParts` keeps the cost parts: `fold/1` over ledger rows
  for the writer, `rollup_columns_sql/0` for the rebuild, and
  `edge_select/0` for a raw read over a `:request` binding. The SQL spellings
  come from `Ixway.Observe.UsageSQL`, the twin of the Pricing functions.

  ## Known, partial, unknown

  A request with no reported usage contributes nothing, exactly as it does
  to the raw meter sums: within an hour, a figure is the sum over the
  requests that reported, and a merged window reads `nil` when no request in
  it reported (`token_rows` is zero), never `0`.

  The columns are `NULL` in every bucket folded before they existed, and the
  writer's additive upsert keeps such a bucket `NULL` (`NULL + n` is
  `NULL`): its earlier requests were never counted, so any later addition
  would be a partial hour. A window read therefore counts the usage-reporting
  requests that sit in such buckets as `input_unknown_rows`, and when that is
  above zero all three figures read `nil` for the whole window. A partial
  sum is never presented as the total; a page shows `—` until
  `mix ixway.rollups.rebuild` (or Settings → Instance → Operations → Rebuild rollups)
  refills the history.

  One gap this cannot see: during a rolling deploy, a node still running the
  previous release upserts its increments without these columns, onto a
  bucket the new release has already started. That bucket stays non-NULL
  but short. `Ixway.Observe.Rollups.conservation_findings/1` and
  `Ixway.Observe.Spend.conservation_findings/1` compare the rolled Input
  with the raw ledger and report the gap until the rollups are rebuilt.
  """

  import Ecto.Query
  import Ixway.Observe.UsageSQL, only: [total_input: 1, uncached_input: 1, cache_write: 1]

  alias Ixway.Observe.UsageSQL
  alias Ixway.Pricing

  @write_tiers ~w(cache_write_tokens cache_write_5m_tokens cache_write_1h_tokens)

  @type figures :: %{
          total_input_tokens: Decimal.t() | nil,
          uncached_input_tokens: Decimal.t() | nil,
          cache_write_tokens: Decimal.t() | nil,
          input_unknown_rows: non_neg_integer()
        }

  @doc "The rollup columns, in the order `rollup_columns_sql/0` selects them."
  @spec columns() :: [atom()]
  def columns, do: ~w(total_input_tokens uncached_input_tokens cache_write_tokens)a

  @doc """
  Cache write for one request's usage map: every write tier present summed,
  nil when no tier is present — `Ixway.Observe.UsageSQL.cache_write/1` in
  Elixir.
  """
  @spec cache_writes(usage :: map() | nil) :: non_neg_integer() | nil
  def cache_writes(nil), do: nil

  def cache_writes(usage) when is_map(usage) do
    case for(tier <- @write_tiers, Map.has_key?(usage, tier), do: usage[tier] || 0) do
      [] -> nil
      counts -> Enum.sum(counts)
    end
  end

  @doc """
  The three sums for a set of ledger rows (each with a string-keyed `usage`
  map or nil), as the writer folds a commit batch into one bucket. A row
  without a figure adds nothing; a bucket nobody reported for stores `0`,
  which the reader's `token_rows` gate turns back into unknown.
  """
  @spec fold(rows :: [map()]) :: %{atom() => non_neg_integer()}
  def fold(rows) do
    Enum.reduce(rows, Map.new(columns(), &{&1, 0}), fn row, acc ->
      usage = Map.get(row, :usage)

      %{
        total_input_tokens: acc.total_input_tokens + (usage_figure(usage, :total) || 0),
        uncached_input_tokens: acc.uncached_input_tokens + (usage_figure(usage, :uncached) || 0),
        cache_write_tokens: acc.cache_write_tokens + (cache_writes(usage) || 0)
      }
    end)
  end

  defp usage_figure(usage, _figure) when not is_map(usage), do: nil
  defp usage_figure(usage, :total), do: Pricing.total_input(usage)
  defp usage_figure(usage, :uncached), do: Pricing.uncached_input(usage)

  @doc """
  The three sums as SQL aggregates over `gateway_requests`, in `columns/0`
  order, for a rebuild that groups raw rows. A constant.
  """
  @spec rollup_columns_sql() :: String.t()
  def rollup_columns_sql do
    """
    COALESCE(sum(#{UsageSQL.raw(:total_input, "usage")}), 0),
    COALESCE(sum(#{UsageSQL.raw(:uncached_input, "usage")}), 0),
    COALESCE(sum(#{UsageSQL.raw(:cache_write, "usage")}), 0)
    """
  end

  @doc """
  The three sums as aggregates over a raw query's `:request` binding, for
  `select_merge(query, ^InputTokens.edge_select())`. Raw rows are always
  known, so no `input_unknown_rows` is selected.
  """
  @spec edge_select() :: %{atom() => Ecto.Query.dynamic_expr()}
  def edge_select do
    %{
      total_input_tokens: dynamic([request: r], sum(total_input(r.usage))),
      uncached_input_tokens: dynamic([request: r], sum(uncached_input(r.usage))),
      cache_write_tokens: dynamic([request: r], sum(cache_write(r.usage)))
    }
  end

  @doc """
  The three sums over rollup rows (the query's first binding), for a read
  that groups buckets, plus `input_unknown_rows`: the usage-reporting
  requests in buckets folded before the columns existed.
  """
  @spec bucket_sum_select() :: %{atom() => Ecto.Query.dynamic_expr()}
  def bucket_sum_select do
    %{
      total_input_tokens: dynamic([l], sum(field(l, :total_input_tokens))),
      uncached_input_tokens: dynamic([l], sum(field(l, :uncached_input_tokens))),
      cache_write_tokens: dynamic([l], sum(field(l, :cache_write_tokens))),
      input_unknown_rows:
        dynamic(
          [l],
          filter(sum(field(l, :token_rows)), is_nil(field(l, :total_input_tokens)))
        )
    }
  end

  @doc "As `bucket_sum_select/0`, for a read that returns each bucket row ungrouped."
  @spec bucket_row_select() :: %{atom() => Ecto.Query.dynamic_expr()}
  def bucket_row_select do
    %{
      total_input_tokens: dynamic([l], field(l, :total_input_tokens)),
      uncached_input_tokens: dynamic([l], field(l, :uncached_input_tokens)),
      cache_write_tokens: dynamic([l], field(l, :cache_write_tokens)),
      input_unknown_rows:
        dynamic(
          [l],
          fragment(
            "CASE WHEN ? IS NULL THEN ? ELSE 0 END",
            field(l, :total_input_tokens),
            field(l, :token_rows)
          )
        )
    }
  end

  @doc """
  Merges figures read back from buckets, edge rows, slices or totals.

  Unknown wins: any `input_unknown_rows` makes all three `nil` and carries
  the count. Otherwise the figures are `nil` when nothing contributed (the
  groups' `token_rows` sum to zero; a group without `token_rows` contributes
  when it carries a figure) and Decimal sums otherwise, the shape every
  other rollup token sum has.
  """
  @spec sum(groups :: [map()]) :: figures()
  def sum(groups) do
    unknown = groups |> Enum.map(&int(Map.get(&1, :input_unknown_rows))) |> Enum.sum()
    contributing = groups |> Enum.map(&contributing/1) |> Enum.sum()

    cond do
      unknown > 0 ->
        unknown(unknown)

      contributing <= 0 ->
        unknown(0)

      true ->
        columns()
        |> Map.new(&{&1, sum_column(groups, &1)})
        |> Map.put(:input_unknown_rows, 0)
    end
  end

  defp sum_column(groups, column),
    do: groups |> Enum.map(&int(Map.get(&1, column))) |> Enum.sum() |> Decimal.new()

  @doc "The figures of a window nobody has read yet, or of one with `rows` unknown."
  @spec unknown(rows :: non_neg_integer()) :: figures()
  def unknown(rows \\ 0) do
    columns() |> Map.new(&{&1, nil}) |> Map.put(:input_unknown_rows, rows)
  end

  @doc """
  Adds one settled request's tail broadcast (`Ixway.Observe.Writer`'s
  `total_input_tokens`, `uncached_input_tokens`, `cache_write_tokens`) to
  folded figures in `acc`, a map that may not carry them yet.

  A window that is unknown stays unknown. A request that reported no usage
  adds nothing. A broadcast that carries the raw `input_tokens` meter but no
  Input (from a node on an earlier release) makes the window unknown until
  the next reconcile, rather than leaving a request out of a total.
  """
  @spec add_row(acc :: map(), row :: map()) :: map()
  def add_row(acc, row) do
    acc = Map.merge(unknown(0), acc, fn _key, default, value -> value || default end)

    cond do
      int(acc.input_unknown_rows) > 0 ->
        acc

      is_integer(row[:total_input_tokens]) ->
        %{
          acc
          | total_input_tokens: add(acc.total_input_tokens, row[:total_input_tokens]),
            uncached_input_tokens: add(acc.uncached_input_tokens, row[:uncached_input_tokens]),
            cache_write_tokens: add(acc.cache_write_tokens, row[:cache_write_tokens])
        }

      not is_nil(row[:input_tokens]) ->
        Map.merge(acc, unknown(1))

      true ->
        acc
    end
  end

  defp contributing(group) do
    case Map.fetch(group, :token_rows) do
      {:ok, rows} -> int(rows)
      :error -> if is_nil(Map.get(group, :total_input_tokens)), do: 0, else: 1
    end
  end

  defp add(total, count), do: int(total) + int(count)

  defp int(nil), do: 0
  defp int(value) when is_integer(value), do: value
  defp int(%Decimal{} = value), do: value |> Decimal.round() |> Decimal.to_integer()
end
