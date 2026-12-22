defmodule Ixway.Observe.Extract.Pilot.Corpus do
  @moduledoc """
  Read-only historical pilot cohorts using production digest readers.

  Export uses a repeatable-read snapshot. Sampling balances incumbent label
  combinations, with unique content and at most five turns per session. This is
  a diagnostic cohort, not a traffic-frequency estimate. Historical labels are
  comparison data, never human truth. Category fields and soft products are
  withheld from session state; generated turn summaries remain a dependency.
  """
  import Ecto.Query
  alias Ixway.Observe.{Agent, Message, RequestRecord, Session}
  alias Ixway.Observe.Extract.{Detectors, Digest, Eligibility, LabeledSession, LabeledTurn}
  alias Ixway.Observe.Extract.Pilot.Schema
  alias Ixway.Observe.Extract.{SessionDigest, SessionInsight, TurnInsight, WorkProduct}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.Config

  @doc "Samples distinct historical digests from one read-only snapshot for offline comparison."
  @spec export(options :: keyword()) :: map()
  def export(options \\ []) do
    {:ok, corpus} =
      Repo.transaction(
        fn ->
          Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
          Repo.query!("SET LOCAL statement_timeout = '30s'")
          collect(options)
        end,
        timeout: 300_000
      )

    corpus
  end

  defp collect(options) do
    pool = Keyword.get(options, :pool, 2_000)
    keys = Keyword.get(options, :key_ids, [])
    turns = turn_candidates(keys, pool)
    sessions = session_candidates(keys, pool)
    {turn_items, turn_skips} = load(turns, options[:turns] || 100, &turn/1)
    {session_items, session_skips} = load(sessions, options[:sessions] || 30, &session/1)
    items = turn_items ++ session_items
    session_ids = items |> Enum.map(& &1["session_id"]) |> Enum.uniq()

    local_only =
      Repo.all(
        from r in RequestRecord,
          where: r.derived_session_id in ^session_ids,
          where: fragment("? #>> '{constraints,residency}' = 'local_only'", r.routing_decision),
          distinct: true,
          select: r.derived_session_id
      )
      |> MapSet.new()

    items =
      items
      |> Enum.map(&Map.put(&1, "local_only", MapSet.member?(local_only, &1["session_id"])))
      |> partition()

    %{
      "format" => "ixway.extraction-pilot-corpus.v1",
      "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "schema" => Schema.default(),
      "sampling" => %{
        "method" => "balanced incumbent label combinations; not prevalence weighted",
        "pool_limit" => pool,
        "key_ids" => keys,
        "turn_candidates" => length(turns),
        "session_candidates" => length(sessions),
        "turn_skipped" => turn_skips,
        "session_skipped" => session_skips
      },
      "items" => items
    }
  end

  defp turn_candidates(keys, pool) do
    excluded = Eligibility.excluded_classes()

    query =
      from lt in LabeledTurn,
        join: ti in TurnInsight,
        on: ti.id == lt.turn_insight_id,
        join: m in Message,
        on: m.id == lt.turn_id,
        join: a in Agent,
        on: a.id == m.agent_id,
        join: s in Session,
        on: s.id == a.session_id,
        as: :session,
        join: r in RequestRecord,
        on: r.id == m.first_request_id,
        where: r.request_class not in ^excluded,
        order_by: [desc: lt.inserted_at, asc: lt.turn_id],
        limit: ^pool,
        select: %{
          id: lt.turn_id,
          session_id: type(s.id, Ecto.UUID),
          key_id: s.virtual_key_id,
          harness: s.harness,
          hash: coalesce(ti.source_digest_hash, ti.digest_hash),
          model: ti.model_id,
          taxonomy: ti.taxonomy_version,
          baseline: %{activity: ti.activity, domain: ti.domain}
        }

    query |> scope(keys) |> Repo.all()
  end

  defp session_candidates(keys, pool) do
    query =
      from ls in LabeledSession,
        join: si in SessionInsight,
        on: si.id == ls.session_insight_id,
        join: s in Session,
        on: s.id == ls.session_id,
        as: :session,
        order_by: [desc: ls.inserted_at, asc: ls.session_id],
        limit: ^pool,
        select: %{
          id: type(s.id, Ecto.UUID),
          session_id: type(s.id, Ecto.UUID),
          key_id: s.virtual_key_id,
          harness: s.harness,
          hash: coalesce(si.source_digest_hash, si.session_key_hash),
          model: si.model_id,
          taxonomy: si.taxonomy_version,
          baseline: %{
            activity: si.primary_activity,
            domain: si.primary_domain,
            archetype: si.archetype,
            outcome: si.outcome
          }
        }

    query |> scope(keys) |> Repo.all()
  end

  defp scope(query, []), do: query
  defp scope(query, keys), do: where(query, [session: s], s.virtual_key_id in ^keys)

  @doc "Deterministic round-robin of historical category combinations."
  @spec balanced(candidates :: list()) :: list()
  def balanced(candidates) do
    candidates
    |> Enum.group_by(&{&1.harness, &1.baseline})
    |> Enum.sort_by(fn {group, _rows} -> Config.fingerprint(group) end)
    |> Enum.flat_map(fn {_group, rows} ->
      rows |> Enum.sort_by(&Config.fingerprint(&1.id)) |> Enum.with_index()
    end)
    |> Enum.sort_by(fn {row, index} -> {index, Config.fingerprint(row.id)} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp load(rows, limit, loader) do
    rows
    |> balanced()
    |> Enum.reduce_while({[], %{}, MapSet.new(), %{}}, fn row, {items, skips, seen, counts} ->
      cond do
        length(items) >= limit ->
          {:halt, {items, skips, seen, counts}}

        MapSet.member?(seen, row.hash) ->
          {:cont, {items, bump(skips, "duplicate"), seen, counts}}

        Map.get(counts, row.session_id, 0) >= 5 ->
          {:cont, {items, bump(skips, "session_cap"), seen, counts}}

        true ->
          load_row(row, loader, items, skips, seen, counts)
      end
    end)
    |> then(fn {items, skips, _seen, _counts} -> {Enum.reverse(items), skips} end)
  end

  defp load_row(row, loader, items, skips, seen, counts) do
    case loader.(row) do
      {:ok, item} ->
        {:cont, {[item | items], skips, MapSet.put(seen, row.hash), bump(counts, row.session_id)}}

      {:error, reason} ->
        {:cont, {items, bump(skips, to_string(reason)), seen, counts}}
    end
  end

  defp bump(map, key), do: Map.update(map, key, 1, &(&1 + 1))

  defp turn(row) do
    with {:ok, messages} <- Digest.load_turn(row.id) do
      candidates = Detectors.detect(messages)
      digest = Digest.build(messages, candidates)

      products =
        Repo.all(
          from p in WorkProduct, where: p.turn_insight_id == ^insight_id(row.id), select: p.kind
        )

      item = base(row, "turn", digest, Digest.hash(digest))

      baseline =
        Map.merge(
          item["baseline"],
          Map.new(~w(answer analysis decision plan review), fn kind ->
            {"product." <> kind, if(kind in products, do: "present", else: "absent")}
          end)
        )

      {:ok, Map.merge(item, %{"baseline" => baseline, "hard_products" => length(candidates)})}
    end
  end

  defp insight_id(turn_id),
    do:
      Repo.one!(from lt in LabeledTurn, where: lt.turn_id == ^turn_id, select: lt.turn_insight_id)

  defp session(row) do
    with {:ok, data} <- SessionDigest.load_session(row.id) do
      source = SessionDigest.build(data)
      digest = session_state(data)

      {:ok,
       Map.merge(base(row, "session", digest, SessionDigest.hash(source)), %{
         "hard_products" => data.hard_products,
         "turns_total" => data.coverage.turns,
         "turns_labeled" => data.coverage.labeled,
         "truncated" => SessionDigest.truncated?(data.turns),
         "input_dependency" =>
           "incumbent turn summaries; category fields and soft products withheld"
       })}
    end
  end

  @doc "Production session rendering with incumbent categories and soft products withheld."
  @spec session_state(data :: map()) :: String.t()
  defdelegate session_state(data), to: SessionDigest, as: :decision_state

  defp base(row, kind, state, source_hash) do
    %{
      "id" => kind <> ":" <> row.id,
      "source_id" => row.id,
      "kind" => kind,
      "session_id" => row.session_id,
      "key_id" => row.key_id,
      "harness" => row.harness,
      "state" => state,
      "state_hash" => Config.fingerprint(state),
      "source_digest_hash" => Base.encode16(source_hash, case: :lower),
      "baseline_stale" => row.hash != source_hash,
      "baseline_model" => row.model,
      "baseline_taxonomy" => row.taxonomy,
      "baseline" => Map.new(row.baseline, fn {k, v} -> {to_string(k), v} end)
    }
  end

  @doc "Keep a session and any repeated state in one calibration/evaluation partition."
  @spec partition(items :: list()) :: list()
  def partition(items) do
    groups = Enum.map(items, &MapSet.new([&1["session_id"], &1["state_hash"]]))
    merged = Enum.reduce(groups, [], &merge_group/2)

    Enum.map(items, fn item ->
      group = Enum.find(merged, &MapSet.member?(&1, item["session_id"]))
      identity = group |> Enum.sort() |> Config.fingerprint()
      <<bucket, _rest::binary>> = Base.decode16!(identity, case: :lower)
      Map.put(item, "split", if(rem(bucket, 5) == 0, do: "calibration", else: "evaluation"))
    end)
  end

  defp merge_group(group, groups) do
    {overlap, rest} = Enum.split_with(groups, &(not MapSet.disjoint?(&1, group)))
    [Enum.reduce(overlap, group, &MapSet.union/2) | rest]
  end
end
