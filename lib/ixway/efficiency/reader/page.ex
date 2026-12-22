defmodule Ixway.Efficiency.Reader.Page do
  @moduledoc """
  Resumable earliest-first coverage of a fixed authorized window. Threshold
  witnesses cross page and hourly selection boundaries, while the position
  cursor advances only over page evidence actually included in the snapshot.
  A request-kind method (`Method.occurrence_kind/1`) pages and budgets by
  request: it never consumes the position limit or the combined-position budget,
  and a partial page ends on a whole request so its cursor is a request cursor.
  A cap never means an omitted population was scanned. A fresh nightly cursor
  revisits late derivation, reingest and enrichment in the retained window.
  """
  import Ecto.Query
  alias Ixway.Efficiency.{Method, Replay, Scope}
  alias Ixway.Efficiency.Reader.{Cursor, Witnesses}
  alias Ixway.Query.ReadPolicy
  alias Ixway.Repo

  # `opts[:method]` names a method outside the registry; only tests use it, to
  # exercise a kind no registered type has yet.
  @doc "Reads the next bounded page of positions and evidence for an authorized scan window."
  @spec read(Ixway.Query.Scope.t(), String.t(), map(), DateTime.t(), DateTime.t(), keyword()) ::
          map()
  def read(scope, project_id, config, since, until, opts) do
    selection_since = Keyword.get(opts, :selection_since, since)

    unless valid_selection?(selection_since, since, until),
      do: Repo.rollback(:invalid_selection_window)

    method = Keyword.get_lazy(opts, :method, fn -> Method.for_config(config) end)
    binding = Cursor.binding(method, project_id, config, since, until, selection_since)

    cursor =
      case Cursor.decode(Keyword.get(opts, :cursor), binding) do
        {:ok, cursor} -> cursor
        {:error, reason} -> Repo.rollback(reason)
      end

    Repo.query!("SET LOCAL statement_timeout = '15000ms'")
    Repo.query!("SET LOCAL lock_timeout = '1000ms'")
    base = Scope.requests(scope, project_id)
    window = where(base, [request: r], r.requested_at >= ^since and r.requested_at < ^until)
    window = where(window, [request: r], r.request_class in ["main", "subagent"])
    requests = requests(window, selection_since, cursor, config)
    selected = Enum.take(requests, config["request_limit"])
    supported = Enum.reject(selected, &transformed?/1)
    kind = Method.occurrence_kind(method)
    raw = positions(method, kind, base, supported, cursor, config)
    page = take_page(kind, raw, config)

    group_limit =
      min(config["witness_group_limit"], max(div(20_000, method.witness_threshold(config)), 1))

    grouped = Witnesses.take_groups(page, group_limit, &method.witness_group/1)
    witnesses = method.witnesses(base, grouped, config, since, until)

    snapshot =
      envelope(method, project_id, config, since, until, selected, supported, selection_since)

    policy = scope.read_policy || ReadPolicy.current()
    floor = DateTime.add(DateTime.utc_now(), -policy["query.max_window_days"], :day)

    snapshot =
      put_in(
        snapshot.coverage["read_policy_window_clipped"],
        DateTime.compare(since, floor) == :lt
      )

    packed = pack(method, kind, snapshot, grouped, witnesses, config["metadata_byte_limit"])
    finish(kind, snapshot, requests, selected, raw, grouped, packed, binding)
  end

  defp requests(window, selection_since, cursor, config) do
    window
    |> where([request: r], r.requested_at >= ^selection_since)
    |> Cursor.after_requests(cursor)
    |> order_by([request: r], asc: r.requested_at, asc: r.id)
    |> limit(^(config["request_limit"] + 1))
    |> select([request: r], %{
      id: r.id,
      requested_at: r.requested_at,
      egress_path: r.egress_path,
      shape_outcome: r.shape_outcome,
      derived_session_id: r.derived_session_id,
      derived_agent_id: r.derived_agent_id,
      has_usage: not is_nil(r.usage),
      has_cost_lines: fragment("coalesce(jsonb_array_length(?), 0) > 0", r.cost_line_items)
    })
    |> Repo.all()
  end

  defp take_page(:input_position, raw, config), do: Enum.take(raw, config["position_limit"])
  defp take_page(:request, raw, _config), do: raw

  defp positions(_method, _kind, _base, [], _cursor, _config), do: []

  # A request-kind row set is bounded by the selected requests (at most one row
  # per cause code each), never by the position limit.
  defp positions(method, :request, base, requests, _cursor, config) do
    ids = Enum.map(requests, & &1.id)
    query = method.rows_query(base, config, &where(&1, [exposure: r], r.id in ^ids))
    cap = config["request_limit"] * length(Method.cause_codes(method))

    from(r in subquery(query), order_by: [r.requested_at, r.request_id])
    |> limit(^cap)
    |> Repo.all(timeout: 20_000)
  end

  defp positions(method, :input_position, base, requests, cursor, config) do
    ids = Enum.map(requests, & &1.id)
    query = method.rows_query(base, config, &where(&1, [exposure: r], r.id in ^ids))

    from(r in subquery(query),
      order_by: [r.requested_at, r.request_id, r.position, r.use_hash, r.block_hash]
    )
    |> Cursor.after_positions(cursor)
    |> limit(^(config["position_limit"] + 1))
    |> Repo.all(timeout: 20_000)
  end

  defp envelope(method, project_id, config, since, until, selected, supported, selection_since) do
    %{
      project_id: project_id,
      type_id: method.type_id(),
      method_version: method.method_version(),
      config: config,
      config_revision: Replay.digest(config |> Enum.sort() |> Enum.map(&Tuple.to_list/1)),
      window_start: since,
      window_end: until,
      rows: [],
      next_cursor: nil,
      exhausted: false,
      coverage: %{
        "selection" => "earliest_keyset",
        "selection_since" => DateTime.to_iso8601(selection_since),
        "snapshot_scope" => "page_plus_threshold_witnesses_not_full_window_totals",
        "eligible_requests_selected" => length(selected),
        "requests_excluded_transformed" => length(selected) - length(supported),
        "requests_with_unknown_transport" => Enum.count(supported, &is_nil(&1.egress_path)),
        "requests_with_usage" => Enum.count(selected, & &1.has_usage),
        "requests_with_cost_lines" => Enum.count(selected, & &1.has_cost_lines),
        "requests_without_derived_identity" =>
          Enum.count(selected, &(is_nil(&1.derived_session_id) or is_nil(&1.derived_agent_id))),
        "population" =>
          "authorized main/subagent requests; complete reconstructed inputs; paired results",
        "left_censored" => true,
        "right_censored" => true,
        "retention_coverage" =>
          "current retained rows only; deleted evidence and late derivation require a later rescan"
      }
    }
  end

  defp pack(method, kind, snapshot, page, witnesses, limit) do
    reserve = :erlang.external_size(snapshot) + 2048

    {kept, rows, _bytes, limited} =
      Enum.reduce_while(page, {[], %{}, reserve, nil}, fn row, {kept, rows, bytes, _limited} ->
        added =
          [row | Map.get(witnesses, method.witness_group(row), [])]
          |> Enum.uniq_by(&Witnesses.footprint/1)
          |> Enum.reject(&Map.has_key?(rows, Witnesses.footprint(&1)))

        size = Enum.reduce(added, 0, &(:erlang.external_size(&1) + &2))

        case budget(kind, bytes + size, map_size(rows) + length(added), limit) do
          nil ->
            rows = Enum.reduce(added, rows, &Map.put(&2, Witnesses.footprint(&1), &1))
            {:cont, {[row | kept], rows, bytes + size, nil}}

          reason ->
            {:halt, {kept, rows, bytes, reason}}
        end
      end)

    if page != [] and kept == [], do: Repo.rollback(:insufficient_metadata_budget)
    {Enum.reverse(kept), Map.values(rows), limited}
  end

  defp budget(:input_position, _bytes, count, _limit) when count > 20_000, do: :positions
  defp budget(_kind, bytes, _count, limit) when bytes > limit, do: :metadata
  defp budget(_kind, _bytes, _count, _limit), do: nil

  defp finish(kind, snapshot, requests, selected, raw, grouped, {kept, rows, limited}, binding) do
    request_limited = length(requests) > snapshot.config["request_limit"]
    position_limited = kind == :input_position and length(raw) > snapshot.config["position_limit"]
    group_limited = length(grouped) < page_size(kind, raw, snapshot.config)
    partial_request = position_limited or group_limited or not is_nil(limited)
    {kept, rows} = whole_requests(kind, partial_request, kept, rows, raw)
    exhausted = not request_limited and not partial_request
    next_cursor = next_cursor(kind, exhausted, partial_request, selected, kept, binding)

    coverage =
      Map.merge(snapshot.coverage, %{
        "request_limit_reached" => request_limited,
        "position_limit_reached" => position_limited,
        "witness_group_limit_reached" => group_limited,
        "metadata_byte_limit_reached" => limited == :metadata,
        "combined_position_limit_reached" => limited == :positions,
        "page_positions" => length(kept),
        "matched_paired_positions" => length(rows),
        "threshold_witness_positions" => length(rows) - length(kept),
        "partial" => not exhausted,
        "exhausted" => exhausted,
        "complete_requests_scanned" => completed_requests(kind, selected, kept, partial_request),
        "scope" => "one resumable page; witness footprints deduplicated across persisted findings"
      })

    %{
      snapshot
      | rows: Enum.sort_by(rows, &sort_key/1),
        next_cursor: next_cursor,
        exhausted: exhausted,
        coverage: coverage
    }
  end

  defp page_size(:input_position, raw, config), do: min(length(raw), config["position_limit"])
  defp page_size(:request, raw, _config), do: length(raw)

  defp sort_key(row),
    do:
      {row.requested_at, row.request_id, Map.get(row, :position), Map.get(row, :use_hash),
       Map.get(row, :cause)}

  # A request-kind page ends on a whole request: a request a cap interrupted
  # part-way is dropped and read again from the request cursor of the one before it.
  defp whole_requests(:request, true, [_ | _] = kept, rows, raw) do
    last_id = List.last(kept).request_id
    kept_prints = MapSet.new(kept, &Witnesses.footprint/1)

    interrupted =
      Enum.any?(
        raw,
        &(&1.request_id == last_id and not MapSet.member?(kept_prints, Witnesses.footprint(&1)))
      )

    if interrupted do
      remaining = Enum.reject(kept, &(&1.request_id == last_id))
      if remaining == [], do: Repo.rollback(:insufficient_metadata_budget)
      dropped = for row <- kept, row.request_id == last_id, do: Witnesses.footprint(row)
      {remaining, Enum.reject(rows, &(Witnesses.footprint(&1) in dropped))}
    else
      {kept, rows}
    end
  end

  defp whole_requests(_kind, _partial, kept, rows, _raw), do: {kept, rows}

  defp next_cursor(_kind, true, _partial, _selected, _kept, _binding), do: nil

  defp next_cursor(:input_position, false, true, _selected, kept, binding),
    do: Cursor.position(List.last(kept), binding)

  defp next_cursor(:request, false, true, _selected, kept, binding) do
    last = List.last(kept)
    Cursor.request(%{id: last.request_id, requested_at: last.requested_at}, binding)
  end

  defp next_cursor(_kind, false, false, selected, _kept, binding),
    do: Cursor.request(List.last(selected), binding)

  defp completed_requests(_kind, selected, _kept, false), do: length(selected)

  defp completed_requests(:input_position, selected, kept, true) do
    last_id = List.last(kept).request_id
    Enum.take_while(selected, &(&1.id != last_id)) |> length()
  end

  defp completed_requests(:request, selected, kept, true) do
    last_id = List.last(kept).request_id
    length(Enum.take_while(selected, &(&1.id != last_id))) + 1
  end

  defp transformed?(r),
    do: r.shape_outcome == "shaped" or r.egress_path not in [nil, "passthrough"]

  defp valid_selection?(%DateTime{} = selection, since, until),
    do: DateTime.compare(selection, since) != :lt and DateTime.compare(selection, until) == :lt

  defp valid_selection?(_, _, _), do: false
end
