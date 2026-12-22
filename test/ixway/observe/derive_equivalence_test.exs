defmodule Ixway.Observe.DeriveEquivalenceTest do
  @moduledoc """
  The equivalence proof for incremental derivation.

  Derivation now does O(new work) per request: accretion hashes only the
  suffix beyond a boundary-verified inherited thread, `request_count` moves
  by a guarded increment, and the session's attributed total moves by this
  request's delta. None of that is allowed to change a single derived row —
  this is billing-adjacent data — so this file derives the reference corpus
  fully, snapshots every derived table in a rebuild-stable shape (generated
  UUIDs and wall-clock stamps mapped out), rebuilds with `--reset-accretion`
  semantics, and asserts the snapshots are identical. The corpus golden
  numbers in `accretion_test.exs`/`tree_test.exs` — measured under the full
  re-walk implementation — carry the old-vs-new half of the proof.

  The fallback is load-bearing too: an edited history must take the full
  content-keyed walk and be counted, and the untouched corpus must never
  take it — otherwise the fast path is either unsafe or dead code.
  """

  # In the :corpus group: these modules all seed the same content-addressed
  # corpus, so concurrent runs contend on identical unique keys (content_blocks
  # hashes, agent identities, the corpus session row) and deadlock. The group
  # serializes them against each other while they stay concurrent with the
  # rest of the async suite.
  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Observe.{Accretion, Agent, Derive, Message, MessageBlock}
  alias Ixway.Observe.{Session, TokenAttribution, ToolCall, Tree}
  alias Ixway.TreeCorpus

  describe "reset-accretion rebuild" do
    test "reproduces every derived row" do
      session_id = TreeCorpus.seed_and_derive()
      ids = request_ids()
      first = snapshot(session_id)

      :ok = Accretion.reset(session_id)
      Enum.each(ids, &derive/1)

      rebuilt = snapshot(session_id)

      # Component by component, so a divergence names its table instead of
      # dumping seven of them.
      for key <- Map.keys(first) do
        assert Map.fetch!(rebuilt, key) == Map.fetch!(first, key)
      end
    end
  end

  describe "counters" do
    test "incrementally-kept counters equal their exact recounts" do
      session_id = TreeCorpus.seed_and_derive()

      %{request_count: count, tree_total_tokens: total} = counters(session_id)

      exact_count =
        Repo.aggregate(
          from(r in "gateway_requests",
            where: type(r.derived_session_id, Ecto.UUID) == ^session_id
          ),
          :count
        )

      assert count == exact_count
      assert count > 0

      # `record_total/1` re-aggregates from the attribution rows — the
      # reconciler — and must agree with the running delta-kept value.
      assert total == Tree.record_total(session_id)
      assert total > 0
    end

    test "re-deriving requests moves neither counter" do
      # The guard: an increment is correct exactly once, so a re-derive —
      # which is what reingest is — must recognize the request as already a
      # member and its attribution delta as zero.
      session_id = TreeCorpus.seed_and_derive()
      before = counters(session_id)

      ids = request_ids()
      Enum.each(ids, &derive/1)
      ids |> List.last() |> derive()

      assert counters(session_id) == before
    end
  end

  describe "the accretion fast path" do
    test "the corpus accretes without ever falling back to the full walk" do
      attach_fallback_handler()

      TreeCorpus.seed_and_derive()
      ids = request_ids()

      chained_accreted =
        Repo.aggregate(
          from(r in "gateway_requests",
            where: not is_nil(r.prefix_parent_id) and not is_nil(r.accreted_at)
          ),
          :count
        )

      # Fast-path candidates existed — the refute below is not vacuous.
      assert chained_accreted > 0

      # Scoped to this test's own requests: the telemetry event is global, so
      # a concurrently-running module's legitimate fallback must not fail this
      # one. That a fallback carries the right request_id is pinned below.
      assert Enum.filter(received_fallback_ids(), &(&1 in ids)) == []
    end

    test "an edited history falls back to the full walk, and says so" do
      session_id = TreeCorpus.seed_and_derive()
      attach_fallback_handler()

      child = chained_request(session_id)

      # Un-accrete just this request so `accrete/2` walks it again.
      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(child)),
        set: [accreted_at: nil, derived_agent_id: nil]
      )

      request = Accretion.load_for_accretion(child)

      # Same messages, reordered: the message at the boundary position no
      # longer hashes to the parent thread's tail. Reordering rather than
      # rewriting because an edit that reaches derivation has been through
      # settlement — its blocks exist in `content_blocks` — and the fixture
      # must respect that FK the same way live traffic does.
      edited = Map.update!(request.body, "messages", &Enum.reverse/1)

      assert {:ok, _minted} = Accretion.accrete(request, edited)

      assert_received {:accretion_fallback, %{count: 1}, %{request_id: ^child}}
    end
  end

  # ADR-0146: accretion reads the messages a request added from its stored
  # blocks, where it used to reassemble and walk the whole capture on every
  # derive. The two readings must mint the same thread, or a session's
  # history depends on which path a request happened to take.
  describe "accretion from stored blocks" do
    test "mints exactly what walking the capture mints, and reads no capture" do
      attach_capture_read_handler()

      # Content kept, as it is wherever a capture is: the tool halves of a
      # new message come from its blocks' stored content.
      session_id = TreeCorpus.seed_and_derive(store_content: true)
      ids = request_ids()

      accreted =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.accreted_at),
            select: type(r.id, Ecto.UUID)
        )

      assert length(accreted) > 1
      assert Enum.filter(received_capture_reads(), &(&1 in ids)) == []

      stored = session_id |> snapshot() |> Map.put(:tool_calls, tool_call_snapshot())
      assert stored.tool_calls != []

      # The same corpus through the capture: with no message count the
      # stored blocks cannot say whether a message had none, so every
      # request reads its body instead.
      :ok = Accretion.reset(session_id)
      Repo.update_all("block_sequences", set: [message_count: nil])
      Enum.each(ids, &derive/1)

      reads = received_capture_reads()
      assert ids |> Enum.filter(&(&1 in reads)) |> Enum.sort() == Enum.sort(accreted)

      walked = session_id |> snapshot() |> Map.put(:tool_calls, tool_call_snapshot())

      for key <- Map.keys(stored) do
        assert Map.fetch!(walked, key) == Map.fetch!(stored, key)
      end
    end
  end

  @doc false
  def handle_capture_read(_event, _measurements, metadata, test_pid) do
    send(test_pid, {:accretion_capture_read, metadata})
  end

  defp attach_capture_read_handler do
    handler_id = "accretion-capture-read-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:ixway, :observe, :accretion_capture_read],
      &__MODULE__.handle_capture_read/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp received_capture_reads(acc \\ []) do
    receive do
      {:accretion_capture_read, %{request_id: id}} -> received_capture_reads([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp tool_call_snapshot do
    agent_names = Map.new(agent_rows(), &{&1.id, {&1.kind, &1.agent_key}})

    Repo.all(
      from t in ToolCall,
        select: %{
          agent_id: t.agent_id,
          tool_use_id: t.tool_use_id,
          tool_name: t.tool_name,
          use_block_hash: t.use_block_hash,
          result_block_hash: t.result_block_hash,
          is_error: t.is_error,
          prompt_sha256s: t.prompt_sha256s,
          minted_use: not is_nil(t.use_message_id),
          minted_result: not is_nil(t.result_message_id)
        }
    )
    |> Enum.map(fn row ->
      row |> Map.put(:agent, Map.get(agent_names, row.agent_id)) |> Map.delete(:agent_id)
    end)
    |> Enum.sort_by(& &1.tool_use_id)
  end

  @doc false
  def handle_fallback(_event, measurements, metadata, test_pid) do
    send(test_pid, {:accretion_fallback, measurements, metadata})
  end

  defp attach_fallback_handler do
    handler_id = "accretion-fallback-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:ixway, :observe, :accretion_fallback],
      &__MODULE__.handle_fallback/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp received_fallback_ids(acc \\ []) do
    receive do
      {:accretion_fallback, _measurements, %{request_id: id}} -> received_fallback_ids([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp derive(id), do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})

  defp request_ids do
    Repo.all(
      from r in "gateway_requests",
        order_by: r.requested_at,
        select: type(r.id, Ecto.UUID)
    )
  end

  defp chained_request(session_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
        where: not is_nil(r.prefix_parent_id) and not is_nil(r.accreted_at),
        order_by: [desc: r.chain_seq],
        limit: 1,
        select: type(r.id, Ecto.UUID)
    )
  end

  defp counters(session_id) do
    Repo.one!(
      from s in Session,
        where: s.id == ^session_id,
        select: %{request_count: s.request_count, tree_total_tokens: s.tree_total_tokens}
    )
  end

  # Every derived table, in a shape stable across a rebuild: message rows are
  # keyed by {first_request_id, seq} — the request that minted a row and the
  # row's position in that request's walk survive a rebuild, its UUID does
  # not — and agents by {kind, agent_key}.
  defp snapshot(session_id) do
    agents = agent_rows()
    agent_names = Map.new(agents, &{&1.id, {&1.kind, &1.agent_key}})

    %{
      requests: request_snapshot(agent_names),
      session: session_snapshot(session_id),
      agents: Enum.sort_by(agents, &{&1.kind, &1.agent_key}, &<=/2) |> canonical_agents(),
      messages: message_snapshot(agent_names),
      message_blocks: message_block_snapshot(),
      threads: thread_snapshot(),
      attributions: attribution_snapshot(agent_names)
    }
  end

  defp request_snapshot(agent_names) do
    Repo.all(
      from r in "gateway_requests",
        order_by: r.chain_seq,
        select: %{
          id: type(r.id, Ecto.UUID),
          prefix_parent_id: type(r.prefix_parent_id, Ecto.UUID),
          prefix_delta: r.prefix_delta,
          prefix_break: r.prefix_break,
          prefix_break_detail: r.prefix_break_detail,
          derived_session_id: type(r.derived_session_id, Ecto.UUID),
          session_method: r.session_method,
          identity_conflict: r.identity_conflict,
          attribution_budget: r.attribution_budget,
          attribution_basis: r.attribution_basis,
          derived_agent_id: type(r.derived_agent_id, Ecto.UUID),
          accreted: not is_nil(r.accreted_at)
        }
    )
    |> Enum.map(fn row ->
      row
      |> Map.put(:agent, row.derived_agent_id && Map.get(agent_names, row.derived_agent_id))
      |> Map.delete(:derived_agent_id)
      |> Map.update!(:session_method, &fold_method/1)
    end)
  end

  # `session_method` records how THIS derivation found the session, and for
  # the session opener that is not a fixed point of re-derivation: the
  # rebuild finds the session it once opened and records "bridged". That
  # flip predates incremental derivation — `Derive.write/3` has always
  # overwritten the column — so the two are folded here rather than
  # letting a known non-fixed-point mask real divergence in every other
  # column. An inherited/bridged confusion still fails.
  defp fold_method("opened"), do: "bridged"
  defp fold_method(other), do: other

  defp session_snapshot(session_id) do
    Repo.one!(
      from s in Session,
        where: s.id == ^session_id,
        select: %{
          asserted_key: s.asserted_key,
          source: s.source,
          request_count: s.request_count,
          tree_total_tokens: s.tree_total_tokens,
          started_at: s.started_at,
          last_seen_at: s.last_seen_at
        }
    )
  end

  defp agent_rows do
    Repo.all(
      from a in Agent,
        select: %{
          id: a.id,
          kind: a.kind,
          agent_key: a.agent_key,
          first_seen_at: a.first_seen_at,
          last_seen_at: a.last_seen_at
        }
    )
  end

  defp canonical_agents(rows), do: Enum.map(rows, &Map.delete(&1, :id))

  defp message_snapshot(agent_names) do
    rows =
      Repo.all(
        from m in Message,
          select: %{
            id: m.id,
            agent_id: m.agent_id,
            identity: m.identity,
            role: m.role,
            seq: m.seq,
            turn_id: m.turn_id,
            turn_boundary: m.turn_boundary,
            first_request_id: m.first_request_id
          }
      )

    keys = Map.new(rows, &{&1.id, {&1.first_request_id, &1.seq}})

    rows
    |> Enum.map(fn row ->
      %{
        key: {row.first_request_id, row.seq},
        agent: Map.fetch!(agent_names, row.agent_id),
        identity: row.identity,
        role: row.role,
        turn_boundary: row.turn_boundary,
        turn: row.turn_id && Map.fetch!(keys, row.turn_id)
      }
    end)
    |> Enum.sort()
  end

  defp message_block_snapshot do
    Repo.all(
      from mb in MessageBlock,
        join: m in Message,
        on: m.id == mb.message_id,
        select: {m.first_request_id, m.seq, mb.position, mb.block_hash, mb.prefix_visible}
    )
    |> Enum.sort()
  end

  # Every accreted request's thread, however accretion recorded it
  # (ADR-0144), as the positions its messages hold.
  defp thread_snapshot do
    messages =
      Repo.all(from m in Message, select: {m.id, {m.first_request_id, m.seq}}) |> Map.new()

    for id <-
          Repo.all(
            from r in "gateway_requests",
              where: not is_nil(r.accreted_at),
              select: type(r.id, Ecto.UUID)
          ),
        {row, position} <- Enum.with_index(Accretion.thread_rows(id)) do
      {first, seq} = Map.fetch!(messages, row.id)
      {id, position, first, seq}
    end
    |> Enum.sort()
  end

  defp attribution_snapshot(agent_names) do
    Repo.all(
      from a in TokenAttribution,
        select: %{
          request_id: a.gateway_request_id,
          agent_id: a.agent_id,
          block_hash: a.block_hash,
          direction: a.direction,
          tokens: a.tokens,
          method: a.method,
          basis: a.basis
        }
    )
    |> Enum.map(fn row ->
      {row.request_id, row.direction, row.block_hash, row.tokens, row.method, row.basis,
       row.agent_id && Map.get(agent_names, row.agent_id)}
    end)
    |> Enum.sort()
  end
end
