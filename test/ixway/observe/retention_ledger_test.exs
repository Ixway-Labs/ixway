defmodule Ixway.Observe.RetentionLedgerTest do
  @moduledoc """
  Ledger retention against the property that makes it dangerous: the ledger is
  a tamper-evident chain, and a naive `DELETE WHERE old` makes deliberate
  retention indistinguishable from deletion-shaped tampering.

  The load-bearing tests are the adversarial ones. After a prune, the first
  retained row must be checked *against the anchor* — before this feature the
  first row's back-link was simply skipped, so a verifier that "accepts
  anchored chains" by skipping harder would pass every test but the ones here
  that tamper with exactly that row, or open a gap the anchor does not cover.

  Chains are seeded synthetically with hashes from `Chain.row_hash/1` (the
  writer and auditor share that encoding by design) rather than through the
  live writer: retention's contract is about chain *shape* — seq 1 genesis,
  contiguous prefixes, anchored cuts — and the sandboxed writer's chain starts
  mid-sequence with its prefix rolled back, which is the one shape a
  full-chain audit must reject.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Execution.Project
  alias Ixway.Observe.{Accretion, Chain, Retention, RetentionSweep}

  # `@old` and `@cutoff` are literals because every test that uses them passes
  # the cutoff explicitly — the window is an argument, so the dates cannot rot.
  #
  # A `:recent` row cannot be a literal. The sweep-through-the-worker test
  # configures `ledger_days: 30` and lets `RetentionSweep` derive its cutoff
  # from `DateTime.utc_now/0`, so a pinned date is inside the window on the day
  # it is written and outside it a month later — which is exactly what happened:
  # `@recent` was a pinned August date and the test went red thirty days on,
  # with nothing changed. A function rather than a module attribute,
  # because an attribute freezes at compile time and a stale `_build` would rot
  # the same way a year from now.
  @old ~U[2026-01-01 00:00:00.000000Z]
  @cutoff ~U[2026-06-01 00:00:00.000000Z]

  defp recent, do: DateTime.utc_now() |> DateTime.add(-1, :hour)

  # Inserts a chain whose rows carry real, verifying hashes. `ages` is one
  # :old | :recent per row, seq-ascending from 1 — the genesis the writer
  # produces and the audit now insists on for un-anchored chains.
  defp seed_chain!(chain_id, ages) do
    {rows, _prev} =
      ages
      |> Enum.with_index(1)
      |> Enum.map_reduce(nil, fn {age, seq}, prev ->
        base = %{
          chain_id: chain_id,
          chain_seq: seq,
          prev_row_hash: prev,
          idempotency_key: :crypto.hash(:sha256, "#{chain_id}-#{seq}"),
          virtual_key_id: nil,
          project_id: Ecto.UUID.dump!(Project.default_id()),
          requested_model: "m",
          resolved_model: "m",
          backend_id: "b",
          status: "ok",
          requested_at: requested_at(age, seq),
          cost_usd: Decimal.new("0.01"),
          baseline_cost_usd: nil,
          saving_usd: nil,
          policy_source: "oss_default",
          unpriced: false,
          baseline_unpriced: false,
          cost_basis: nil,
          usage: nil,
          counterfactual: nil
        }

        row =
          Map.merge(base, %{
            id: Ecto.UUID.bingenerate(),
            row_hash: Chain.row_hash(base),
            hash_version: Chain.current_hash_version(),
            inserted_at: DateTime.utc_now()
          })

        {row, row.row_hash}
      end)

    # Row by row with nils stripped: insert_all rejects explicit nil values,
    # and omitted columns fall back to their NULL/default.
    for row <- rows do
      clean = row |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()
      Repo.insert_all("gateway_requests", [clean])
    end

    rows
  end

  defp requested_at(:old, seq), do: DateTime.add(@old, seq, :second)
  defp requested_at(:recent, seq), do: DateTime.add(recent(), seq, :second)

  defp chain_id, do: "rl-#{System.unique_integer([:positive])}"

  defp seqs(chain_id) do
    Repo.all(
      from r in "gateway_requests",
        where: r.chain_id == ^chain_id,
        order_by: r.chain_seq,
        select: r.chain_seq
    )
  end

  defp anchor(chain_id) do
    Repo.one(
      from a in "chain_anchors",
        where: a.chain_id == ^chain_id,
        select: %{seq: a.anchor_seq, hash: a.anchor_row_hash}
    )
  end

  defp insert_anchor!(chain_id, seq, hash) do
    Repo.insert_all("chain_anchors", [
      %{chain_id: chain_id, anchor_seq: seq, anchor_row_hash: hash, pruned_at: DateTime.utc_now()}
    ])
  end

  describe "prune_ledger/2" do
    test "prunes the old prefix, anchors the chain, and the chain still verifies" do
      chain = chain_id()
      rows = seed_chain!(chain, [:old, :old, :old, :old, :recent, :recent])

      assert Retention.prune_ledger(@cutoff) == 4
      assert seqs(chain) == [5, 6]

      # The anchor is the LAST PRUNED row's identity, not the first retained.
      last_pruned = Enum.at(rows, 3)
      assert %{seq: 4, hash: hash} = anchor(chain)
      assert hash == last_pruned.row_hash

      report = Chain.verify(chain_id: chain)

      assert report.ok?
      assert report.findings == []
      assert [%{rows: 2, from: 5, to: 6, anchor_seq: 4}] = report.chains

      # Nothing left below the window: a second run finds no candidates.
      assert Retention.prune_ledger(@cutoff) == 0
    end

    test "a chain entirely inside the window is untouched" do
      chain = chain_id()
      seed_chain!(chain, [:recent, :recent])

      assert Retention.prune_ledger(@cutoff) == 0
      assert seqs(chain) == [1, 2]
      assert anchor(chain) == nil
    end

    test "rows settle out of requested_at order: only the contiguous old prefix goes" do
      # An old-timestamped row BEHIND a retained one (late settlement, reingest)
      # must survive — pruning it would hole the chain mid-sequence, which no
      # anchor can vouch for.
      chain = chain_id()
      seed_chain!(chain, [:old, :recent, :old, :recent])

      assert Retention.prune_ledger(@cutoff) == 1
      assert seqs(chain) == [2, 3, 4]
      assert %{seq: 1} = anchor(chain)
      assert Chain.verify(chain_id: chain).ok?
    end

    test "tampering the first retained row's content is caught" do
      chain = chain_id()
      seed_chain!(chain, [:old, :old, :old, :old, :recent, :recent])
      Retention.prune_ledger(@cutoff)

      Repo.query!(
        "UPDATE gateway_requests SET cost_usd = 999 WHERE chain_id = $1 AND chain_seq = $2",
        [chain, 5]
      )

      report = Chain.verify(chain_id: chain)

      refute report.ok?
      assert [%{kind: :hash_mismatch, seq: 5}] = report.findings
    end

    test "a first retained row that does not link to the anchor is caught" do
      # THE anchor check. Before anchors existed the first examined row's
      # back-link was skipped entirely, so this forgery verified clean.
      chain = chain_id()
      seed_chain!(chain, [:old, :old, :old, :old, :recent, :recent])
      Retention.prune_ledger(@cutoff)

      Repo.query!(
        "UPDATE gateway_requests SET prev_row_hash = $3 WHERE chain_id = $1 AND chain_seq = $2",
        [chain, 5, :crypto.hash(:sha256, "forged")]
      )

      report = Chain.verify(chain_id: chain)

      refute report.ok?
      assert [%{kind: :broken_link, seq: 5}] = report.findings
    end

    test "a gap the anchor does not cover still fails" do
      chain = chain_id()
      seed_chain!(chain, [:old, :old, :old, :old, :recent, :recent])
      Retention.prune_ledger(@cutoff)

      # Row 5 vanishes AFTER the prune: the anchor vouches for <= 4, nothing
      # vouches for 5.
      Repo.query!("DELETE FROM gateway_requests WHERE chain_id = $1 AND chain_seq = $2", [
        chain,
        5
      ])

      report = Chain.verify(chain_id: chain)

      refute report.ok?
      assert [%{kind: :sequence_gap, seq: 6}] = report.findings
    end

    test "a pruned prefix with no anchor fails loudly" do
      # Deletion without an anchor is indistinguishable from tampering, and
      # must be reported as such — this is the gap a full-chain audit used to
      # pass silently, because the first row's back-link was never checked.
      chain = chain_id()
      seed_chain!(chain, [:recent, :recent, :recent, :recent])

      Repo.query!("DELETE FROM gateway_requests WHERE chain_id = $1 AND chain_seq <= 2", [chain])

      report = Chain.verify(chain_id: chain)

      refute report.ok?
      assert [%{kind: :sequence_gap, seq: 3}] = report.findings
    end

    test "a fully pruned chain stays in coverage with its anchor" do
      chain = chain_id()
      seed_chain!(chain, [:old, :old])

      assert Retention.prune_ledger(@cutoff) == 2
      assert seqs(chain) == []

      report = Chain.verify(chain_id: chain)

      assert report.ok?
      assert [%{rows: 0, anchor_seq: 2}] = report.chains
    end

    test "a crash between anchor and deletes leaves the chain verifiable, and the next run finishes" do
      chain = chain_id()
      rows = seed_chain!(chain, [:old, :old, :old, :old, :recent, :recent])

      # Simulate a run that wrote the anchor, deleted one seq-ascending batch,
      # and died: the retained rows are a contiguous suffix under the anchor.
      insert_anchor!(chain, 4, Enum.at(rows, 3).row_hash)
      Repo.query!("DELETE FROM gateway_requests WHERE chain_id = $1 AND chain_seq <= 2", [chain])

      assert Chain.verify(chain_id: chain).ok?

      # The next daily run continues to the anchor rather than starting over.
      assert Retention.prune_ledger(@cutoff) == 2
      assert seqs(chain) == [5, 6]
      assert Chain.verify(chain_id: chain).ok?
    end

    test "deletes loop in keyed batches" do
      chain = chain_id()
      seed_chain!(chain, [:old, :old, :old, :old, :old, :recent])

      # Five prunable rows through a batch of two: anything that runs its
      # DELETE once instead of looping stops at two.
      assert Retention.prune_ledger(@cutoff, batch_size: 2) == 5
      assert seqs(chain) == [6]
    end

    test "an exhausted time budget stops the run cleanly and keeps the chain intact" do
      chain = chain_id()
      seed_chain!(chain, [:old, :old, :recent])

      expired = System.monotonic_time(:millisecond) - 1

      assert Retention.prune_ledger(@cutoff, deadline: expired) == 0
      assert seqs(chain) == [1, 2, 3]
      assert anchor(chain) == nil
      assert Chain.verify(chain_id: chain).ok?

      # The next run, with budget, does the work.
      assert Retention.prune_ledger(@cutoff) == 2
      assert Chain.verify(chain_id: chain).ok?
    end

    test "dependents cascade with their ledger rows and retained prefix children survive demoted" do
      chain = chain_id()
      [old_row, child_row] = seed_chain!(chain, [:old, :recent])
      now = DateTime.utc_now()
      block = :crypto.hash(:sha256, "shared-block")

      Repo.insert_all("content_blocks", [
        %{
          hash: block,
          block_hash_version: 1,
          block_type: "text",
          section: "messages",
          char_len: 5,
          byte_len: 5,
          first_seen_at: now
        }
      ])

      Repo.insert_all("request_blocks", [
        %{
          gateway_request_id: old_row.id,
          position: 0,
          section: "messages",
          message_index: 0,
          block_index: 0,
          block_hash: block
        }
      ])

      Repo.insert_all("raw_captures", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: old_row.id,
          method: "POST",
          path: "/v1/messages",
          inserted_at: now
        }
      ])

      Repo.insert_all("token_attributions", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: old_row.id,
          block_hash: block,
          direction: "input",
          tokens: 5,
          method: "estimate",
          basis: "full",
          inserted_at: now
        }
      ])

      # A retained child chained onto the pruned parent. Its FK cascades as
      # SET NULL, which alone would violate prefix_delta_needs_parent — the
      # prune must demote it explicitly or the whole batch delete aborts.
      Repo.query!(
        "UPDATE gateway_requests SET prefix_parent_id = $1, prefix_delta = $2 WHERE id = $3",
        [old_row.id, 100, child_row.id]
      )

      assert Retention.prune_ledger(@cutoff) == 1

      assert Repo.aggregate(from(b in "request_blocks", select: b.position), :count) == 0
      assert Repo.aggregate(from(c in "raw_captures", select: c.id), :count) == 0
      assert Repo.aggregate(from(t in "token_attributions", select: t.id), :count) == 0

      child =
        Repo.one!(
          from r in "gateway_requests",
            where: r.id == ^child_row.id,
            select: %{parent: r.prefix_parent_id, delta: r.prefix_delta}
        )

      assert child.parent == nil
      assert child.delta == nil

      # The shared block outlives the ledger rows — identity is global — and
      # only the reference-free sweep may reclaim it.
      assert Repo.aggregate(from(c in "content_blocks", select: c.hash), :count) == 1
      assert Retention.sweep_unreferenced() == 1
      assert Repo.aggregate(from(c in "content_blocks", select: c.hash), :count) == 0
    end
  end

  describe "prune_ledger/2 and threads" do
    # ADR-0144. A thread that extends its parent's is read through the
    # messages the parent minted, and deleting the parent clears their
    # `first_request_id` — so a retained child is written out first.
    test "a retained thread that extended a pruned request keeps every message" do
      chain = chain_id()
      [old_row, child_row] = seed_chain!(chain, [:old, :recent])
      now = DateTime.utc_now()
      session = Ecto.UUID.bingenerate()
      agent = Ecto.UUID.bingenerate()

      Repo.insert_all("sessions", [
        %{
          id: session,
          source: "asserted",
          started_at: now,
          last_seen_at: now,
          inserted_at: now,
          updated_at: now
        }
      ])

      Repo.insert_all("agents", [
        %{
          id: agent,
          session_id: session,
          kind: "main",
          first_seen_at: now,
          last_seen_at: now,
          inserted_at: now,
          updated_at: now
        }
      ])

      [m1, m2, m3] = for _ <- 1..3, do: Ecto.UUID.bingenerate()

      Repo.insert_all(
        "messages",
        for {id, seq, minted_by} <- [
              {m1, 0, old_row.id},
              {m2, 1, old_row.id},
              {m3, 2, child_row.id}
            ] do
          %{
            id: id,
            agent_id: agent,
            identity: id,
            role: "user",
            seq: seq,
            first_request_id: minted_by,
            inserted_at: now
          }
        end
      )

      Repo.query!(
        "UPDATE gateway_requests SET accreted_at = $1, thread_len = 2 WHERE id = $2",
        [now, old_row.id]
      )

      Repo.query!(
        "UPDATE gateway_requests SET accreted_at = $1, thread_len = 3, thread_parent_id = $2 WHERE id = $3",
        [now, old_row.id, child_row.id]
      )

      child = Ecto.UUID.load!(child_row.id)

      assert Enum.map(Accretion.thread_rows(child), & &1.id) ==
               Enum.map([m1, m2, m3], &Ecto.UUID.load!/1)

      assert Retention.prune_ledger(@cutoff) == 1

      assert Enum.map(Accretion.thread_rows(child), & &1.id) ==
               Enum.map([m1, m2, m3], &Ecto.UUID.load!/1)

      assert Repo.one!(
               from r in "gateway_requests",
                 where: r.id == ^child_row.id,
                 select: r.thread_parent_id
             ) == nil
    end
  end

  # ADR-0035: ADR-0031's contract is that a label survives its content's
  # *bytes*, not its content's *window*. Nothing collected these before, so
  # every re-derive added permanently to a population no reader reaches.
  describe "sweep_superseded_insights/2" do
    test "collects a label that anchors nothing, and its work products with it" do
      insight = seed_insight(@old)
      product = seed_work_product(insight)

      assert Retention.sweep_superseded_insights(@cutoff) == 1
      assert Repo.aggregate(from(ti in "turn_insights", select: ti.id), :count) == 0

      # By the cascading foreign key, not a second pass.
      refute Repo.exists?(from wp in "work_products", where: wp.id == ^product)
    end

    test "spares a label a reader can still reach, however old" do
      # The ADR-0031 promise intact: a label still anchored to a live turn is
      # never touched, whatever happened to the bytes behind it.
      insight = seed_insight(@old)
      seed_anchor(insight)

      assert Retention.sweep_superseded_insights(@cutoff) == 0
      assert Repo.aggregate(from(ti in "turn_insights", select: ti.id), :count) == 1
    end

    test "spares a superseded label still inside the window" do
      seed_insight(recent())

      assert Retention.sweep_superseded_insights(@cutoff) == 0
      assert Repo.aggregate(from(ti in "turn_insights", select: ti.id), :count) == 1
    end

    test "sweeps all three tiers" do
      seed_insight(@old)
      seed_call_insight(@old)
      seed_session_insight(@old)

      assert Retention.sweep_superseded_insights(@cutoff) == 3
    end
  end

  defp seed_insight(at) do
    id = Ecto.UUID.bingenerate()

    Repo.insert_all("turn_insights", [
      %{
        id: id,
        digest_hash: :crypto.hash(:sha256, id),
        summary: "a superseded label",
        activity: "implement",
        domain: "backend",
        keywords: [],
        model_id: "m",
        backend_id: "b",
        taxonomy_version: "1",
        inserted_at: at,
        updated_at: at
      }
    ])

    id
  end

  defp seed_call_insight(at) do
    id = Ecto.UUID.bingenerate()

    Repo.insert_all("call_insights", [
      %{
        id: id,
        digest_hash: :crypto.hash(:sha256, id),
        summary: "a superseded call label",
        model_id: "m",
        backend_id: "b",
        taxonomy_version: "1",
        inserted_at: at,
        updated_at: at
      }
    ])

    id
  end

  defp seed_session_insight(at) do
    id = Ecto.UUID.bingenerate()

    Repo.insert_all("session_insights", [
      %{
        id: id,
        session_key_hash: :crypto.hash(:sha256, id),
        purpose: "a superseded session label",
        primary_activity: "explore",
        primary_domain: "software",
        archetype: "exploration",
        outcome: "inconclusive",
        keywords: [],
        turns_seen: 0,
        turns_total: 0,
        turns_labeled: 0,
        truncated: false,
        hard_products: 0,
        model_id: "m",
        backend_id: "b",
        taxonomy_version: "1",
        session_taxonomy_version: "1",
        digest_version: "1",
        inserted_at: at,
        updated_at: at
      }
    ])

    id
  end

  defp seed_work_product(insight_id) do
    id = Ecto.UUID.bingenerate()
    now = DateTime.utc_now()

    Repo.insert_all("work_products", [
      %{
        id: id,
        turn_insight_id: insight_id,
        kind: "answer",
        source: "llm",
        refs: %{},
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  # A live anchor needs a live turn, and `labeled_turns.turn_id` references
  # `messages` — so the anchor is only real if the message row is.
  defp seed_anchor(insight_id) do
    session_id = Ecto.UUID.bingenerate()
    agent_id = Ecto.UUID.bingenerate()
    message_id = Ecto.UUID.bingenerate()
    now = DateTime.utc_now()

    Repo.insert_all("sessions", [
      %{
        id: session_id,
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        request_count: 1,
        inserted_at: now,
        updated_at: now
      }
    ])

    Repo.insert_all("agents", [
      %{
        id: agent_id,
        session_id: session_id,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    Repo.insert_all("messages", [
      %{
        id: message_id,
        agent_id: agent_id,
        identity: :crypto.hash(:sha256, message_id),
        role: "user",
        seq: 0,
        turn_id: message_id,
        turn_boundary: true,
        inserted_at: now
      }
    ])

    Repo.insert_all("labeled_turns", [
      %{
        id: Ecto.UUID.bingenerate(),
        turn_id: message_id,
        turn_insight_id: insight_id,
        inserted_at: now
      }
    ])
  end

  describe "sweep_unreferenced/1" do
    test "spares a block still referenced through token_attributions" do
      # The old sweep anti-joined request_blocks alone; a block held only by a
      # pinned attribution would have hit the FK and crashed the sweep.
      chain = chain_id()
      [row] = seed_chain!(chain, [:recent])
      now = DateTime.utc_now()
      block = :crypto.hash(:sha256, "attributed-block")

      Repo.insert_all("content_blocks", [
        %{
          hash: block,
          block_hash_version: 1,
          block_type: "text",
          section: "messages",
          char_len: 3,
          byte_len: 3,
          first_seen_at: now
        }
      ])

      Repo.insert_all("token_attributions", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: row.id,
          block_hash: block,
          direction: "input",
          tokens: 3,
          method: "estimate",
          basis: "full",
          inserted_at: now
        }
      ])

      assert Retention.sweep_unreferenced() == 0
      assert Repo.aggregate(from(c in "content_blocks", select: c.hash), :count) == 1
    end

    test "spares a block still referenced through the accretion thread" do
      # message_blocks outlive the ledger rows that built them: the thread is
      # per-session, not per-request, and pruning requests must not let the
      # sweep tear blocks out from under it.
      now = DateTime.utc_now()
      block = :crypto.hash(:sha256, "thread-block")

      Repo.insert_all("content_blocks", [
        %{
          hash: block,
          block_hash_version: 1,
          block_type: "text",
          section: "messages",
          char_len: 4,
          byte_len: 4,
          first_seen_at: now
        }
      ])

      session_id = Ecto.UUID.bingenerate()

      Repo.insert_all("sessions", [
        %{
          id: session_id,
          source: "client_header",
          started_at: now,
          last_seen_at: now,
          inserted_at: now,
          updated_at: now
        }
      ])

      agent_id = Ecto.UUID.bingenerate()

      Repo.insert_all("agents", [
        %{
          id: agent_id,
          session_id: session_id,
          kind: "main",
          first_seen_at: now,
          last_seen_at: now,
          inserted_at: now,
          updated_at: now
        }
      ])

      message_id = Ecto.UUID.bingenerate()

      Repo.insert_all("messages", [
        %{
          id: message_id,
          agent_id: agent_id,
          identity: :crypto.hash(:sha256, "msg"),
          role: "user",
          seq: 0,
          inserted_at: now
        }
      ])

      Repo.insert_all("message_blocks", [
        %{message_id: message_id, position: 0, block_hash: block}
      ])

      assert Retention.sweep_unreferenced() == 0
      assert Repo.aggregate(from(c in "content_blocks", select: c.hash), :count) == 1
    end
  end

  describe "the scheduled sweep" do
    setup do
      original = Application.get_env(:ixway, Retention, [])
      on_exit(fn -> Application.put_env(:ixway, Retention, original) end)
      :ok
    end

    test "a nil ledger_days prunes nothing" do
      chain = chain_id()
      seed_chain!(chain, [:old, :old])

      Application.put_env(:ixway, Retention,
        raw_capture_days: nil,
        forget_content_days: nil,
        ledger_days: nil
      )

      assert :ok = perform_job(RetentionSweep, %{})

      # Nil means "keep forever", never "sweep everything" — billing records
      # must not be deletable by an absent config key.
      assert seqs(chain) == [1, 2]
      assert anchor(chain) == nil
    end

    test "a configured ledger_days prunes and anchors through the worker" do
      chain = chain_id()
      [old_row | _] = seed_chain!(chain, [:old, :old, :recent])

      Repo.insert_all("raw_captures", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: old_row.id,
          method: "POST",
          path: "/v1/messages",
          inserted_at: DateTime.utc_now()
        }
      ])

      Application.put_env(:ixway, Retention,
        raw_capture_days: nil,
        forget_content_days: nil,
        ledger_days: 30
      )

      assert :ok = perform_job(RetentionSweep, %{})

      assert seqs(chain) == [3]
      assert %{seq: 2} = anchor(chain)
      assert Chain.verify(chain_id: chain).ok?

      # The prune's cascade reclaimed the capture even with the raw-capture
      # window disabled: dependents follow their ledger row.
      assert Repo.aggregate(from(c in "raw_captures", select: c.id), :count) == 0
    end
  end
end
