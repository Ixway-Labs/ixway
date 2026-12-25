defmodule Ixway.Efficiency.ToolDefinitionExposure do
  @moduledoc """
  Inventory of large tool definitions repeatedly supplied in request inputs
  (`ixway.tool_definition_exposure`, evidence level `inventory_only`).

  A finding is one definition version (its protected block hash) supplied on
  one key in at least `min_input_requests` distinct complete requests. It
  records supplied bytes and positions, never model-input tokens: whether a
  provider loaded, deferred or expanded a supplied definition is not observed,
  so `loading_state` is always `unknown` and no tokens, cost or savings are
  attributed to it. A renamed or edited definition is a different version.

  Current reads add same-name invocations in the sessions that supplied the
  definition. Those sessions may be partially observed and server-side or
  harness-native calls are absent, so a definition without invocations is
  "not invoked in observed calls", never "unused" or "unnecessary".
  """
  @behaviour Ixway.Efficiency.Detector
  @behaviour Ixway.Efficiency.Method

  import Ecto.Query
  alias Ixway.Efficiency.{Reader, Replay}
  alias Ixway.Observe.ContentBlock
  alias Ixway.Repo

  @impl Ixway.Efficiency.Method
  def type_id, do: "ixway.tool_definition_exposure"

  @impl Ixway.Efficiency.Method
  def type_version, do: "0.1.0"

  @impl Ixway.Efficiency.Method
  def method_version, do: "tool-definition-exposure.v2"

  @impl Ixway.Efficiency.Method
  def grouping_version, do: "tool-definition-group.v1"

  # A request commonly carries tens of definitions that recur on every turn, so
  # a page admits up to 100 definition groups rather than replay's 16.
  @impl Ixway.Efficiency.Method
  def settings(opts) do
    %{
      "type_id" => type_id(),
      "min_definition_bytes" => Keyword.get(opts, :min_definition_bytes, 4096),
      "min_input_requests" => Keyword.get(opts, :min_input_requests, 4),
      "witness_group_limit" => Keyword.get(opts, :witness_group_limit, 100)
    }
  end

  @impl Ixway.Efficiency.Method
  def valid_settings?(config),
    do:
      config["type_id"] == type_id() and
        Reader.bounded?(config["min_definition_bytes"], 1, 16_777_216) and
        Reader.bounded?(config["min_input_requests"], 2, 2000)

  @impl Ixway.Efficiency.Method
  def option_keys, do: [:min_definition_bytes, :min_input_requests]

  @impl Ixway.Efficiency.Method
  def witness_threshold(config), do: config["min_input_requests"]

  @impl Ixway.Efficiency.Method
  def wording do
    %{
      finding_title: "Large tool definition supplied repeatedly",
      issue_title: "Review which tool definitions are supplied to each request",
      recommendation_key: "review_tool_definition_supply.v1",
      recommendation:
        "Review which tool definitions the app or harness supplies on every request. Keep tools needed for recovery, escalation or later stages; where a large definition is rarely invoked, test deferred loading, tool search or a smaller toolset. Whether the provider loaded these definitions is unknown, so compare task outcomes, discovery calls and cache effects before rolling out the change."
    }
  end

  @doc false
  @spec digest(list()) :: String.t()
  defdelegate digest(parts), to: Replay

  @impl Ixway.Efficiency.Method
  def rows_query(base, config, restrict \\ & &1) do
    min_bytes = config["min_definition_bytes"]

    from(r in subquery(base),
      as: :exposure,
      join: b in "request_input_blocks",
      as: :exposure_block,
      on: b.gateway_request_id == r.id,
      join: sequence in "block_sequences",
      on: sequence.gateway_request_id == r.id,
      join: c in ContentBlock,
      as: :content,
      on: c.hash == b.block_hash,
      join: session in "sessions",
      on: session.id == r.derived_session_id,
      where: session.project_id == r.project_id and session.project_scope_state == "verified",
      where: c.block_type == "tool_def",
      where: c.byte_len >= ^min_bytes,
      where:
        fragment(
          "(SELECT count(*) FROM request_input_blocks complete WHERE complete.gateway_request_id = ?) = ?",
          r.id,
          sequence.len
        ),
      order_by: [desc: r.requested_at, asc: r.id, asc: b.position],
      select: %{
        project_id: r.project_id,
        virtual_key_id: r.virtual_key_id,
        session_id: r.derived_session_id,
        agent_id: r.derived_agent_id,
        request_id: r.id,
        requested_at: r.requested_at,
        position: b.position,
        block_hash: c.hash,
        # The paged cursor orders by (position, use_hash, block_hash); one
        # definition fills a position, so this is only a fixed tiebreaker.
        use_hash: c.hash,
        byte_len: c.byte_len,
        token_len: c.token_len,
        tokenizer:
          fragment(
            "CASE WHEN octet_length(?) <= 1024 THEN ? END",
            c.tokenizer,
            c.tokenizer
          )
      }
    )
    |> restrict.()
  end

  @impl Ixway.Efficiency.Method
  def witness_group(row), do: {row.virtual_key_id, row.block_hash}

  @impl Ixway.Efficiency.Method
  def witnesses(_base, [], _config, _since, _until), do: %{}

  # A definition is usually sent on every turn, so its first requests are among
  # the key's first requests: look there before reading the whole window. Only
  # groups that fall short of the threshold there cost a full pass. The result
  # is the same either way, the earliest requests of each group.
  def witnesses(base, rows, config, since, until) do
    groups = rows |> Enum.map(&witness_group/1) |> Enum.uniq()
    found = base |> earliest(groups, since, until) |> first_requests(groups, config)
    enough = config["min_input_requests"]
    short = Enum.reject(groups, &(length(Map.get(found, &1, [])) >= enough))

    base |> eligible(since, until) |> first_requests(short, config) |> then(&Map.merge(found, &1))
  end

  @earliest_requests 40

  # Each key's first requests in the window, one bounded index probe per key.
  defp earliest(base, groups, since, until) do
    keys = groups |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    probe =
      base
      |> eligible(since, until)
      |> where([request: r], r.virtual_key_id == parent_as(:key).id)
      |> order_by([request: r], asc: r.requested_at, asc: r.id)
      |> limit(@earliest_requests)

    from k in "virtual_keys",
      as: :key,
      inner_lateral_join: r in subquery(probe),
      on: true,
      where: k.id in type(^keys, {:array, :binary_id}),
      select: r
  end

  defp eligible(base, since, until) do
    base
    |> where([request: r], r.requested_at >= ^since and r.requested_at < ^until)
    |> where([request: r], r.request_class in ["main", "subagent"])
    |> where([request: r], is_nil(r.shape_outcome) or r.shape_outcome != "shaped")
    |> where([request: r], is_nil(r.egress_path) or r.egress_path == "passthrough")
  end

  defp first_requests(_requests, [], _config), do: %{}

  defp first_requests(requests, groups, config) do
    {keys, hashes} = Enum.unzip(groups)
    predicate = Enum.reduce(groups, dynamic(false), &group_predicate/2)

    query =
      rows_query(requests, config, fn exposures ->
        exposures
        |> where([exposure: r], r.virtual_key_id in type(^Enum.uniq(keys), {:array, :binary_id}))
        |> where([content: c], c.hash in ^Enum.uniq(hashes))
        |> exclude(:order_by)
      end)

    unique_requests =
      from r in subquery(query),
        where: ^predicate,
        distinct: [r.virtual_key_id, r.block_hash, r.request_id],
        order_by: [r.virtual_key_id, r.block_hash, r.request_id, r.position],
        select: r

    ranked =
      from r in subquery(unique_requests),
        windows: [
          group: [
            partition_by: [r.virtual_key_id, r.block_hash],
            order_by: [r.requested_at, r.request_id]
          ]
        ],
        select: merge(r, %{witness_rank: over(row_number(), :group)})

    from(r in subquery(ranked), where: r.witness_rank <= ^config["min_input_requests"])
    |> Repo.all(timeout: 20_000)
    |> Enum.map(&Map.delete(&1, :witness_rank))
    |> Enum.group_by(&witness_group/1)
  end

  defp group_predicate({key, hash}, predicate),
    do: dynamic([r], ^predicate or (r.virtual_key_id == ^key and r.block_hash == ^hash))

  @impl Ixway.Efficiency.Detector
  def candidates(snapshot, config) do
    snapshot.rows
    |> Enum.group_by(&witness_group/1)
    |> Enum.map(fn {_group, rows} -> candidate(rows, snapshot) end)
    |> Enum.filter(&(&1.metrics["distinct_input_requests"] >= config["min_input_requests"]))
    |> Enum.sort_by(& &1.group_key)
  end

  defp candidate(rows, snapshot) do
    first = hd(rows)

    occurrences =
      rows
      |> Enum.uniq_by(&{&1.request_id, &1.position, &1.block_hash})
      |> Enum.sort_by(&{&1.requested_at, &1.request_id, &1.position})
      |> Enum.map(&occurrence/1)

    requests = Enum.uniq_by(occurrences, & &1.request_id)

    %{
      type_id: type_id(),
      type_version: type_version(),
      group_key:
        digest([
          grouping_version(),
          first.project_id,
          first.virtual_key_id,
          hex(first.block_hash)
        ]),
      project_id: first.project_id,
      virtual_key_id: first.virtual_key_id,
      definition_hash: hex(first.block_hash),
      occurrences: occurrences,
      metrics: %{
        "definition_bytes" => first.byte_len,
        "stored_byte_occurrences" => Enum.sum(Enum.map(occurrences, & &1.stored_bytes)),
        "distinct_input_requests" => length(requests),
        "input_positions" => length(occurrences),
        "distinct_sessions" => rows |> Enum.map(& &1.session_id) |> Enum.uniq() |> length(),
        "loading_state" => "unknown",
        "model_input_tokens" => nil,
        "provider_usage" => nil,
        "observed_cost" => nil,
        "estimated_avoidable_cost" => nil,
        "verified_improvement" => nil
      },
      provenance: %{
        "method_version" => method_version(),
        "config_revision" => snapshot.config_revision,
        "observation_confidence" => "reconstructed_input_positions",
        "loading_confidence" => "unknown",
        "avoidability_confidence" => "unknown",
        "execution_time" => nil,
        "accounting_basis" =>
          "supplied_definition_bytes_only; loading_unknown; no_token_or_cost_attribution",
        "representation" =>
          "protected_stored_input; provider_loading_deferral_and_cache_effects_unqualified"
      }
    }
  end

  defp occurrence(row) do
    %{
      occurrence_key:
        Replay.occurrence_key(row.project_id, row.request_id, row.position, row.block_hash),
      request_id: row.request_id,
      position: row.position,
      block_hash: hex(row.block_hash),
      requested_at: row.requested_at,
      stored_bytes: row.byte_len,
      local_tokens: row.token_len,
      tokenizer: row.tokenizer
    }
  end

  @impl Ixway.Efficiency.Method
  def assessment_evidence(candidate), do: %{"definition_hash" => candidate.definition_hash}

  @impl Ixway.Efficiency.Method
  def current_evidence?(base, candidates) do
    footprint =
      Enum.flat_map(candidates, fn candidate ->
        Enum.map(candidate.occurrences, fn o ->
          %{
            "request_id" => o.request_id,
            "key_id" => candidate.virtual_key_id,
            "position" => o.position,
            "hash" => o.block_hash,
            "bytes" => o.stored_bytes
          }
        end)
      end)
      |> Enum.uniq()

    matched =
      Repo.one(
        from r in subquery(base),
          join: b in "request_input_blocks",
          on: b.gateway_request_id == r.id,
          join: c in "content_blocks",
          on: c.hash == b.block_hash,
          join: sequence in "block_sequences",
          on: sequence.gateway_request_id == r.id,
          join: session in "sessions",
          on: session.id == r.derived_session_id,
          where: r.request_class in ["main", "subagent"],
          where: is_nil(r.shape_outcome) or r.shape_outcome != "shaped",
          where: is_nil(r.egress_path) or r.egress_path == "passthrough",
          where: session.project_id == r.project_id and session.project_scope_state == "verified",
          where: c.block_type == "tool_def",
          where:
            fragment(
              "(SELECT count(*) FROM request_input_blocks complete WHERE complete.gateway_request_id = ?) = ?",
              r.id,
              sequence.len
            ),
          where:
            fragment(
              "EXISTS (SELECT 1 FROM jsonb_to_recordset(?::jsonb) AS fp(request_id text, key_id text, position integer, hash text, bytes bigint) WHERE fp.request_id::uuid = ? AND fp.key_id::uuid = ? AND fp.position = ? AND fp.hash = encode(?, 'hex') AND fp.bytes = ?)",
              ^footprint,
              r.id,
              r.virtual_key_id,
              b.position,
              b.block_hash,
              c.byte_len
            ),
          select: count()
      )

    matched == length(footprint)
  end

  # Same-name invocations are matched per (supplying session, definition name),
  # so a union of several definitions never credits one tool's calls to another.
  # Logical calls (ADR-0285): a tool a code-mode program called was invoked,
  # and so was the program's own tool.
  @invocations_sql """
  WITH supplied AS (
    SELECT DISTINCT r.derived_session_id AS session_id, c.tool_name
    FROM unnest($1::uuid[], $2::bytea[]) AS p(request_id, hash)
    JOIN gateway_requests r ON r.id = p.request_id
    JOIN content_blocks c ON c.hash = p.hash
    WHERE r.id = ANY($3::uuid[]) AND r.derived_session_id IS NOT NULL
      AND c.tool_name IS NOT NULL
  ), invoked AS (
    SELECT s.session_id, s.tool_name, count(t.id) AS calls
    FROM supplied s
    LEFT JOIN logical_tool_calls t ON t.session_id = s.session_id AND t.tool_name = s.tool_name
    GROUP BY s.session_id, s.tool_name
  )
  SELECT count(DISTINCT session_id)::bigint,
         coalesce(sum(calls), 0)::bigint,
         count(*) FILTER (WHERE calls = 0)::bigint,
         count(*)::bigint
  FROM invoked
  """

  @impl Ixway.Efficiency.Method
  def metrics(occurrences, requests) do
    request_ids = Enum.map(requests, &Ecto.UUID.dump!(&1.id))

    {sessions, calls, uninvoked, pairs} =
      case occurrences do
        [] ->
          {0, 0, 0, 0}

        _ ->
          %{rows: [[sessions, calls, uninvoked, pairs]]} =
            Repo.query!(
              @invocations_sql,
              [
                Enum.map(occurrences, &Ecto.UUID.dump!(&1.request_id)),
                Enum.map(occurrences, & &1.block_hash),
                request_ids
              ],
              timeout: 5_000
            )

          {sessions, calls, uninvoked, pairs}
      end

    %{
      "distinct_requests" => length(requests),
      "positions" => length(occurrences),
      "definitions" => occurrences |> Enum.map(& &1.block_hash) |> Enum.uniq() |> length(),
      "definition_bytes" => single(Enum.map(occurrences, & &1.stored_bytes)),
      "stored_byte_occurrences" => Enum.sum(Enum.map(occurrences, & &1.stored_bytes)),
      "supplying_sessions" => sessions,
      "same_name_invocations" => calls,
      "supplied_without_observed_invocation" => uninvoked,
      "supplied_definition_sessions" => pairs,
      "loading_state" => "unknown",
      "invocation_coverage" =>
        "observed calls in supplying sessions; partial sessions and server-side or harness-native calls may be missing",
      "cost_basis" => Enum.map(requests, & &1.cost_basis) |> Enum.uniq(),
      "cache_classes" => Enum.frequencies_by(requests, &(&1.cache_miss_class || "unknown")),
      "accounting_basis" =>
        "supplied definition bytes over unique whole requests; loading is unknown, so no input tokens or cost are attributed; do not add across findings",
      "model_input_tokens" => nil,
      "avoidable_cost_usd" => nil,
      "verified_savings_usd" => nil,
      "analysis_overhead_usd" => nil,
      "implementation_cost_usd" => nil
    }
  end

  defp single(values) do
    case Enum.uniq(values) do
      [value] -> value
      _ -> nil
    end
  end

  defp hex(hash), do: Base.encode16(hash, case: :lower)
end
