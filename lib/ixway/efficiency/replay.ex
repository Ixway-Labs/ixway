defmodule Ixway.Efficiency.Replay do
  @moduledoc """
  Experimental large paired result exposure, measured in protected stored input
  positions. Repetition demonstrates exposure, never unnecessary execution or
  avoidable spend. Necessary references and skill instructions remain review
  opportunities with unknown avoidability.

  Identity uses original carrier/position anchors, not reminted call, message,
  session or agent UUIDs. Occurrences have an independent request/position/hash
  identity shared by overlapping findings; monetary totals are never additive.
  """
  @behaviour Ixway.Efficiency.Detector
  @behaviour Ixway.Efficiency.Method

  import Ecto.Query
  alias Ixway.Efficiency.{Accounting, Reader}
  alias Ixway.Efficiency.Reader.Witnesses
  alias Ixway.Repo

  @impl Ixway.Efficiency.Method
  def type_id, do: "ixway.tool_result_replay"

  @impl Ixway.Efficiency.Method
  def type_version, do: "0.2.0"

  @doc "The executed measurement revision, separate from catalog semantics."
  @impl Ixway.Efficiency.Method
  @spec method_version() :: String.t()
  def method_version, do: "tool-result-replay.v1"

  @impl Ixway.Efficiency.Method
  def grouping_version, do: "replay-group.v1"

  # These two keys, with the shared reader limits, are the whole replay
  # configuration: its revision hash and scan cursors predate other types.
  @impl Ixway.Efficiency.Method
  def settings(opts) do
    %{
      "min_result_bytes" => Keyword.get(opts, :min_result_bytes, 16_384),
      "min_input_requests" => Keyword.get(opts, :min_input_requests, 4)
    }
  end

  @impl Ixway.Efficiency.Method
  def valid_settings?(config),
    do:
      Reader.bounded?(config["min_result_bytes"], 1, 16_777_216) and
        Reader.bounded?(config["min_input_requests"], 2, 2000)

  @impl Ixway.Efficiency.Method
  def option_keys, do: [:min_result_bytes, :min_input_requests]

  @impl Ixway.Efficiency.Method
  def witness_threshold(config), do: config["min_input_requests"]

  @impl Ixway.Efficiency.Method
  defdelegate rows_query(base, config, restrict), to: Reader

  @impl Ixway.Efficiency.Method
  defdelegate witness_group(row), to: Witnesses, as: :group

  @impl Ixway.Efficiency.Method
  defdelegate witnesses(base, rows, config, since, until), to: Witnesses, as: :read

  @impl Ixway.Efficiency.Method
  def assessment_evidence(candidate) do
    %{
      "anchor_request_id" => candidate.anchor_request_id,
      "anchor_direction" => candidate.anchor_direction,
      "anchor_position" => candidate.anchor_position,
      "result_hash" => candidate.result_hash
    }
  end

  # Prompt caches match a prefix: a result shortened before it enters history
  # leaves later prefixes stable, while removing or compacting it afterwards
  # breaks the cache from that point and can prompt a re-read. The key is the
  # recommendation's identity (it groups issues), not its copy, so a wording
  # change keeps it.
  @impl Ixway.Efficiency.Method
  def wording do
    %{
      finding_title: "Large tool result replay",
      issue_title: "Review tool results retained in conversation history",
      recommendation_key: "review_tool_result_retention.v1",
      recommendation:
        "Review how large tool results enter conversation history. Keep necessary references and skill instructions; where a result is not needed in full, test shortening it at the source, such as a harness output limit or a tool that returns a summary, tail or search match instead of the whole file. Avoid removing or compacting results already in history as a cost fix: that invalidates the cached prefix from that point, and the agent may fetch the content again. Compare task outcomes before rolling out the change; a shorter result can hide what the agent needed. The tool name alone does not identify who controls the current prompt."
    }
  end

  @impl Ixway.Efficiency.Method
  def metrics(occurrences, requests) do
    %{
      "distinct_requests" => length(requests),
      "positions" => length(occurrences),
      "result_bytes" => result_bytes(occurrences),
      "later_requests_in_retained_window" => max(length(requests) - 1, 0),
      "stored_byte_occurrences" => Enum.sum(Enum.map(occurrences, & &1.stored_bytes)),
      "cost_basis" => Enum.map(requests, & &1.cost_basis) |> Enum.uniq(),
      "cache_classes" => Enum.frequencies_by(requests, &(&1.cache_miss_class || "unknown")),
      "accounting_basis" =>
        "unique whole requests; associated cost is not attributed to this result; do not add across findings",
      "avoidable_cost_usd" => nil,
      "verified_savings_usd" => nil,
      "analysis_overhead_usd" => nil,
      "implementation_cost_usd" => nil
    }
    |> Map.merge(Accounting.metrics(occurrences, requests))
  end

  defp result_bytes(occurrences) do
    case occurrences |> Enum.map(& &1.stored_bytes) |> Enum.uniq() do
      [bytes] -> bytes
      _ -> nil
    end
  end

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
            "bytes" => o.stored_bytes,
            "use_hash" => candidate.use_hash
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
          where: c.block_type == "tool_result",
          where:
            fragment(
              "(SELECT count(*) FROM request_input_blocks complete WHERE complete.gateway_request_id = ?) = ?",
              r.id,
              sequence.len
            ),
          where:
            fragment(
              "EXISTS (SELECT 1 FROM jsonb_to_recordset(?::jsonb) AS fp(request_id text, key_id text, position integer, hash text, bytes bigint, use_hash text) WHERE fp.request_id::uuid = ? AND fp.key_id::uuid = ? AND fp.position = ? AND fp.hash = encode(?, 'hex') AND fp.bytes = ? AND EXISTS (SELECT 1 FROM tool_calls call WHERE call.session_id = ? AND call.agent_id = ? AND call.result_block_hash = ? AND encode(call.use_block_hash, 'hex') = fp.use_hash AND call.use_message_id IS NOT NULL AND call.result_message_id IS NOT NULL))",
              ^footprint,
              r.id,
              r.virtual_key_id,
              b.position,
              b.block_hash,
              c.byte_len,
              r.derived_session_id,
              r.derived_agent_id,
              b.block_hash
            ),
          select: count()
      )

    matched == length(footprint)
  end

  @impl Ixway.Efficiency.Detector
  @spec candidates(map(), map()) :: [map()]
  def candidates(snapshot, config) do
    snapshot.rows
    |> Enum.group_by(&group_key/1)
    |> Enum.map(fn {key, rows} -> candidate(key, rows, snapshot) end)
    |> Enum.filter(&(&1.metrics["distinct_input_requests"] >= config["min_input_requests"]))
    |> Enum.sort_by(& &1.group_key)
  end

  @doc "A shared accounting footprint independent of detector and call identities."
  @spec occurrence_key(Ecto.UUID.t(), Ecto.UUID.t(), non_neg_integer(), binary()) :: String.t()
  def occurrence_key(project_id, request_id, position, hash),
    do: digest(["input-position.v1", project_id, request_id, position, hex(hash)])

  @doc false
  @spec digest(list()) :: String.t()
  def digest(parts),
    do: :crypto.hash(:sha256, Jason.encode!(parts)) |> Base.encode16(case: :lower)

  defp group_key(row),
    do:
      digest([
        "replay-group.v1",
        row.project_id,
        row.virtual_key_id,
        row.anchor_request_id,
        row.anchor_direction,
        row.anchor_position,
        hex(row.block_hash)
      ])

  defp candidate(key, rows, snapshot) do
    first = hd(rows)

    occurrences =
      rows
      |> Enum.uniq_by(&{&1.request_id, &1.position, &1.block_hash})
      |> Enum.sort_by(&{&1.requested_at, &1.request_id, &1.position})
      |> Enum.map(&occurrence/1)

    requests = Enum.uniq_by(occurrences, & &1.request_id)
    local_counts = Enum.map(occurrences, & &1.local_tokens)

    %{
      type_id: type_id(),
      type_version: type_version(),
      group_key: key,
      project_id: first.project_id,
      virtual_key_id: first.virtual_key_id,
      anchor_request_id: first.anchor_request_id,
      anchor_direction: first.anchor_direction,
      anchor_position: first.anchor_position,
      use_hash: hex(first.use_hash),
      result_hash: hex(first.block_hash),
      occurrences: occurrences,
      metrics: %{
        "stored_result_bytes" => first.byte_len,
        "stored_byte_occurrences" => Enum.sum(Enum.map(occurrences, & &1.stored_bytes)),
        "distinct_input_requests" => length(requests),
        "input_positions" => length(occurrences),
        "later_input_requests" => max(length(requests) - 1, 0),
        "local_token_occurrences" =>
          if(
            Enum.all?(occurrences, &is_binary(&1.tokenizer)) and
              length(Enum.uniq(Enum.map(occurrences, & &1.tokenizer))) == 1,
            do: sum_known(local_counts)
          ),
        "provider_usage" => nil,
        "observed_cost" => nil,
        "estimated_avoidable_cost" => nil,
        "verified_improvement" => nil
      },
      provenance: %{
        "method_version" => method_version(),
        "config_revision" => snapshot.config_revision,
        "observation_confidence" => "reconstructed_input_positions",
        "avoidability_confidence" => "unknown",
        "execution_provenance" =>
          if(first.anchor_direction == "output",
            do: "observed_upstream_response",
            else: "first_discovered_in_submitted_history"
          ),
        "execution_time" => nil,
        "first_seen_at" => iso(first.anchor_observed_at),
        "first_seen_clock" => first.anchor_clock,
        "observation_order_known" => first.anchor_clock != "response_request_time_fallback",
        "call_label_refs" => label_refs(rows),
        "accounting_basis" =>
          "union_of_request_input_positions; opportunity_estimates_not_additive",
        "representation" =>
          "protected_stored_input; upstream_visibility_and_cache_effects_unqualified"
      }
    }
  end

  defp occurrence(row) do
    %{
      occurrence_key:
        occurrence_key(row.project_id, row.request_id, row.position, row.block_hash),
      request_id: row.request_id,
      position: row.position,
      block_hash: hex(row.block_hash),
      requested_at: row.requested_at,
      stored_bytes: row.byte_len,
      local_tokens: row.token_len,
      tokenizer: row.tokenizer
    }
  end

  defp label_refs(rows) do
    rows
    |> Enum.reject(&is_nil(&1.label_id))
    |> Enum.map(fn row ->
      %{
        "id" => row.label_id,
        "digest" => hex(row.label_digest),
        "taxonomy_version" => row.taxonomy_version,
        "model_id" => row.label_model,
        "updated_at" => iso(row.label_updated_at)
      }
    end)
    |> Enum.uniq()
  end

  defp sum_known(counts), do: if(Enum.all?(counts, &is_integer/1), do: Enum.sum(counts))
  defp iso(nil), do: nil
  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at)
  defp hex(nil), do: nil
  defp hex(hash), do: Base.encode16(hash, case: :lower)
end
