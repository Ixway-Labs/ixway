defmodule Ixway.Observe.UsageSQL do
  @moduledoc """
  The token tiers of one request's normalized `usage` map, as Ecto query
  expressions — the SQL twins of `Ixway.Pricing.total_input/1` and
  `Ixway.Pricing.uncached_input/1`, so a list or an aggregate read from
  Postgres means by **Input** exactly what the request page and pricing
  mean by it.

  The provider's raw `input_tokens` is not one quantity across providers:
  under Anthropic's accounting it excludes everything read from or written
  to the prompt cache, under OpenAI-style accounting
  (`input_includes_cached: true`) it includes them. Summing it raw adds
  two different things. These expressions apply the same discriminator
  pricing does:

    * `total_input/1` — **Input**: uncached input plus cache reads plus
      every cache-write tier.
    * `uncached_input/1` — **Uncached input**: the part neither read from
      nor written to the cache.
    * `cache_read/1` — **Cache read**, as the provider reported it.
    * `cache_write/1` — **Cache write**: every write tier (`cache_write`,
      `_5m`, `_1h`) summed, as the query views sum it.

  Each is `NULL` where its meter was not reported, so `sum/1` skips the
  request instead of counting a zero: `total_input/1` and
  `uncached_input/1` are `NULL` exactly when `input_tokens` is, as in
  `Ixway.Pricing`; `cache_read/1` when `cache_read_tokens` is absent;
  `cache_write/1` when no write tier is present.

  Macros, because Ecto fragments must be literal at compile time:
  `import Ixway.Observe.UsageSQL` and use them inside a query, e.g.
  `select: sum(total_input(r.usage))`.
  """

  @write_tiers ~w(cache_write_tokens cache_write_5m_tokens cache_write_1h_tokens)
  @cached_input_sql ["cache_read_tokens" | @write_tiers]
                    |> Enum.map_join(" + ", &"COALESCE((?->>'#{&1}')::bigint, 0)")

  # Where the provider's `input_tokens` already includes cached tokens,
  # `max(input - cached, 0) + cached` is `GREATEST(input, cached)`. The
  # explicit NULL guard matters because `GREATEST` ignores NULL arguments.
  @total_input_sql """
  CASE
    WHEN ?->>'input_tokens' IS NULL THEN NULL
    WHEN COALESCE(?->>'input_includes_cached', 'false') <> 'false'
      THEN GREATEST((?->>'input_tokens')::bigint, #{@cached_input_sql})
    ELSE (?->>'input_tokens')::bigint + #{@cached_input_sql}
  END
  """

  @uncached_input_sql """
  CASE
    WHEN ?->>'input_tokens' IS NULL THEN NULL
    WHEN COALESCE(?->>'input_includes_cached', 'false') <> 'false'
      THEN GREATEST((?->>'input_tokens')::bigint - (#{@cached_input_sql}), 0)
    ELSE (?->>'input_tokens')::bigint
  END
  """

  # `\\?` is jsonb's key-exists operator, escaped so `fragment/1` does not
  # read it as a placeholder.
  @cache_write_sql """
  CASE
    WHEN #{Enum.map_join(@write_tiers, " OR ", &"? \\? '#{&1}'")}
      THEN #{Enum.map_join(@write_tiers, " + ", &"COALESCE((?->>'#{&1}')::bigint, 0)")}
  END
  """

  @total_input_arity @total_input_sql |> String.graphemes() |> Enum.count(&(&1 == "?"))
  @uncached_input_arity @uncached_input_sql |> String.graphemes() |> Enum.count(&(&1 == "?"))
  @cache_write_arity length(@write_tiers) * 2

  @doc "Input: uncached input + cache reads + cache writes (`Ixway.Pricing.total_input/1`)."
  defmacro total_input(usage) do
    quote do
      fragment(
        unquote(@total_input_sql),
        unquote_splicing(List.duplicate(usage, @total_input_arity))
      )
    end
  end

  @doc "Uncached input: neither read from nor written to cache (`Ixway.Pricing.uncached_input/1`)."
  defmacro uncached_input(usage) do
    quote do
      fragment(
        unquote(@uncached_input_sql),
        unquote_splicing(List.duplicate(usage, @uncached_input_arity))
      )
    end
  end

  @doc "Cache read, as reported; NULL when the meter is absent."
  defmacro cache_read(usage) do
    quote do
      fragment("(?->>'cache_read_tokens')::bigint", unquote(usage))
    end
  end

  @doc "Cache write: every write tier summed; NULL when no tier is present."
  defmacro cache_write(usage) do
    quote do
      fragment(
        unquote(@cache_write_sql),
        unquote_splicing(List.duplicate(usage, @cache_write_arity))
      )
    end
  end

  @doc """
  The same expression as plain SQL over a jsonb `column`, for a raw
  statement such as a rollup rebuild that cannot use an Ecto fragment.
  `column` must be a constant the caller owns (a column name), never input.
  """
  @spec raw(tier :: :total_input | :uncached_input | :cache_write, column :: String.t()) ::
          String.t()
  def raw(:total_input, column), do: bind(@total_input_sql, column)
  def raw(:uncached_input, column), do: bind(@uncached_input_sql, column)
  def raw(:cache_write, column), do: bind(@cache_write_sql, column)

  # `\?` is the fragment escape for jsonb's key-exists operator; every bare
  # `?` is a placeholder for the usage column.
  defp bind(sql, column) do
    Regex.replace(~r/\\\?|\?/, sql, fn
      "\\?" -> "?"
      "?" -> column
    end)
  end
end
