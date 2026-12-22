defmodule Ixway.Latency.Sample do
  @moduledoc """
  Which settled requests describe a provider's speed, and what each adds to
  the hour buckets' speed counters (`ledger_rollups`).

  The rule is `Ixway.Latency.Rolling`'s: a request counts only when it ended
  `ok` with a 2xx status, was not interrupted, was not a token-count probe or
  a semantic-cache hit, and its dispatch, first-byte and completion
  timestamps are ordered. Durations start at upstream dispatch, so gateway
  admission wait is excluded; first byte is the first upstream body chunk,
  not necessarily the first semantic token; completion includes relay and
  client backpressure.

  A streaming request adds its first-byte time. When it also reports
  positive output tokens and spent time after first byte, it adds those
  tokens and that generation time, from which a token-weighted output rate
  is a ratio of sums. A non-streaming request adds its total duration; it
  has no output rate.

  `fold/1` reads ledger rows in memory (the writer); `rollup_columns_sql/0`
  is the same rule over `gateway_requests` (the rollup rebuild).
  """

  @cache_hits ["exact_hit", "similarity_hit"]

  @typedoc "One bucket's speed increments."
  @type counters :: %{
          stream_speed_rows: non_neg_integer(),
          stream_first_byte_ms: float(),
          throughput_rows: non_neg_integer(),
          throughput_tokens: non_neg_integer(),
          throughput_seconds: float(),
          unary_speed_rows: non_neg_integer(),
          unary_duration_ms: float()
        }

  @zero %{
    stream_speed_rows: 0,
    stream_first_byte_ms: 0.0,
    throughput_rows: 0,
    throughput_tokens: 0,
    throughput_seconds: 0.0,
    unary_speed_rows: 0,
    unary_duration_ms: 0.0
  }

  @doc "The speed counters a batch of ledger rows adds to one bucket."
  @spec fold(rows :: [map()]) :: counters()
  def fold(rows), do: Enum.reduce(rows, @zero, &add/2)

  defp add(row, acc) do
    case timings(row) do
      {:ok, first_byte_us, generation_us, duration_us} ->
        add_timings(acc, row, first_byte_us, generation_us, duration_us)

      :ineligible ->
        acc
    end
  end

  defp add_timings(acc, %{stream: true} = row, first_byte_us, generation_us, _duration_us) do
    acc = %{
      acc
      | stream_speed_rows: acc.stream_speed_rows + 1,
        stream_first_byte_ms: acc.stream_first_byte_ms + first_byte_us / 1_000
    }

    case output_tokens(row) do
      tokens when tokens > 0 and generation_us > 0 ->
        %{
          acc
          | throughput_rows: acc.throughput_rows + 1,
            throughput_tokens: acc.throughput_tokens + tokens,
            throughput_seconds: acc.throughput_seconds + generation_us / 1_000_000
        }

      _none ->
        acc
    end
  end

  defp add_timings(acc, _unary, _first_byte_us, _generation_us, duration_us) do
    %{
      acc
      | unary_speed_rows: acc.unary_speed_rows + 1,
        unary_duration_ms: acc.unary_duration_ms + duration_us / 1_000
    }
  end

  @doc "Whether a ledger row describes provider speed, with its durations in microseconds."
  @spec timings(row :: map()) ::
          {:ok, first_byte_us :: integer(), generation_us :: integer(), duration_us :: integer()}
          | :ineligible
  def timings(
        %{
          status: "ok",
          http_status: http,
          requested_at: %DateTime{} = requested,
          upstream_started_at: %DateTime{} = dispatched,
          first_byte_at: %DateTime{} = first_byte,
          completed_at: %DateTime{} = completed
        } = row
      )
      when is_integer(http) and http in 200..299 do
    first_byte_us = DateTime.diff(first_byte, dispatched, :microsecond)
    generation_us = DateTime.diff(completed, first_byte, :microsecond)

    if counted?(row) and DateTime.compare(dispatched, requested) != :lt and first_byte_us >= 0 and
         generation_us >= 0 do
      {:ok, first_byte_us, generation_us, first_byte_us + generation_us}
    else
      :ineligible
    end
  end

  def timings(_row), do: :ineligible

  defp counted?(row) do
    Map.get(row, :interrupted) != true and Map.get(row, :request_subclass) != "probe" and
      not cache_hit?(Map.get(row, :routing_decision))
  end

  defp cache_hit?(%{} = decision) do
    case Map.get(decision, :semantic_cache) || Map.get(decision, "semantic_cache") do
      %{} = cache ->
        verdict = Map.get(cache, :verdict) || Map.get(cache, "verdict")
        to_string(verdict) in @cache_hits

      _none ->
        false
    end
  end

  defp cache_hit?(_decision), do: false

  defp output_tokens(%{usage: %{"output_tokens" => tokens}}) when is_integer(tokens), do: tokens
  defp output_tokens(_row), do: 0

  @doc """
  The seven speed counters as `SELECT` expressions over `gateway_requests`,
  in the order of `columns/0`. A constant: no caller input reaches it.
  """
  @spec rollup_columns_sql() :: String.t()
  def rollup_columns_sql do
    eligible = """
    status = 'ok' AND http_status BETWEEN 200 AND 299 AND NOT interrupted
      AND request_subclass IS DISTINCT FROM 'probe'
      AND COALESCE(routing_decision #>> '{semantic_cache,verdict}', '') NOT IN ('exact_hit', 'similarity_hit')
      AND upstream_started_at >= requested_at AND first_byte_at >= upstream_started_at
      AND completed_at >= first_byte_at
    """

    # Integers only, as `fold/1` counts them; the CASE guards the cast
    # because Postgres does not promise to evaluate AND left to right.
    tokens =
      "(CASE WHEN jsonb_typeof(usage->'output_tokens') = 'number' " <>
        "AND (usage->>'output_tokens') ~ '^[0-9]{1,18}$' " <>
        "THEN (usage->>'output_tokens')::bigint END)"

    throughput = """
    #{eligible} AND stream AND completed_at > first_byte_at AND #{tokens} > 0
    """

    """
    count(id) FILTER (WHERE #{eligible} AND stream),
    COALESCE(sum(EXTRACT(EPOCH FROM (first_byte_at - upstream_started_at)) * 1000)
      FILTER (WHERE #{eligible} AND stream), 0),
    count(id) FILTER (WHERE #{throughput}),
    COALESCE(sum(#{tokens}) FILTER (WHERE #{throughput}), 0),
    COALESCE(sum(EXTRACT(EPOCH FROM (completed_at - first_byte_at))) FILTER (WHERE #{throughput}), 0),
    count(id) FILTER (WHERE #{eligible} AND stream IS NOT TRUE),
    COALESCE(sum(EXTRACT(EPOCH FROM (completed_at - upstream_started_at)) * 1000)
      FILTER (WHERE #{eligible} AND stream IS NOT TRUE), 0)
    """
  end

  @doc "The rollup columns `fold/1` and `rollup_columns_sql/0` fill, in order."
  @spec columns() :: [atom()]
  def columns,
    do: ~w(stream_speed_rows stream_first_byte_ms throughput_rows throughput_tokens
           throughput_seconds unary_speed_rows unary_duration_ms)a
end
