defmodule Ixway.Observe.TreeTest do
  @moduledoc """
  The accretion tree, and the conservation invariant it exists to guarantee.

  One assertion carries this whole file:

      root.total == Σ live token_attributions

  It is the claim that the flame graph is a *complete* account of a session's
  attributed tokens rather than a sample of it. Everything else in the module
  is arranged so it holds by construction: every attribution row is either
  claimed by exactly one structural node or lands in an explicit residual, so
  dropping a row is not a representable outcome.

  The residual is also what accounts for compactions. A compaction is excluded
  from the conversation thread but is still billed, so its attributions have no
  message to hang from. Under a design where exclusion meant disappearance the
  root total would be short by exactly those tokens, silently and forever.
  """

  # In the :corpus group: these modules all seed the same content-addressed
  # corpus, so concurrent runs contend on identical unique keys (content_blocks
  # hashes, agent identities, the corpus session row) and deadlock. The group
  # serializes them against each other while they stay concurrent with the
  # rest of the async suite.
  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Observe.{
    Agent,
    FlameNode,
    Message,
    MessageBlock,
    RequestRecord,
    Session,
    TokenAttribution,
    Tree
  }

  alias Ixway.TreeCorpus

  describe "conservation" do
    test "owned and unowned blocks compete in ledger order" do
      session_id = TreeCorpus.seed_and_derive()

      [{owner, hash}] =
        Repo.all(
          from mb in MessageBlock,
            join: m in Message,
            on: m.id == mb.message_id,
            join: a in Agent,
            on: a.id == m.agent_id,
            where: a.session_id == ^session_id,
            select: {a.id, mb.block_hash}
        )
        |> Enum.group_by(&elem(&1, 1))
        |> Map.values()
        |> Enum.find(&(length(&1) == 1))

      request_id =
        Repo.one!(
          from r in RequestRecord,
            where: r.derived_session_id == ^session_id,
            order_by: r.requested_at,
            limit: 1,
            select: r.id
        )

      Repo.delete_all(from a in TokenAttribution, where: a.gateway_request_id == ^request_id)
      early = DateTime.utc_now()
      late = DateTime.add(early, 1, :second)
      unowned_id = Ecto.UUID.generate()

      Repo.insert_all(
        TokenAttribution,
        for {id, agent, tokens, inserted_at} <-
              [{unowned_id, nil, 11, early}, {Ecto.UUID.generate(), owner, 17, late}] do
          %{
            id: id,
            gateway_request_id: request_id,
            agent_id: agent,
            block_hash: hash,
            tokens: tokens,
            direction: "input",
            method: "usage_exact",
            basis: "delta",
            inserted_at: inserted_at
          }
        end
      )

      block = Base.encode16(hash, case: :lower)

      assert %{nodes: nodes, total_tokens: 28, placed_tokens: 11} =
               Tree.explain(session_id, request_ids: [request_id])

      assert Enum.find(nodes, &(&1.ref_id == block)).self_tokens == 11
      assert Enum.find(nodes, &(&1.name == "not in thread")).self_tokens == 17

      Repo.update_all(from(a in TokenAttribution, where: a.id == ^unowned_id),
        set: [inserted_at: DateTime.add(late, 1, :second)]
      )

      assert %{nodes: nodes, total_tokens: 28, placed_tokens: 17} =
               Tree.explain(session_id, request_ids: [request_id])

      assert Enum.find(nodes, &(&1.ref_id == block)).self_tokens == 17
      assert Enum.find(nodes, &(&1.name == "outside any thread")).self_tokens == 11
    end

    test "the root total equals every live attribution in the session" do
      session_id = TreeCorpus.seed_and_derive()
      {:ok, total} = Tree.build(session_id)

      attributed =
        Repo.one(
          from a in TokenAttribution,
            join: r in "gateway_requests",
            on: type(r.id, Ecto.UUID) == a.gateway_request_id,
            where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
            where: is_nil(a.superseded_by),
            select: coalesce(sum(a.tokens), 0)
        )

      assert total == to_integer(attributed)
      assert total > 0
    end

    test "every node's total is its own self plus its children" do
      session_id = TreeCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)

      nodes = Repo.all(from n in FlameNode, where: n.session_id == ^session_id)
      by_parent = Enum.group_by(nodes, & &1.parent_id)

      for node <- nodes do
        children = Map.get(by_parent, node.id, [])
        child_total = children |> Enum.map(& &1.total_tokens) |> Enum.sum()

        assert node.total_tokens == node.self_tokens + child_total,
               "#{node.kind} #{node.sort_key}: total #{node.total_tokens} != " <>
                 "self #{node.self_tokens} + children #{child_total}"

        # `self_tokens >= 0` is a database CHECK, so asserting it here proved
        # nothing about the builder. What the builder owes is that only leaf and
        # residual nodes carry `self` at all — a structural node with its own
        # tokens is double counting.
        assert node.kind in ["block", "overhead"] or node.self_tokens == 0
      end
    end

    test "tokens excluded from the thread land in a residual rather than vanishing" do
      # Requests that never accreted still hold attributed tokens; if
      # exclusion meant disappearance the root total would be short by exactly
      # those, and nothing would say so.
      session_id = TreeCorpus.seed_and_derive()
      {:ok, total} = Tree.build(session_id)

      residual =
        Repo.one(
          from n in FlameNode,
            where: n.session_id == ^session_id and n.kind == "overhead",
            select: coalesce(sum(n.self_tokens), 0)
        )

      assert to_integer(residual) > 0,
             "expected out-of-thread attributions to be counted in a residual"

      # And they are inside the root total rather than beside it.
      assert total >= to_integer(residual)
    end
  end

  describe "shape" do
    test "the tree reads messages and blocks once for all agents" do
      session_id = TreeCorpus.seed_and_derive()
      owner = self()
      handler = make_ref()
      counts = :counters.new(2, [])

      :ok =
        :telemetry.attach(
          handler,
          [:ixway, :repo, :query],
          fn _, _, metadata, _ ->
            if self() == owner do
              case metadata[:source] do
                "messages" -> :counters.add(counts, 1, 1)
                "message_blocks" -> :counters.add(counts, 2, 1)
                _ -> :ok
              end
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      %{nodes: nodes} = Tree.explain(session_id)

      assert Enum.count(nodes, &(&1.kind == "agent")) > 1
      assert :counters.get(counts, 1) == 1
      assert :counters.get(counts, 2) == 1
    end

    test "the stack is session, agent, turn, message, block" do
      session_id = TreeCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)

      kinds =
        Repo.all(
          from n in FlameNode,
            where: n.session_id == ^session_id,
            distinct: true,
            select: {n.depth, n.kind}
        )
        |> Enum.sort()

      assert {0, "session"} in kinds
      assert {1, "agent"} in kinds
      assert {2, "turn"} in kinds
      assert {3, "message"} in kinds
      assert {4, "block"} in kinds
    end

    test "both agents appear" do
      session_id = TreeCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)

      agents =
        Repo.all(
          from n in FlameNode,
            where: n.session_id == ^session_id and n.kind == "agent",
            select: n.name
        )

      assert Enum.sort(agents) == ["main", "subagent"]
    end

    test "turns render in conversation order" do
      # Turns were sorted by their first message's `id` — a v4 UUID minted at
      # accretion — so the conversation rendered in random order and `sort_key`
      # was assigned from that order, baking it into the whole graph. On this
      # corpus the chronologically first turn came out fourth.
      session_id = TreeCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)

      for agent <- agent_nodes(session_id) do
        turn_keys =
          Repo.all(
            from n in FlameNode,
              where: n.parent_id == ^agent.id and n.kind == "turn",
              order_by: n.sort_key,
              select: n.ref_id
          )

        seqs = Enum.map(turn_keys, &first_seq/1)

        assert seqs == Enum.sort(seqs),
               "turns under #{agent.name} render as #{inspect(seqs)}; sort_key order must " <>
                 "follow message seq, not a random UUID"
      end
    end

    test "an agent's subtree claims only its own attribution rows" do
      # The claim pool was keyed on block_hash alone, so whichever agent was
      # built first could take a row belonging to another. Content addressing
      # makes agents share system and tool blocks by design, so this is the
      # common case rather than an exotic one — and the session root stays
      # correct either way, which is why nothing noticed.
      #
      # Since the tool-call layer, a spawned subagent's subtree nests inside
      # its spawner's, so the spawner's *total* legitimately contains the
      # child's. What must still equal the agent's own rows is its subtree
      # minus the agent subtrees nested directly within it.
      session_id = TreeCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)

      agents = agent_nodes(session_id)

      for agent <- agents do
        descendants =
          Enum.filter(agents, fn other ->
            other.id != agent.id and
              String.starts_with?(other.sort_key, agent.sort_key <> ".")
          end)

        direct =
          Enum.reject(descendants, fn candidate ->
            Enum.any?(descendants, fn other ->
              other.id != candidate.id and
                String.starts_with?(candidate.sort_key, other.sort_key <> ".")
            end)
          end)

        own = agent.total_tokens - (direct |> Enum.map(& &1.total_tokens) |> Enum.sum())

        truth =
          Repo.one(
            from a in TokenAttribution,
              where: a.agent_id == type(^agent.ref_id, Ecto.UUID),
              where: is_nil(a.superseded_by),
              select: coalesce(sum(a.tokens), 0)
          )
          |> to_integer()

        assert own == truth,
               "agent #{agent.name} shows #{own} own tokens but owns #{truth} — " <>
                 "a subtree claimed another agent's rows"
      end
    end

    test "causal nesting: the subagent hangs under the Agent call, results under their use" do
      session_id = TreeCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)

      nodes = Repo.all(from n in FlameNode, where: n.session_id == ^session_id)
      by_id = Map.new(nodes, &{&1.id, &1})

      spawn_use = Enum.find(nodes, &(&1.kind == "block" and &1.name == "tool_use Agent"))
      assert spawn_use, "the Agent tool_use block is missing from the tree"

      subagent = Enum.find(nodes, &(&1.kind == "agent" and &1.name == "subagent"))
      assert subagent.parent_id == spawn_use.id
      assert String.starts_with?(subagent.sort_key, spawn_use.sort_key <> ".")
      assert subagent.depth == spawn_use.depth + 1

      # Every nested tool_result sits under a tool_use node, never under a
      # message that happens to carry it — and at least one nests, or the
      # layer did nothing here.
      results = Enum.filter(nodes, &(&1.kind == "block" and &1.name == "tool_result"))
      assert results != []

      nested = Enum.filter(results, &(by_id[&1.parent_id].kind == "block"))
      assert nested != [], "no tool_result nested under its call"

      for node <- nested do
        parent = by_id[node.parent_id]
        assert String.starts_with?(parent.name, "tool_use")
      end
    end

    test "every node carries a provenance method" do
      # The original design says every number carries one. The
      # residual node carried nil while holding the largest number in the tree.
      session_id = TreeCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)

      unlabelled =
        Repo.all(
          from n in FlameNode,
            where: n.session_id == ^session_id and n.self_tokens > 0 and is_nil(n.method),
            select: {n.kind, n.name, n.self_tokens}
        )

      assert unlabelled == [], "nodes carrying tokens with no method: #{inspect(unlabelled)}"
    end

    test "sort_key orders siblings and encodes ancestry" do
      session_id = TreeCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)

      nodes =
        Repo.all(
          from n in FlameNode,
            where: n.session_id == ^session_id,
            order_by: n.sort_key,
            select: %{sort_key: n.sort_key, depth: n.depth, parent_id: n.parent_id, id: n.id}
        )

      by_id = Map.new(nodes, &{&1.id, &1})

      for node <- nodes, node.parent_id do
        parent = Map.fetch!(by_id, node.parent_id)

        assert String.starts_with?(node.sort_key, parent.sort_key <> "."),
               "#{node.sort_key} should be a path extension of #{parent.sort_key}"

        assert node.depth == parent.depth + 1
      end
    end
  end

  describe "rebuilds" do
    test "are idempotent — building twice yields the same totals" do
      # sort_key is stable across rebuilds precisely so open UI state survives
      # re-ingestion, which row ids would not.
      session_id = TreeCorpus.seed_and_derive()

      {:ok, first} = Tree.build(session_id)
      keys_first = sort_keys(session_id)

      {:ok, second} = Tree.build(session_id)

      assert first == second
      assert sort_keys(session_id) == keys_first
    end

    test "record the total on the session" do
      # `tree_built_at` is gone with the throttled rebuild: the tree is
      # computed when someone looks at it, so there is no build time to record
      # and nothing that can be stale relative to one.
      session_id = TreeCorpus.seed_and_derive()
      {:ok, total} = Tree.build(session_id)

      session = Repo.one!(from s in Session, where: s.id == ^session_id)

      assert session.tree_total_tokens == total
    end

    test "the total is the attribution sum, and needs no tree to say so" do
      # The root total *is* the sum of the live attribution rows, so the
      # number is one aggregate rather than a walk — which is what lets
      # derivation keep it current per request now that the tree is not built
      # per request.
      session_id = TreeCorpus.seed_and_derive()
      {:ok, built} = Tree.build(session_id)

      Repo.update_all(from(s in Session, where: s.id == ^session_id), set: [tree_total_tokens: 0])

      assert Tree.record_total(session_id) == built
      assert Repo.one!(from s in Session, where: s.id == ^session_id).tree_total_tokens == built
    end
  end

  describe "delta maintenance" do
    test "shift_total moves the recorded total by exactly the delta, both ways" do
      session_id = TreeCorpus.seed_and_derive()
      base = stored_total(session_id)

      :ok = Tree.shift_total(session_id, 41)
      assert stored_total(session_id) == base + 41

      :ok = Tree.shift_total(session_id, -41)
      assert stored_total(session_id) == base
    end

    test "shift_total treats a NULL stored total as zero, not as NULL forever" do
      # Sessions opened before the column was seeded at insert hold NULL,
      # and a bare `inc:` computes NULL + delta = NULL — the total would
      # silently stop existing instead of drifting detectably.
      session_id = TreeCorpus.seed_and_derive()

      Repo.update_all(
        from(s in Session, where: s.id == ^session_id),
        set: [tree_total_tokens: nil]
      )

      :ok = Tree.shift_total(session_id, 17)
      assert stored_total(session_id) == 17
    end

    test "per-request totals partition the session total" do
      # `request_total/1` is the delta operand: summed over every member
      # request it must reproduce `record_total/1`'s whole-session
      # aggregate, or a derive would shift the total by something other
      # than its request's share.
      session_id = TreeCorpus.seed_and_derive()

      ids =
        Repo.all(
          from r in "gateway_requests",
            where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
            select: type(r.id, Ecto.UUID)
        )

      assert ids != []
      assert Enum.sum(Enum.map(ids, &Tree.request_total/1)) == Tree.record_total(session_id)
    end
  end

  describe "storage" do
    test "store/2 chunks writes so a tree past Postgres' bind-parameter limit still saves" do
      # `FlameNode` binds 13 params/row, so one unchunked insert_all fails
      # outright past 65,535 / 13 ≈ 5,041 rows — the reported crash, where a
      # session bridged across many client-asserted breaks grew a tree large
      # enough to blow the limit and 500 on every later page load.
      session_id = insert_bare_session()
      nodes = synthetic_nodes(session_id, 6_000)

      assert Tree.store(session_id, nodes) == :written

      assert Repo.aggregate(from(n in FlameNode, where: n.session_id == ^session_id), :count) ==
               6_000
    end
  end

  defp insert_bare_session do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all(Session, [
      %{
        id: id,
        asserted_key: "tree-storage-#{System.unique_integer([:positive])}",
        source: "test",
        started_at: now,
        last_seen_at: now,
        request_count: 0,
        tree_total_tokens: 0,
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  defp synthetic_nodes(session_id, count) do
    now = DateTime.utc_now()

    for i <- 1..count do
      %{
        id: Ecto.UUID.generate(),
        session_id: session_id,
        parent_id: nil,
        sort_key: "0000.#{i}",
        depth: 1,
        kind: "block",
        name: "block",
        self_tokens: 1,
        total_tokens: 1,
        method: nil,
        ref_kind: nil,
        ref_id: nil,
        inserted_at: now
      }
    end
  end

  defp stored_total(session_id) do
    Repo.one!(from s in Session, where: s.id == ^session_id, select: s.tree_total_tokens)
  end

  defp sort_keys(session_id) do
    Repo.all(
      from n in FlameNode,
        where: n.session_id == ^session_id,
        order_by: n.sort_key,
        select: n.sort_key
    )
  end

  defp agent_nodes(session_id) do
    Repo.all(
      from n in FlameNode,
        where: n.session_id == ^session_id and n.kind == "agent",
        select: %{
          id: n.id,
          name: n.name,
          ref_id: n.ref_id,
          total_tokens: n.total_tokens,
          sort_key: n.sort_key
        }
    )
  end

  # The lowest message seq under a turn — its position in the conversation.
  defp first_seq(turn_ref_id) do
    Repo.one!(
      from m in Ixway.Observe.Message,
        where: m.turn_id == type(^turn_ref_id, Ecto.UUID),
        select: min(m.seq)
    )
  end

  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(nil), do: 0
end
