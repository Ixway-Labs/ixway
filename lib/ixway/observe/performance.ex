defmodule Ixway.Observe.Performance do
  @moduledoc """
  How much latency the gateway adds and where requests fail, read from the
  per-request timings already on the ledger. This is the read behind
  Gateway > Performance.

  Three timings, all from `gateway_requests` columns:

    * **added TTFT** is `upstream_started_at - requested_at`: everything the
      gateway did before the upstream call, including reading the client's
      request body. It is the ledger's twin of
      `ixway_gateway_added_ttft_seconds` and keeps that metric's caveat, so a
      slow client upload inflates it.
    * **upstream first byte** is `first_byte_at - upstream_started_at`.
    * a request with either timestamp missing has no value for that timing,
      and `percentile_cont` ignores it. A window with no value for a timing
      returns `nil`, never zero.

  Failures are counted per request, in three kinds that do not overlap:
  `rate_limited` (HTTP 429), `errors` (an `upstream_error` or `gateway_error`
  that is not a 429), and `failovers` (a routing decision with more than one
  attempt). A request that failed over *and* ended in an error counts once in
  each, because they answer different questions; the kinds are not summed
  into a total.

  Percentiles are computed in SQL (`percentile_cont`); no request row is
  returned. The window is capped at seven days: no rollup holds these
  timings, so a longer read would scan the ledger. The scan uses the
  `gateway_requests (requested_at)` index. The failover count reads
  `routing_decision`, a TOASTed `jsonb`, for every row in the window, and no
  index covers it; if a seven-day read grows slow on a large ledger, an
  expression index on the attempt count is the fix, and it is a migration,
  not something this module adds.
  """

  import Ecto.Query

  alias Ixway.Repo

  # `percentile_cont` ignores NULL, so a request missing a timestamp has no
  # value for that timing rather than a zero.
  # Not `@failure_statuses`: a module attribute cannot be unquoted into a
  # query from a macro, so the two statuses are spelled out here.
  defmacrop error?(r) do
    quote do
      unquote(r).status in ["upstream_error", "gateway_error"] and
        (is_nil(unquote(r).http_status) or unquote(r).http_status != 429)
    end
  end

  defmacrop failover?(r) do
    quote do
      fragment(
        "jsonb_array_length(coalesce(?->'attempts', '[]'::jsonb)) > 1",
        unquote(r).routing_decision
      )
    end
  end

  # The unit is spelled into the SQL, not bound: a bound unit would make the
  # SELECT's expression differ from the GROUP BY's, and Postgres refuses it.
  defmacrop trunc(r, unit) do
    sql = "date_trunc('#{unit}', ?)"

    quote do
      fragment(unquote(sql), unquote(r).requested_at)
    end
  end

  defmacrop added_pct(r, fraction) do
    quote do
      fragment(
        "percentile_cont(?) WITHIN GROUP (ORDER BY extract(epoch from (? - ?))::float8 * 1000)",
        unquote(fraction),
        unquote(r).upstream_started_at,
        unquote(r).requested_at
      )
    end
  end

  defmacrop upstream_pct(r, fraction) do
    quote do
      fragment(
        "percentile_cont(?) WITHIN GROUP (ORDER BY extract(epoch from (? - ?))::float8 * 1000)",
        unquote(fraction),
        unquote(r).first_byte_at,
        unquote(r).upstream_started_at
      )
    end
  end

  @max_hours 7 * 24

  @typedoc "A nullable latency in milliseconds."
  @type ms :: float() | nil

  @type report :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          hours: pos_integer(),
          bucket: :hour | :day,
          summary: map(),
          series: [map()],
          backends: [map()],
          failures: [map()]
        }

  @doc "The longest window a read covers, in hours."
  @spec max_hours() :: pos_integer()
  def max_hours, do: @max_hours

  @doc """
  The report for the last `hours` hours (default 168, capped at 168). The
  series is by hour up to 48 hours and by day beyond that.

  `:now` is for tests.
  """
  @spec report(opts :: keyword()) :: report()
  def report(opts \\ []) do
    hours = opts |> Keyword.get(:hours, @max_hours) |> clamp_hours()
    to = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    from = DateTime.add(to, -hours * 3600, :second)
    bucket = if hours <= 48, do: :hour, else: :day

    %{
      from: from,
      to: to,
      hours: hours,
      bucket: bucket,
      summary: summary(from, to),
      series: series(from, to, bucket),
      backends: backends(from, to),
      failures: failures(from, to)
    }
  end

  defp clamp_hours(hours) when is_integer(hours), do: hours |> max(1) |> min(@max_hours)
  defp clamp_hours(_other), do: @max_hours

  defp window(from, to) do
    from(r in "gateway_requests",
      where: r.requested_at >= ^from and r.requested_at < ^to
    )
  end

  defp summary(from, to) do
    row =
      from(r in window(from, to),
        select: %{
          requests: count(),
          errors: count(fragment("1")) |> filter(error?(r)),
          rate_limited: count(fragment("1")) |> filter(r.http_status == 429),
          failovers: count(fragment("1")) |> filter(failover?(r)),
          added_p50: added_pct(r, 0.5),
          added_p95: added_pct(r, 0.95)
        }
      )
      |> Repo.one()

    Map.put(row, :error_rate, rate(row.errors + row.rate_limited, row.requests))
  end

  defp series(from, to, :hour) do
    from(r in window(from, to),
      group_by: trunc(r, "hour"),
      order_by: trunc(r, "hour"),
      select: %{
        at: trunc(r, "hour"),
        requests: count(),
        added_p50: added_pct(r, 0.5),
        added_p95: added_pct(r, 0.95)
      }
    )
    |> series_rows()
  end

  defp series(from, to, :day) do
    from(r in window(from, to),
      group_by: trunc(r, "day"),
      order_by: trunc(r, "day"),
      select: %{
        at: trunc(r, "day"),
        requests: count(),
        added_p50: added_pct(r, 0.5),
        added_p95: added_pct(r, 0.95)
      }
    )
    |> series_rows()
  end

  defp series_rows(query) do
    query
    |> Repo.all()
    |> Enum.map(&Map.update!(&1, :at, fn at -> DateTime.from_naive!(at, "Etc/UTC") end))
  end

  defp backends(from, to) do
    from(r in window(from, to),
      where: not is_nil(r.backend_id),
      group_by: r.backend_id,
      order_by: r.backend_id,
      select: %{
        backend_id: r.backend_id,
        requests: count(),
        errors: count(fragment("1")) |> filter(error?(r)),
        rate_limited: count(fragment("1")) |> filter(r.http_status == 429),
        upstream_p50: upstream_pct(r, 0.5),
        upstream_p95: upstream_pct(r, 0.95),
        added_p50: added_pct(r, 0.5)
      }
    )
    |> Repo.all()
    |> Enum.map(&Map.put(&1, :error_rate, rate(&1.errors + &1.rate_limited, &1.requests)))
  end

  defp failures(from, to) do
    from(r in window(from, to),
      group_by: trunc(r, "day"),
      order_by: trunc(r, "day"),
      select: %{
        day: trunc(r, "day"),
        errors: count(fragment("1")) |> filter(error?(r)),
        failovers: count(fragment("1")) |> filter(failover?(r)),
        rate_limited: count(fragment("1")) |> filter(r.http_status == 429)
      }
    )
    |> Repo.all()
    |> Enum.map(&Map.update!(&1, :day, fn at -> NaiveDateTime.to_date(at) end))
  end

  defp rate(_failed, 0), do: nil
  defp rate(failed, requests), do: failed / requests
end
