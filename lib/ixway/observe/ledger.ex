defmodule Ixway.Observe.Ledger do
  @moduledoc """
  Read queries over the settled-request ledger.

  Decision 9 narrowed the storage seam to the *write* side: the substitution
  point is the event-ingest sink, and readers stay Postgres-native. So these
  are plain Ecto queries using recursive CTEs, JSONB, and generated columns as
  freely as they like — that was the deal.

  Everything the dashboard reads goes through here rather than through queries
  scattered across LiveViews, so the observation plane keeps a single place
  where "what counts as an error" or "what window is *today*" is decided.
  The window aggregates (`snapshot/1` and friends) delegate to
  `Ixway.Observe.Rollups`, which answers from incremental hour buckets plus a
  raw scan of only the partial edge hour — same shapes, same nil semantics,
  cost no longer growing with ledger size.

  ## Unpriced is not zero

  `summary/1` sums `cost_usd` and separately counts the rows it could not price.
  Summing a nullable money column and reporting the total alone would quietly
  present a partial figure as a complete one — the unpriced-is-not-zero failure
  in aggregate form, which is harder to spot than the per-row version because
  there is no visibly missing number.
  """

  import Ecto.Query
  import Ixway.Observe.UsageSQL, only: [total_input: 1]

  alias Ixway.Gateway.Key
  alias Ixway.Observe.{CaptureBody, RawCapture, RequestRecord}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @doc "Whether any raw request or historical request rollup remains in the organization ledger."
  @spec traffic_seen?() :: boolean()
  def traffic_seen? do
    Repo.exists?(RequestRecord) or Repo.exists?(from r in "ledger_rollups", where: r.requests > 0)
  end

  @doc "Whether a retained successful, uninterrupted request came from a client key."
  @spec successful_client_request?() :: boolean()
  def successful_client_request? do
    Repo.exists?(
      from r in RequestRecord,
        join: k in Key,
        on: k.id == r.virtual_key_id,
        where: is_nil(k.role) and r.status == "ok" and not r.interrupted
    )
  end

  @type window :: DateTime.t()

  # Where `count/1` stops counting. An exact total over a large filtered set
  # costs a scan of the whole set on every page view and every filter change;
  # past this many rows the pager says "10,000+" instead, and the scan is
  # bounded whatever the ledger has grown to.
  @count_cap 10_000

  @doc """
  Every overview figure for one window, plus the read's watermark.

  `watermark` is the newest `inserted_at` these figures include. A caller
  folding live events on top of them needs it to avoid counting a row twice: a
  row that committed just before this read is already in these numbers even
  though its broadcast has not arrived yet.

  These are four separate statements, so under concurrent writes they are not
  a single snapshot — the by-model totals can exceed the summary's request
  count by a row or two. That is why nothing compares them to each other; see
  `Ixway.Observe.Overview`. Wrapping them in `REPEATABLE READ` was tried and
  removed: the isolation level cannot be set inside an existing transaction,
  which every caller under the SQL sandbox is, and the attempt aborted the
  transaction and silently returned stale figures — a far worse failure than
  the skew it was avoiding.
  """
  @spec snapshot(from :: window()) :: map()
  defdelegate snapshot(from), to: Ixway.Observe.Rollups

  @doc """
  How many requests fall between two window starts.

  A rolling window sheds its tail, and a caller reconciling accumulated
  figures against a fresh read has to account for what left — otherwise
  ordinary expiry is indistinguishable from a counting bug.
  """
  @spec expired_between(from :: DateTime.t(), to :: DateTime.t()) :: non_neg_integer()
  defdelegate expired_between(from, to), to: Ixway.Observe.Rollups

  @doc "Headline figures since `from`."
  @spec summary(from :: window()) :: map()
  defdelegate summary(from), to: Ixway.Observe.Rollups

  @doc """
  Requests per hour since `from`, zero-filled.

  Zero-filling matters: a bar chart that silently omits idle hours compresses
  the time axis and makes a quiet night look like continuous traffic.
  """
  @spec hourly(from :: window()) :: [%{at: DateTime.t(), count: non_neg_integer()}]
  defdelegate hourly(from), to: Ixway.Observe.Rollups

  @doc "Spend and volume grouped by resolved model."
  @spec by_model(from :: window()) :: [map()]
  defdelegate by_model(from), to: Ixway.Observe.Rollups

  @facet_fields [:key, :model, :backend, :request_class]

  @doc """
  Facet counts for a filter bar: for each of `key`, `model`,
  `backend` and `request_class`, the values seen inside the filter's time
  range and how many requests carry each — window-scoped, not narrowed by
  the other clauses, so a reader sees what else there is to choose. A key
  counts by name; a value nothing carries is absent. One grouped read per
  field, bounded by the window like every raw scan here.
  """
  @spec facet_counts(filter :: Filter.t(), fields :: [atom()]) ::
          %{optional(atom()) => %{String.t() => non_neg_integer()}}
  def facet_counts(%Filter{} = filter, fields) do
    scoped_facet_counts(%{filter | where: nil, invalid: []}, fields)
  end

  @doc """
  Facet counts retaining the complete supplied scope, including mandatory
  population clauses. Use this for a restricted reader; `facet_counts/2`
  deliberately removes presentation filters and is organization-wide.
  """
  @spec scoped_facet_counts(Filter.t(), [atom()]) ::
          %{optional(atom()) => %{String.t() => non_neg_integer()}}
  def scoped_facet_counts(%Filter{} = filter, fields) do
    base =
      from(r in RequestRecord,
        as: :request,
        left_join: k in assoc(r, :virtual_key),
        as: :key
      )
      |> Ixway.Query.Filter.Ecto.apply(filter, Bindings.get(:overview))

    for field <- fields, field in @facet_fields, into: %{} do
      {binding, column} = Bindings.column(Bindings.get(:overview), field)

      counts =
        base
        |> group_by([{^binding, b}], field(b, ^column))
        |> select([{^binding, b}], {field(b, ^column), count()})
        |> Repo.all(telemetry_options: [facet_counts: true])
        |> Enum.reject(fn {value, _count} -> is_nil(value) end)
        |> Map.new()

      {field, counts}
    end
  end

  @doc """
  The most recent requests, newest first unless `:order` (`{field, :asc | :desc}`,
  over the columns `/requests` sorts by) says otherwise.

  Filters are an allowlist rather than a passthrough map: these arrive from
  query parameters, and building a query from arbitrary client-supplied keys
  is how a read endpoint turns into an injection surface. `:filter` takes an
  `Ixway.Query.Filter` — the shared spec `/requests` speaks — composed over
  the `:request` and `:key` bindings by `Ixway.Query.Filter.Ecto`; the
  keyword filters below stay for callers that scope one session's rows.
  """
  @spec recent(opts :: keyword()) :: [RequestRecord.t()]
  def recent(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 100) |> min(500)
    offset = opts |> Keyword.get(:offset, 0) |> max(0)

    opts
    |> scope()
    |> order_recent(Keyword.get(opts, :order))
    |> limit(^limit)
    |> offset(^offset)
    |> Repo.all()
  end

  # The columns `/requests` lets a header sort by. An allowlist: the field
  # arrives from a click, and `field/2` must never see an arbitrary atom.
  # A null (an unpriced cost, a request with no first byte) sorts last either
  # way, and request time then ID break ties across pages. TTFT, duration and
  # input tokens are not columns: they order by the derivation
  # `RequestComponents.record_row/1` displays — for input, total input
  # (`Ixway.Pricing.total_input/1`), never the provider's raw meter.
  @columns ~w(requested_at requested_model status cost_usd session_id)a
  @derived ~w(ttft_ms duration_ms input_tokens)a

  defp order_recent(query, {field, dir})
       when (field in @columns or field in @derived) and dir in [:asc, :desc] do
    nulls = if dir == :asc, do: :asc_nulls_last, else: :desc_nulls_last

    order_by(
      query,
      ^[
        {nulls, sort_key(field)},
        {:desc, dynamic([r], r.requested_at)},
        {:desc, dynamic([r], r.id)}
      ]
    )
  end

  defp order_recent(query, _default), do: order_by(query, [r], desc: r.requested_at, desc: r.id)

  defp sort_key(:ttft_ms), do: dynamic([r], r.first_byte_at - r.requested_at)
  defp sort_key(:duration_ms), do: dynamic([r], r.completed_at - r.requested_at)

  defp sort_key(:input_tokens), do: dynamic([r], total_input(r.usage))

  defp sort_key(field), do: dynamic([r], field(r, ^field))

  @doc """
  How many requests match, ignoring `:limit` and `:offset` — exact up to
  `count_cap/0`.

  What a pager needs and a page of rows cannot supply: "1–25 of 25" and
  "1–25 of 40,912" are the same twenty-five rows and different answers.

  It shares `scope/1` with `recent/1` rather than restating the WHERE clauses.
  Two hand-written copies of a filter drift, and the drift here is silent — the
  count says a page exists that the row query returns nothing for, or stops one
  page short of rows that are really there.

  The count is taken over a subquery limited to `count_cap/0` + 1 rows, so the
  scan a page view costs is bounded regardless of how much history the filter
  matches. A return of exactly `count_cap() + 1` therefore means "more than
  the cap", not a total, and the caller renders it that way — the requests
  page shows "10,000+".
  """
  @spec count(opts :: keyword()) :: non_neg_integer()
  def count(opts \\ []) do
    bounded = opts |> scope() |> select([r], r.id) |> limit(@count_cap + 1)

    Repo.one(from q in subquery(bounded), select: count())
  end

  @doc """
  The largest total `count/1` reports exactly.

  Anything past it comes back as `count_cap() + 1`, which is a floor rather
  than a count.
  """
  @spec count_cap() :: pos_integer()
  def count_cap, do: @count_cap

  # The filtered set, with no ordering, window or offset on it. Filters are an
  # allowlist rather than a passthrough map: these arrive from query parameters,
  # and building a query from arbitrary client-supplied keys is how a read
  # endpoint turns into an injection surface.
  #
  # Named bindings (`:request`, `:key`) are what let the shared filter
  # compose onto this query without knowing its join order; the left join to
  # the key is what makes `key=<name>` answerable at all.
  defp scope(opts) do
    from(r in RequestRecord,
      as: :request,
      left_join: k in assoc(r, :virtual_key),
      as: :key
    )
    |> filter_by(:status, Keyword.get(opts, :status))
    |> filter_backends(Keyword.get(opts, :backend_ids))
    |> filter_by(:session_id, Keyword.get(opts, :session_id))
    |> filter_by(:derived_session_id, Keyword.get(opts, :derived_session_id))
    |> filter_cost(Keyword.get(opts, :cost))
    |> filter_errors(Keyword.get(opts, :errors_only))
    |> filter_spec(Keyword.get(opts, :filter))
  end

  defp filter_spec(query, nil), do: query

  defp filter_spec(query, %Filter{} = filter),
    do: Filter.Ecto.apply(query, filter, Bindings.get(:requests))

  defp filter_by(query, _field, nil), do: query
  defp filter_by(query, _field, ""), do: query
  defp filter_by(query, :status, value), do: where(query, [r], r.status == ^value)
  defp filter_by(query, :session_id, value), do: where(query, [r], r.session_id == ^value)

  # The *reconstructed* conversation, not the header the client asserted. A
  # session page is scoped by this one: the asserted key is what a client said,
  # and a conversation with no header still has requests to show.
  defp filter_by(query, :derived_session_id, value),
    do: where(query, [r], r.derived_session_id == ^value)

  # An empty selection means "no constraint", not "match nothing" — an
  # unticked multi-select is the same request as one that was never touched.
  defp filter_backends(query, nil), do: query
  defp filter_backends(query, []), do: query

  defp filter_backends(query, ids) when is_list(ids) do
    where(query, [r], r.backend_id in ^ids)
  end

  # `unpriced` is a filter value rather than a range bound, because the
  # unpriced-is-not-zero rule makes it a first-class state and not a cost of
  # zero. A range of `min: 0` must not sweep unpriced rows in, and asking for
  # the unpriced ones must not require knowing they are stored as NULL.
  defp filter_cost(query, nil), do: query
  defp filter_cost(query, %{unpriced: true}), do: where(query, [r], r.unpriced)

  defp filter_cost(query, %{priced: true} = cost) do
    query
    # Unconditional, not contingent on a bound being set: asking for a priced
    # range means priced rows, and it would be incoherent for a row whose cost
    # is unknown to appear until the moment someone types a number. Bounds
    # narrow that set; they do not define it.
    |> where([r], not r.unpriced)
    |> then(fn q -> if cost[:min], do: where(q, [r], r.cost_usd >= ^cost[:min]), else: q end)
    |> then(fn q -> if cost[:max], do: where(q, [r], r.cost_usd <= ^cost[:max]), else: q end)
  end

  defp filter_errors(query, true), do: where(query, [r], r.status != "ok")
  defp filter_errors(query, _other), do: query

  @doc "One request by id, or `nil`."
  @spec get(id :: String.t()) :: RequestRecord.t() | nil
  def get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(RequestRecord, uuid)
      :error -> nil
    end
  end

  defp with_bodies(nil), do: nil

  defp with_bodies(%RawCapture{} = capture) do
    # This read result contains decoded bytes, so a caller using CaptureBody
    # again must see the raw codec rather than decode the response twice.
    struct(capture, Map.put(CaptureBody.bodies(capture), :response_codec, 0))
  end

  @doc """
  The raw captured bytes for a request, when capture was on for it.

  Request, forwarded, and response bodies are decoded regardless of the
  storage format. Request and forwarded chunks share one database read.

  Capture is on by default but per-key, size-capped and time-boxed, so
  absence here (privacy mode, capture off, an oversized body, an expired
  window) is an ordinary case rather than an error.
  """
  @spec capture(request_id :: String.t()) :: RawCapture.t() | nil
  def capture(request_id) do
    case Ecto.UUID.cast(request_id) do
      {:ok, uuid} -> RawCapture |> Repo.get_by(gateway_request_id: uuid) |> with_bodies()
      :error -> nil
    end
  end

  @doc """
  Recent requests whose routing decision did more than pick the only option.

  A decision with one candidate and one attempt explains nothing; the ones
  worth surfacing are where a candidate was excluded, diverted, or failed over
  — which is what the routing explainability claim is actually about. `:filter`
  is `/routing`'s `Ixway.Query.Filter` (window, backend, model, outcome,
  key, person), composed over the `:request` and `:key` bindings.
  `:intent` narrows to the decisions one routing profile made — the page's
  own param rather than a query-model dimension, like `/composition`'s
  focused tool.

  Rows are maps of only the columns the page renders (the decision itself is
  the content; the other hundred columns are not). `:inserted_after` keeps
  rows written after that instant, which is how the page asks for what is new
  without re-reading the window.
  """
  @spec routing(opts :: keyword()) :: [map()]
  def routing(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 100) |> min(500)

    from(r in RequestRecord,
      as: :request,
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id
    )
    |> where([r], not is_nil(r.routing_decision))
    |> routing_filter(Keyword.get(opts, :filter))
    |> routing_intent(Keyword.get(opts, :intent))
    |> routing_inserted_after(Keyword.get(opts, :inserted_after))
    |> then(fn query ->
      if Keyword.get(opts, :interesting_only) do
        where(
          query,
          [r],
          fragment(
            "jsonb_array_length(coalesce(?->'attempts','[]'::jsonb)) > 1",
            r.routing_decision
          ) or
            fragment(
              "jsonb_array_length(coalesce(?->'excluded','[]'::jsonb)) > 0",
              r.routing_decision
            ) or
            fragment(
              "jsonb_array_length(coalesce(?->'candidates','[]'::jsonb)) > 1",
              r.routing_decision
            )
        )
      else
        query
      end
    end)
    |> order_by([r], desc: r.requested_at)
    |> limit(^limit)
    |> select([r], %{
      id: r.id,
      requested_at: r.requested_at,
      inserted_at: r.inserted_at,
      status: r.status,
      http_status: r.http_status,
      requested_model: r.requested_model,
      resolved_model: r.resolved_model,
      session_id: r.session_id,
      derived_session_id: r.derived_session_id,
      routing_decision: r.routing_decision
    })
    |> Repo.all()
  end

  defp routing_inserted_after(query, nil), do: query
  defp routing_inserted_after(query, at), do: where(query, [r], r.inserted_at > ^at)

  defp routing_filter(query, nil), do: query

  defp routing_filter(query, %Filter{} = filter),
    do: Filter.Ecto.apply(query, filter, Bindings.get(:routing))

  defp routing_intent(query, nil), do: query

  defp routing_intent(query, intent) when is_binary(intent),
    do: where(query, [r], fragment("?->>'intent' = ?", r.routing_decision, ^intent))

  @doc """
  The `routing_outcome` dimension: whether any attempt in the request's
  routing decision ended a given way. Attempts carry a structured
  `outcome.kind`; rows written before outcomes were structured carry the
  kind as a bare string, and both shapes are on disk for good (the decision
  is written once at settlement), so the clause tests JSONB containment of
  each shape — `attempts @> [{"outcome": {"kind": k}}]` or
  `[{"outcome": k}]` — rather than unnesting the array per row, which cost
  seven times as much over a week of real traffic. Named by
  `Ixway.Query.Bindings` for the routing dashboard.
  """
  @spec routing_outcome_clause(
          binding :: atom(),
          field :: :routing_outcome,
          op :: atom(),
          value :: term()
        ) :: Ecto.Query.dynamic_expr()
  def routing_outcome_clause(binding, :routing_outcome, :eq, kind),
    do: outcome_in(binding, [kind])

  def routing_outcome_clause(binding, :routing_outcome, :in, kinds),
    do: outcome_in(binding, kinds)

  def routing_outcome_clause(binding, :routing_outcome, :neq, kind),
    do: dynamic(not (^outcome_in(binding, [kind])))

  def routing_outcome_clause(binding, :routing_outcome, :nin, kinds),
    do: dynamic(not (^outcome_in(binding, kinds)))

  def routing_outcome_clause(binding, :routing_outcome, :exists, true),
    do:
      dynamic(
        [{^binding, r}],
        fragment(
          "jsonb_array_length(coalesce(?->'attempts','[]'::jsonb)) > 0",
          r.routing_decision
        )
      )

  def routing_outcome_clause(binding, :routing_outcome, :exists, false),
    do: dynamic(not (^routing_outcome_clause(binding, :routing_outcome, :exists, true)))

  defp outcome_in(_binding, []), do: dynamic(fragment("false"))

  defp outcome_in(binding, kinds) do
    kinds
    |> Enum.flat_map(fn kind ->
      [[%{"outcome" => %{"kind" => kind}}], [%{"outcome" => kind}]]
    end)
    |> Enum.map(fn shape ->
      # The shape travels as text and is cast server-side: a jsonb-typed
      # parameter would be JSON-encoded a second time on the way out.
      dynamic(
        [{^binding, r}],
        fragment(
          "coalesce(?->'attempts','[]'::jsonb) @> ?::text::jsonb",
          r.routing_decision,
          ^Jason.encode!(shape)
        )
      )
    end)
    |> Enum.reduce(fn clause, acc -> dynamic(^acc or ^clause) end)
  end

  @doc """
  Backend ids for filter menus, from the gateway registry's published topology.

  This used to be a `SELECT DISTINCT backend_id` over the whole ledger — an
  unindexed full scan re-run at every requests/session-page mount. The chip
  list describes the declared topology, and the registry already holds that in
  ETS, so this reads it there instead: O(backends), no Postgres.

  The trade, accepted deliberately: a backend that exists only in history —
  served traffic once, since removed from config — no longer gets a chip. Its
  rows are still reachable (`?backend_id[]=...` filters by value, not by
  chip), and the pages that render chips fold in any backend they see arrive
  live.
  """
  @spec known_backends() :: [String.t()]
  def known_backends do
    Ixway.Gateway.Registry.backends() |> Enum.map(& &1.id) |> Enum.sort()
  end
end
