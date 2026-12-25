defmodule Ixway.Efficiency.Reader do
  @moduledoc """
  Metadata-only snapshots of a project's traffic for detection, using one type's method (`:type_id`,
  replay by default); this module also holds replay's row query. Request, position, window and SQL
  execution caps are hard bounds; a limited snapshot explicitly reports partial
  coverage. Input reconstruction is the ADR-0146 view, never physical suffixes.
  Labels are attached references only. Content, previews and narrative text are
  deliberately absent, including when a block's payload has been forgotten.

  `Ixway.Efficiency.Detection` decides whether a project is read at all. A
  snapshot covers the whole project, so it is for detection only and never
  shown to a person; what a reader sees comes from `Ixway.Efficiency.Scope`.

  Scheduled scans use `paged: true`: an earliest-first keyset cursor covers the
  fixed window without dropping positions at caps. A page carries separately
  counted threshold witnesses from across that window, so a four-request finding
  can qualify even when the page selects only one request. An hourly
  `selection_since` narrows traversal, never its threshold evidence window.
  A nightly refresh restarts from the earliest late-derived request.

  The original unpaged API remains a bounded newest-first diagnostic snapshot;
  it never claims to have covered the requested window.
  """

  import Ecto.Query
  alias Ixway.Efficiency.{Detection, Method, Replay}
  alias Ixway.Efficiency.Reader.Page
  alias Ixway.Observe.{ContentBlock, ToolCall}
  alias Ixway.Observe.Extract.{CallInsight, LabeledCall}
  alias Ixway.Repo

  @doc "Read one bounded window, checking that detection may run before and after selection."
  @spec read(project_id :: Ecto.UUID.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def read(project_id, opts \\ []) do
    with true <- Detection.active?(project_id),
         {:ok, config, since, until} <- configuration(opts) do
      result = read_transaction(project_id, config, since, until, opts)
      if Detection.active?(project_id), do: result, else: {:error, :forbidden}
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  defp read_transaction(project_id, config, since, until, opts) do
    Repo.transaction(fn ->
      if Keyword.get(opts, :paged, false),
        do: Page.read(project_id, config, since, until, opts),
        else: snapshot(project_id, config, since, until)
    end)
  end

  defp snapshot(project_id, config, since, until) do
    Repo.query!("SET LOCAL statement_timeout = '15000ms'")
    Repo.query!("SET LOCAL lock_timeout = '1000ms'")
    base = Detection.requests(project_id)
    limit = config["request_limit"]

    requests =
      base
      |> where([request: r], r.requested_at >= ^since and r.requested_at < ^until)
      |> where([request: r], r.request_class in ["main", "subagent"])
      |> order_by([request: r], desc: r.requested_at, desc: r.id)
      |> limit(^(limit + 1))
      |> select([request: r], %{
        id: r.id,
        egress_path: r.egress_path,
        shape_outcome: r.shape_outcome,
        derived_session_id: r.derived_session_id,
        derived_agent_id: r.derived_agent_id,
        has_usage: not is_nil(r.usage),
        has_cost_lines: fragment("coalesce(jsonb_array_length(?), 0) > 0", r.cost_line_items)
      })
      |> Repo.all()

    selected = Enum.take(requests, limit)
    supported = Enum.reject(selected, &transformed?/1)
    ids = Enum.map(supported, & &1.id)
    method = Method.for_config(config)
    kind = Method.occurrence_kind(method)
    rows = rows(method, kind, base, ids, config)
    position_limit = row_limit(kind, method, config)

    snapshot = %{
      project_id: project_id,
      type_id: method.type_id(),
      method_version: method.method_version(),
      config: config,
      config_revision: Replay.digest(config |> Enum.sort() |> Enum.map(&Tuple.to_list/1)),
      window_start: since,
      window_end: until,
      rows: [],
      coverage: %{
        "eligible_requests_selected" => length(selected),
        "requests_excluded_transformed" => length(selected) - length(supported),
        "requests_with_unknown_transport" => Enum.count(supported, &is_nil(&1.egress_path)),
        "requests_with_usage" => Enum.count(selected, & &1.has_usage),
        "requests_with_cost_lines" => Enum.count(selected, & &1.has_cost_lines),
        "requests_without_derived_identity" =>
          Enum.count(selected, &(is_nil(&1.derived_session_id) or is_nil(&1.derived_agent_id))),
        "matched_paired_positions" => min(length(rows), position_limit),
        "request_limit_reached" => length(requests) > limit,
        "position_limit_reached" => kind == :input_position and length(rows) > position_limit,
        "metadata_byte_limit_reached" => false,
        "selection" => "newest_first",
        "snapshot_scope" => "bounded_latest_requests_within_window",
        "partial" =>
          length(requests) > limit or (kind == :input_position and length(rows) > position_limit),
        "population" =>
          "analyzed main/subagent requests; complete reconstructed inputs; paired results",
        "scope" =>
          "bounded window only; missing custody excluded; no organization prevalence claim",
        "left_censored" => true,
        "right_censored" => true
      }
    }

    bound_metadata(snapshot, Enum.take(rows, position_limit), config["metadata_byte_limit"])
  end

  # External term bytes are a conservative deterministic transfer budget for
  # the source-facing snapshot, including its metadata envelope. Strings are
  # bounded by the SELECT too, before PostgreSQL sends them to this process.
  defp bound_metadata(snapshot, rows, limit) do
    reserve = :erlang.external_size(snapshot) + 256

    {kept, _bytes} =
      Enum.reduce_while(rows, {[], reserve}, fn row, {kept, bytes} ->
        size = :erlang.external_size(row)

        if bytes + size <= limit,
          do: {:cont, {[row | kept], bytes + size}},
          else: {:halt, {kept, bytes}}
      end)

    truncated = length(kept) < length(rows)

    coverage =
      snapshot.coverage
      |> Map.put("metadata_byte_limit_reached", truncated)
      |> Map.put("partial", snapshot.coverage["partial"] or truncated)
      |> Map.put("matched_paired_positions", length(kept))

    %{snapshot | rows: Enum.reverse(kept), coverage: coverage}
  end

  # Request-kind rows are bounded by the selected requests, never by positions.
  defp row_limit(:input_position, _method, config), do: config["position_limit"]

  defp row_limit(:request, method, config),
    do: config["request_limit"] * length(Method.cause_codes(method))

  defp rows(_method, _kind, _base, [], _config), do: []

  defp rows(method, kind, base, ids, config) do
    base
    |> method.rows_query(config, &where(&1, [exposure: r], r.id in ^ids))
    |> limit(^(row_limit(kind, method, config) + 1))
    |> Repo.all(timeout: 20_000)
  end

  @doc false
  @spec rows_query(
          base :: Ecto.Query.t(),
          config :: map(),
          restrict :: (Ecto.Query.t() -> Ecto.Query.t())
        ) :: Ecto.Query.t()
  def rows_query(base, config, restrict \\ & &1) do
    input_anchors = anchors(base, "request_input_blocks", "input")
    output_anchors = anchors(base, "request_blocks", "output")
    exposures = base |> exposures(config["min_result_bytes"]) |> restrict.()

    from([exposure: r, replay_call: call] in exposures,
      inner_join: a in "efficiency_earliest_anchors",
      on:
        a.session_id == call.session_id and a.agent_id == call.agent_id and
          a.use_hash == call.use_block_hash and a.virtual_key_id == r.virtual_key_id,
      left_join: label in LabeledCall,
      on: label.tool_call_id == call.id,
      left_join: insight in CallInsight,
      on: insight.id == label.call_insight_id,
      where: a.observed_at <= r.requested_at,
      distinct: [
        desc: r.requested_at,
        asc: r.id,
        asc: field(as(:exposure_block), :position),
        asc: call.use_block_hash,
        asc: field(as(:content), :hash)
      ],
      order_by: [
        desc: r.requested_at,
        asc: r.id,
        asc: field(as(:exposure_block), :position),
        asc: call.use_block_hash,
        asc: field(as(:content), :hash)
      ],
      select: %{
        project_id: r.project_id,
        virtual_key_id: r.virtual_key_id,
        session_id: r.derived_session_id,
        agent_id: r.derived_agent_id,
        request_id: r.id,
        requested_at: r.requested_at,
        position: field(as(:exposure_block), :position),
        block_hash: field(as(:content), :hash),
        use_hash: call.use_block_hash,
        byte_len: field(as(:content), :byte_len),
        token_len: field(as(:content), :token_len),
        tokenizer:
          fragment(
            "CASE WHEN octet_length(?) <= 1024 THEN ? END",
            field(as(:content), :tokenizer),
            field(as(:content), :tokenizer)
          ),
        anchor_request_id: type(a.request_id, Ecto.UUID),
        anchor_direction: a.direction,
        anchor_position: a.position,
        anchor_requested_at: type(a.requested_at, :utc_datetime_usec),
        anchor_observed_at: a.observed_at,
        anchor_clock: a.clock,
        label_id: insight.id,
        label_digest: insight.digest_hash,
        taxonomy_version:
          fragment(
            "CASE WHEN octet_length(?) <= 128 THEN ? END",
            insight.taxonomy_version,
            insight.taxonomy_version
          ),
        label_model:
          fragment(
            "CASE WHEN octet_length(?) <= 512 THEN ? END",
            insight.model_id,
            insight.model_id
          ),
        label_updated_at: insight.updated_at
      }
    )
    # Materialized so it is computed once, never rescanned per exposure: with
    # no statistics on fresh rows the planner otherwise inlines it under a
    # nested loop and repeats every group's probe for every request.
    |> with_cte("efficiency_earliest_anchors",
      as: ^earliest_anchors(exposures, input_anchors, output_anchors),
      materialized: true
    )
  end

  # A retained tool result in a complete, verified request, joined to the call
  # that produced it. `restrict` (a page's request ids, a witness window)
  # applies here, so the anchor groups below are this selection's only.
  defp exposures(base, min_bytes) do
    from(r in subquery(base),
      as: :exposure,
      inner_lateral_join: b in subquery(input_positions()),
      as: :exposure_block,
      on: b.actual_len == b.expected_len,
      join: c in ContentBlock,
      as: :content,
      on: c.hash == b.block_hash,
      join: session in "sessions",
      on: session.id == r.derived_session_id,
      join: call in ToolCall,
      as: :replay_call,
      on: call.result_block_hash == c.hash,
      where: session.project_id == r.project_id,
      where: call.session_id == r.derived_session_id,
      where: call.agent_id == r.derived_agent_id,
      where: c.block_type == "tool_result",
      where: c.byte_len >= ^min_bytes,
      where: not is_nil(call.use_message_id),
      where: not is_nil(call.result_message_id),
      where: session.project_scope_state == "verified"
    )
  end

  # Count every logical position in the request before filtering tool results.
  # Doing this in the same scan avoids recounting inherited inputs for each
  # request/sequence pair when the planner underestimates a fresh batch.
  defp input_positions do
    from b in "request_input_blocks",
      join: sequence in "block_sequences",
      on: sequence.gateway_request_id == b.gateway_request_id,
      where: b.gateway_request_id == parent_as(:exposure).id,
      select: %{
        position: b.position,
        block_hash: b.block_hash,
        expected_len: sequence.len,
        actual_len: over(count())
      }
  end

  # The earliest anchor of each (key, session, agent, tool-use block) group the
  # selection holds, probed once per group. A probe per exposure repeated the
  # same group's sort for every request that replays it, so one result replayed
  # across n requests cost n²; a global reduction instead sorts unrelated blocks
  # across the whole corpus. The minimum observed_at qualifies for an
  # occurrence iff any anchor does, so the caller's time predicate keeps the
  # eligibility rule.
  defp earliest_anchors(exposures, input_anchors, output_anchors) do
    groups =
      from([exposure: r, replay_call: call] in exposures,
        distinct: true,
        select: %{
          virtual_key_id: r.virtual_key_id,
          session_id: call.session_id,
          agent_id: call.agent_id,
          use_hash: call.use_block_hash
        }
      )

    from(g in subquery(groups),
      as: :group,
      inner_lateral_join:
        a in subquery(
          from a in subquery(union_all(input_anchors, ^output_anchors)),
            where: a.session_id == parent_as(:group).session_id,
            where: a.agent_id == parent_as(:group).agent_id,
            where: a.block_hash == parent_as(:group).use_hash,
            where: a.virtual_key_id == parent_as(:group).virtual_key_id,
            order_by: [a.observed_at, a.requested_at, a.request_id, a.direction, a.position],
            limit: 1,
            select: a
        ),
      on: true,
      select: %{
        virtual_key_id: g.virtual_key_id,
        session_id: g.session_id,
        agent_id: g.agent_id,
        use_hash: g.use_hash,
        request_id: a.request_id,
        requested_at: a.requested_at,
        observed_at: a.observed_at,
        clock: a.clock,
        direction: a.direction,
        position: a.position
      }
    )
  end

  defp anchors(base, table, direction) do
    query =
      from(r in subquery(base),
        join: b in ^table,
        on: b.gateway_request_id == r.id,
        select: %{
          request_id: r.id,
          requested_at: r.requested_at,
          observed_at:
            fragment(
              "CASE WHEN ? = 'output' THEN coalesce(?, ?) ELSE ? END",
              type(^direction, :string),
              r.completed_at,
              r.requested_at,
              r.requested_at
            ),
          clock:
            fragment(
              "CASE WHEN ? = 'input' THEN 'request_received' WHEN ? IS NOT NULL THEN 'response_completed' ELSE 'response_request_time_fallback' END",
              type(^direction, :string),
              r.completed_at
            ),
          virtual_key_id: r.virtual_key_id,
          session_id: r.derived_session_id,
          agent_id: r.derived_agent_id,
          block_hash: b.block_hash,
          position: b.position,
          direction: type(^direction, :string)
        }
      )

    if direction == "output", do: where(query, [_r, b], b.direction == "output"), else: query
  end

  defp transformed?(request),
    do: request.shape_outcome == "shaped" or request.egress_path not in [nil, "passthrough"]

  @doc """
  Resolve and validate the immutable effective settings recorded by a resumable
  scan. `:type_id` selects the method; its settings join the shared limits.
  """
  @spec configuration(keyword()) :: {:ok, map(), DateTime.t(), DateTime.t()} | {:error, atom()}
  def configuration(opts) do
    until = Keyword.get(opts, :until, DateTime.utc_now())

    since =
      Keyword.get(opts, :since) ||
        if(match?(%DateTime{}, until), do: DateTime.add(until, -7 * 86_400))

    case Method.fetch(Keyword.get(opts, :type_id)) do
      {:ok, method} -> configure(method, opts, since, until)
      :error -> {:error, :invalid_detector_config}
    end
  end

  defp configure(method, opts, since, until) do
    config =
      Map.merge(
        %{
          "experimental" => true,
          "selection" =>
            if(Keyword.get(opts, :paged, false), do: "earliest_keyset", else: "newest_first"),
          "request_limit" => Keyword.get(opts, :request_limit, 500),
          "position_limit" => Keyword.get(opts, :position_limit, 10_000),
          "metadata_byte_limit" => Keyword.get(opts, :metadata_byte_limit, 8 * 1024 * 1024),
          "witness_group_limit" => Keyword.get(opts, :witness_group_limit, 16)
        },
        method.settings(opts)
      )

    valid =
      valid_window?(since, until) and valid_limits?(config) and method.valid_settings?(config)

    if valid, do: {:ok, config, since, until}, else: {:error, :invalid_detector_config}
  end

  defp valid_window?(%DateTime{} = since, %DateTime{} = until),
    do: DateTime.diff(until, since) in 1..(31 * 86_400)

  defp valid_window?(_, _), do: false

  defp valid_limits?(config) do
    Enum.all?(
      [
        {"request_limit", 1, 2000},
        {"position_limit", 1, 20_000},
        {"metadata_byte_limit", 4096, 8 * 1024 * 1024},
        {"witness_group_limit", 1, 100}
      ],
      fn {key, min, max} -> bounded?(config[key], min, max) end
    )
  end

  @doc false
  @spec bounded?(value :: term(), min :: integer(), max :: integer()) :: boolean()
  def bounded?(value, min, max), do: is_integer(value) and value >= min and value <= max
end
