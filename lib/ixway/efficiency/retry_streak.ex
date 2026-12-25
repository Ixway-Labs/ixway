defmodule Ixway.Efficiency.RetryStreak do
  @moduledoc """
  Repeated failed attempts at one tool operation (`ixway.retry_streak`, evidence
  level `not_qualified`).

  The attempt layer is the agent's own tool calls, read as logical calls
  (`Ixway.Observe.LogicalToolCall`): a call a Codex code-mode program made is
  an attempt in its own right, and the program that made it is not counted
  again (ADR-0285). One logical operation is one agent calling one tool name
  with one input: equal `input_sha256` digests, so a revised command is a
  different operation, not a retry. A call whose error state or input digest
  is unknown abstains; it counts neither way. Several calls in one program
  share its result block, so they share an occurrence position.

  A finding is an operation with at least `min_failed_attempts` failed calls
  and no observed success with the same input in that agent. A retry that
  eventually succeeded (backoff, transient recovery) is the catalog's control
  case and is excluded, which also makes a result repeated after success
  ("listing a directory again") invisible here. Each attempt is its failed
  result block at the input position of the first request that carried it.

  Ordering comes from the thread, never transcript timestamps, so execution
  time and retry pacing are unknown. No tokens, cost or avoidable attempts are
  attributed: only a counterfactual retry policy could define those.
  """
  @behaviour Ixway.Efficiency.Detector
  @behaviour Ixway.Efficiency.Method

  import Ecto.Query
  alias Ixway.Efficiency.{Reader, Replay}
  alias Ixway.Observe.{ContentBlock, LogicalToolCall, Message}
  alias Ixway.Repo

  @max_excluded_tools 32

  @impl Ixway.Efficiency.Method
  def type_id, do: "ixway.retry_streak"

  @impl Ixway.Efficiency.Method
  def type_version, do: "0.1.0"

  @impl Ixway.Efficiency.Method
  def method_version, do: "retry-streak.v2"

  @impl Ixway.Efficiency.Method
  def grouping_version, do: "retry-operation-group.v1"

  @impl Ixway.Efficiency.Method
  def settings(opts) do
    %{
      "type_id" => type_id(),
      "min_failed_attempts" => Keyword.get(opts, :min_failed_attempts, 3),
      "excluded_tools" => opts |> Keyword.get(:excluded_tools, []) |> Enum.sort(),
      "witness_group_limit" => Keyword.get(opts, :witness_group_limit, 100)
    }
  end

  @impl Ixway.Efficiency.Method
  def valid_settings?(config),
    do:
      config["type_id"] == type_id() and
        Reader.bounded?(config["min_failed_attempts"], 2, 1000) and
        valid_tools?(config["excluded_tools"])

  defp valid_tools?(tools) when is_list(tools) and length(tools) <= @max_excluded_tools,
    do: Enum.all?(tools, &(is_binary(&1) and byte_size(&1) in 1..256))

  defp valid_tools?(_tools), do: false

  @impl Ixway.Efficiency.Method
  def option_keys, do: [:min_failed_attempts, :excluded_tools]

  @impl Ixway.Efficiency.Method
  def witness_threshold(config), do: config["min_failed_attempts"]

  @impl Ixway.Efficiency.Method
  def wording do
    %{
      finding_title: "Same tool call failed repeatedly",
      issue_title: "Review tool calls that fail the same way repeatedly",
      recommendation_key: "review_repeated_tool_failures.v1",
      recommendation:
        "Review operations an agent retried with an identical input and never saw succeed. Clearer tool errors, a precondition check or a bounded retry policy may stop the repeats; keep retries that recover from rate limits or transient failures. Retry timing and policy are not observed, so compare task completion and recovery under any change."
    }
  end

  @impl Ixway.Efficiency.Method
  def rows_query(base, config, restrict \\ & &1) do
    excluded = config["excluded_tools"]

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
      join: call in LogicalToolCall,
      as: :retry_call,
      on: call.result_block_hash == c.hash,
      join: m in Message,
      on: m.id == call.result_message_id,
      where: session.project_id == r.project_id and session.project_scope_state == "verified",
      where: call.session_id == r.derived_session_id and call.agent_id == r.derived_agent_id,
      # The first request whose input carried the result is the attempt's one
      # position; later requests only replay it.
      where: m.first_request_id == r.id,
      where: c.block_type == "tool_result",
      where: call.is_error == true and not call.has_nested,
      where: not is_nil(call.input_sha256) and not is_nil(call.tool_name),
      where: call.tool_name not in ^excluded,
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
        use_hash: call.use_block_hash,
        byte_len: c.byte_len,
        token_len: c.token_len,
        tokenizer:
          fragment(
            "CASE WHEN octet_length(?) <= 1024 THEN ? END",
            c.tokenizer,
            c.tokenizer
          ),
        tool_name:
          fragment("CASE WHEN octet_length(?) <= 256 THEN ? END", call.tool_name, call.tool_name),
        input_sha256: call.input_sha256,
        result_sha256: call.result_sha256,
        recovered:
          fragment(
            "EXISTS (SELECT 1 FROM logical_tool_calls ok WHERE ok.agent_id = ? AND ok.tool_name = ? AND ok.input_sha256 = ? AND ok.is_error = false)",
            call.agent_id,
            call.tool_name,
            call.input_sha256
          )
      }
    )
    |> restrict.()
  end

  @impl Ixway.Efficiency.Method
  def witness_group(row),
    do: {row.virtual_key_id, row.agent_id, row.tool_name, row.input_sha256}

  @impl Ixway.Efficiency.Method
  def witnesses(_base, [], _config, _since, _until), do: %{}

  def witnesses(base, rows, config, since, until) do
    groups = rows |> Enum.map(&witness_group/1) |> Enum.uniq()
    digests = groups |> Enum.map(&elem(&1, 3)) |> Enum.uniq()
    predicate = Enum.reduce(groups, dynamic(false), &group_predicate/2)

    query =
      rows_query(base, config, fn attempts ->
        attempts
        |> where([retry_call: call], call.input_sha256 in ^digests)
        |> where([exposure: r], r.requested_at >= ^since and r.requested_at < ^until)
        |> where([exposure: r], r.request_class in ["main", "subagent"])
        |> where([exposure: r], is_nil(r.shape_outcome) or r.shape_outcome != "shaped")
        |> where([exposure: r], is_nil(r.egress_path) or r.egress_path == "passthrough")
        |> exclude(:order_by)
      end)

    ranked =
      from r in subquery(query),
        where: ^predicate,
        windows: [
          group: [
            partition_by: [r.virtual_key_id, r.agent_id, r.tool_name, r.input_sha256],
            order_by: [r.requested_at, r.request_id, r.position]
          ]
        ],
        select: merge(r, %{witness_rank: over(row_number(), :group)})

    from(r in subquery(ranked), where: r.witness_rank <= ^config["min_failed_attempts"])
    |> Repo.all(timeout: 20_000)
    |> Enum.map(&Map.delete(&1, :witness_rank))
    |> Enum.group_by(&witness_group/1)
  end

  defp group_predicate({key, agent, tool, digest}, predicate),
    do:
      dynamic(
        [r],
        ^predicate or
          (r.virtual_key_id == ^key and r.agent_id == ^agent and r.tool_name == ^tool and
             r.input_sha256 == ^digest)
      )

  @impl Ixway.Efficiency.Detector
  def candidates(snapshot, config) do
    snapshot.rows
    |> Enum.group_by(&witness_group/1)
    |> Enum.reject(fn {_group, rows} -> Enum.any?(rows, & &1.recovered) end)
    |> Enum.map(fn {_group, rows} -> candidate(rows, snapshot) end)
    |> Enum.filter(&(&1.metrics["failed_attempts"] >= config["min_failed_attempts"]))
    |> Enum.sort_by(& &1.group_key)
  end

  defp candidate(rows, snapshot) do
    first = hd(rows)

    occurrences =
      rows
      |> Enum.uniq_by(& &1.block_hash)
      |> Enum.sort_by(&{&1.requested_at, &1.request_id, &1.position})
      |> Enum.map(&occurrence/1)

    results = rows |> Enum.uniq_by(& &1.block_hash) |> Enum.map(& &1.result_sha256)

    %{
      type_id: type_id(),
      type_version: type_version(),
      group_key:
        digest([
          grouping_version(),
          first.project_id,
          first.virtual_key_id,
          first.agent_id,
          first.tool_name,
          hex(first.input_sha256)
        ]),
      project_id: first.project_id,
      virtual_key_id: first.virtual_key_id,
      operation_hash: hex(first.input_sha256),
      occurrences: occurrences,
      metrics: %{
        "tool_name" => first.tool_name,
        "failed_attempts" => length(occurrences),
        "distinct_input_requests" =>
          occurrences |> Enum.map(& &1.request_id) |> Enum.uniq() |> length(),
        "distinct_error_results" => distinct_known(results),
        "identical_error_results" => identical?(results),
        "eventual_outcome" => "no_success_observed",
        "stored_result_bytes" => Enum.sum(Enum.map(occurrences, & &1.stored_bytes)),
        "execution_time" => nil,
        "model_input_tokens" => nil,
        "observed_cost" => nil,
        "estimated_avoidable_cost" => nil,
        "verified_improvement" => nil
      },
      provenance: %{
        "method_version" => method_version(),
        "config_revision" => snapshot.config_revision,
        "observation_confidence" => "accreted_tool_calls_with_known_error_state",
        "attempt_layer" => "agent_tool_call",
        "operation_identity" => "agent_tool_name_canonical_input_digest",
        "avoidability_confidence" => "unknown",
        "execution_time" => nil,
        "accounting_basis" =>
          "failed attempt count only; no token, cost or avoidable-attempt attribution",
        "representation" =>
          "thread order; retry timing, backoff policy and transport retries unobserved"
      }
    }
  end

  defp distinct_known(results) do
    if Enum.any?(results, &is_nil/1), do: nil, else: results |> Enum.uniq() |> length()
  end

  defp identical?(results) do
    if Enum.any?(results, &is_nil/1), do: nil, else: length(Enum.uniq(results)) == 1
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

  @doc false
  @spec digest(list()) :: String.t()
  defdelegate digest(parts), to: Replay

  @impl Ixway.Efficiency.Method
  def assessment_evidence(candidate), do: %{"operation_hash" => candidate.operation_hash}

  # Every occurrence must still be a failed result at its first request's
  # position, and the operation must still have no observed success.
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
          join: call in LogicalToolCall,
          on: call.result_block_hash == c.hash,
          join: m in Message,
          on: m.id == call.result_message_id,
          join: session in "sessions",
          on: session.id == r.derived_session_id,
          where: r.request_class in ["main", "subagent"],
          where: is_nil(r.shape_outcome) or r.shape_outcome != "shaped",
          where: is_nil(r.egress_path) or r.egress_path == "passthrough",
          where: session.project_id == r.project_id and session.project_scope_state == "verified",
          where: call.agent_id == r.derived_agent_id and m.first_request_id == r.id,
          where: call.is_error == true and not call.has_nested and not is_nil(call.input_sha256),
          where:
            fragment(
              "NOT EXISTS (SELECT 1 FROM logical_tool_calls ok WHERE ok.agent_id = ? AND ok.tool_name = ? AND ok.input_sha256 = ? AND ok.is_error = false)",
              call.agent_id,
              call.tool_name,
              call.input_sha256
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

  # Read-time state of the attempts: the same operation may have succeeded
  # since the finding was recorded, which is reported, never hidden. Equal
  # result text under somebody else's key is not part of this finding.
  @attempts_sql """
  WITH attempts AS (
    SELECT DISTINCT t.agent_id, t.tool_name, t.input_sha256, t.result_sha256, t.result_block_hash
    FROM logical_tool_calls t
    JOIN sessions s ON s.id = t.session_id
    WHERE s.virtual_key_id IN (SELECT r.virtual_key_id FROM gateway_requests r WHERE r.id = ANY($2::uuid[]))
      AND t.result_block_hash = ANY($1::bytea[]) AND t.is_error = true AND NOT t.has_nested
  ), operations AS (
    SELECT DISTINCT agent_id, tool_name, input_sha256 FROM attempts
  )
  SELECT (SELECT count(*) FROM attempts)::bigint,
         (SELECT count(*) FROM operations)::bigint,
         (SELECT count(DISTINCT result_sha256) FROM attempts)::bigint,
         (SELECT count(*) FROM attempts WHERE result_sha256 IS NULL)::bigint,
         (SELECT count(*) FROM operations o WHERE EXISTS (
            SELECT 1 FROM logical_tool_calls ok WHERE ok.agent_id = o.agent_id AND ok.tool_name = o.tool_name
              AND ok.input_sha256 = o.input_sha256 AND ok.is_error = false))::bigint,
         (SELECT array_agg(DISTINCT tool_name ORDER BY tool_name) FROM operations)
  """

  @impl Ixway.Efficiency.Method
  def metrics(occurrences, requests) do
    {attempts, operations, errors, unknown, recovered, tools} =
      case occurrences do
        [] ->
          {0, 0, 0, 0, 0, []}

        _ ->
          %{rows: [[attempts, operations, errors, unknown, recovered, tools]]} =
            Repo.query!(
              @attempts_sql,
              [
                occurrences |> Enum.map(& &1.block_hash) |> Enum.uniq(),
                Enum.map(requests, &Ecto.UUID.dump!(&1.id))
              ],
              timeout: 5_000
            )

          {attempts, operations, errors, unknown, recovered, tools || []}
      end

    %{
      "distinct_requests" => length(requests),
      "positions" => length(occurrences),
      "failed_attempts" => attempts,
      "operations" => operations,
      "tool_names" => Enum.take(tools, 20),
      "distinct_error_results" => if(unknown > 0, do: nil, else: errors),
      "operations_since_succeeded" => recovered,
      "stored_result_bytes" => Enum.sum(Enum.map(occurrences, & &1.stored_bytes)),
      "execution_time" => nil,
      "attempt_coverage" =>
        "agent tool calls with known error state and input digest; transport and gateway retries are not counted",
      "cost_basis" => Enum.map(requests, & &1.cost_basis) |> Enum.uniq(),
      "accounting_basis" =>
        "failed attempts of identical operations without observed success; no tokens or cost are attributed; do not add across findings",
      "model_input_tokens" => nil,
      "avoidable_cost_usd" => nil,
      "verified_savings_usd" => nil,
      "analysis_overhead_usd" => nil,
      "implementation_cost_usd" => nil
    }
  end

  defp hex(hash), do: Base.encode16(hash, case: :lower)
end
