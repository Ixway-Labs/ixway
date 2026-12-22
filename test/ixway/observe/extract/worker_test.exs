defmodule Ixway.Observe.Extract.WorkerTest do
  @moduledoc """
  The labeling worker: memoization, re-attachment, backoff.

  The contract under test is the first failing test, verbatim: the
  worker skips unchanged digests with **zero backend calls**, labels changed
  ones, and backs off on failure without losing the turn. The reset/re-derive
  test is the reingest contract end to end — reingest re-mints every `binary_id`,
  so a second derivation must cost zero labels and every turn must re-anchor
  to its new boundary message by digest hash, never row id (ADR-0030).

  Anchoring is per turn and additive since ADR-0033: several byte-identical
  turns share one label and each keeps its own anchor, so the counts here
  deliberately differ — the corpus is six turns over five labels.

  Async false: the worker resolves its backend from application config, and
  the stub counts its calls in this process.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.{Accretion, ContentBlock, Derive, Message, MessageBlock, Session, ToolCall}

  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallInsight,
    Eligibility,
    LabeledCall,
    LabeledTurn,
    TurnInsight,
    Worker,
    WorkProduct
  }

  alias Ixway.Observe.{Output, Outputs}
  alias Ixway.OutputsCorpus
  alias Ixway.TreeCorpus
  alias Ixway.TreeSnapshot

  setup_all do
    %{
      content_snapshot: TreeSnapshot.build(store_content: true),
      metadata_snapshot: TreeSnapshot.build()
    }
  end

  setup do
    original = Application.get_env(:ixway, Ixway.Observe.Extract)
    Application.put_env(:ixway, Ixway.Observe.Extract, backend: ExtractStubBackend)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Ixway.Observe.Extract, original),
        else: Application.delete_env(:ixway, Ixway.Observe.Extract)
    end)

    :ok
  end

  # The subagent's biggest Bash call — a wire id, stable across reingest.
  @big_bash "toolu_01UwXudUxrfenpd6AV1PWYTY"

  defp perform(turn_id),
    do:
      Worker.perform(%Oban.Job{
        args: Extract.automatic_args(%{"turn_id" => turn_id})
      })

  defp perform_call(tool_call_id),
    do:
      Worker.perform(%Oban.Job{
        args: Extract.automatic_args(%{"tool_call_id" => tool_call_id})
      })

  defp call_id(tool_use_id) do
    Repo.one!(
      from t in ToolCall,
        where: t.tool_use_id == ^tool_use_id,
        select: type(t.id, Ecto.UUID)
    )
  end

  defp anchored_call_ids do
    Repo.all(from lc in LabeledCall, select: type(lc.tool_call_id, Ecto.UUID))
  end

  # A byte-identical sibling of an existing call: same blocks, new wire id and
  # new row. The corpus has no natural pair — five calls, five digests — but
  # this is the commonest shape on a real plane, where the same `git status`
  # or the same file read recurs all day and hashes alike every time.
  defp clone_call(tool_use_id, new_use_id) do
    original = Repo.one!(from t in ToolCall, where: t.tool_use_id == ^tool_use_id)

    %{original | id: Ecto.UUID.generate(), tool_use_id: new_use_id}
    |> Map.put(:__meta__, %{original.__meta__ | state: :built})
    |> Repo.insert!()
    |> Map.fetch!(:id)
  end

  defp label_all do
    for turn_id <- Eligibility.eligible_turn_ids(), do: {turn_id, perform(turn_id)}
  end

  # Two eligible turns whose digests are byte-identical. The 2.1.332 recording
  # has no such pair (2.1.220 had a duplicated branch), so the second turn is a
  # clone of the main agent's first: see `TreeCorpus.add_twin_turn/0`.
  defp duplicate_turn_pair do
    {original, twin} = TreeCorpus.add_twin_turn()
    Enum.sort([original, twin])
  end

  describe "labeling" do
    test "labels an eligible turn and persists the row with its products", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      results = label_all()

      assert length(results) == 8
      assert Enum.all?(results, &match?({_turn_id, :ok}, &1))
      # Eight turns, eight labels: no two turns of this recording have
      # byte-identical digests, so the memo dedups nothing here. The deduplicating case is
      # the cloned-turn test below.
      assert Repo.aggregate(TurnInsight, :count) == 8
      assert Repo.aggregate(LabeledTurn, :count) == 8

      # The four turns that answer in prose: each detector candidate flowed
      # through the digest and — unconsumed by the stub's empty work_products —
      # persisted as deterministic evidence.
      products = Repo.all(WorkProduct)
      assert length(products) == 4
      assert Enum.all?(products, &(&1.kind == "answer" and &1.source == "deterministic"))

      for product <- products do
        assert Repo.get_by(LabeledTurn, turn_id: product.turn_id)
      end
    end

    # The defect ADR-0033 fixes, stated at its smallest: labeling the second
    # of two byte-identical turns must not unlabel the first. This failed
    # before the anchor split — `reattach/2` moved the single `turn_id`.
    test "a second byte-identical turn anchors beside the first, never instead of it", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      # Two turns, one digest.
      [first, second] = duplicate_turn_pair()

      assert :ok = perform(first)
      assert :ok = perform(second)

      assert Repo.aggregate(TurnInsight, :count) == 1
      # One backend call for two turns — the memo still earns its keep.
      assert ExtractStubBackend.calls() == 1

      anchored = Repo.all(from lt in LabeledTurn, select: type(lt.turn_id, Ecto.UUID))
      assert Enum.sort(anchored) == Enum.sort([first, second])
    end

    # Regression: this used to cancel, which is terminal. Extraction being off
    # is a property of whichever node picked the job up, not of the job — any
    # `mix` task that boots the app is a second Oban node without the
    # `IXWAY_EXTRACT_*` environment, and it would grab and destroy work the
    # configured server could do. That silently killed 6,282 jobs on one
    # deployment, 649 of them in one six-second burst during a
    # `mix ixway.audit` run.
    @tag :regression
    test "extraction off snoozes rather than cancels — another node may be configured" do
      Application.delete_env(:ixway, Ixway.Observe.Extract)

      assert {:snooze, seconds} = perform(Ecto.UUID.generate())
      assert seconds > 0
    end

    test "a turn with no retained content cancels — no label is possible, by design", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      [turn_id | _rest] = Eligibility.eligible_turn_ids()

      assert {:cancel, :content_unavailable} = perform(turn_id)
      assert ExtractStubBackend.calls() == 0
    end

    test "a turn deleted between enqueue and execution cancels" do
      assert {:cancel, :turn_missing} = perform(Ecto.UUID.generate())
    end
  end

  test "a memo hit links retained products after an output backfill without inference" do
    session_id = OutputsCorpus.seed_and_derive()

    turn_id =
      Repo.one!(
        from tc in ToolCall,
          join: m in Message,
          on: m.id == tc.use_message_id,
          where: tc.session_id == ^session_id and tc.tool_use_id == "toolu_out_02",
          select: type(m.turn_id, Ecto.UUID)
      )

    assert :ok = perform(turn_id)

    assert Repo.exists?(
             from wp in WorkProduct,
               where: wp.turn_id == ^turn_id and wp.kind == "commit" and not is_nil(wp.output_id)
           )

    calls = ExtractStubBackend.calls()

    Repo.delete_all(from o in Output, where: o.locator == "0123abc")

    assert Repo.exists?(
             from wp in WorkProduct,
               where: wp.turn_id == ^turn_id and wp.kind == "commit" and is_nil(wp.output_id)
           )

    assert {:ok, _} = Outputs.derive(session_id, :all)

    assert :ok = perform(turn_id)
    assert ExtractStubBackend.calls() == calls
    output_id = Repo.one!(from o in Output, where: o.locator == "0123abc", select: o.id)

    assert Repo.exists?(
             from wp in WorkProduct,
               where:
                 wp.turn_id == ^turn_id and wp.kind == "commit" and wp.output_id == ^output_id
           )
  end

  describe "the memo skip" do
    test "an unchanged digest is skipped with zero backend calls", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      [turn_id | _rest] = Enum.sort(Eligibility.eligible_turn_ids())

      assert :ok = perform(turn_id)
      assert ExtractStubBackend.calls() == 1

      assert :ok = perform(turn_id)
      assert ExtractStubBackend.calls() == 1
      assert Repo.aggregate(TurnInsight, :count) == 1
    end

    test "reset and re-derive re-labels nothing and re-attaches every row", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      label_all()
      calls_after_labeling = ExtractStubBackend.calls()
      assert Repo.aggregate(TurnInsight, :count) == 8

      # The reingest shape: reset accretion, re-derive the same capture.
      # Every message row is re-minted, and each anchor goes with the message
      # it named — an anchor to a row that no longer exists is not a fact
      # worth keeping (ADR-0033). The labels themselves survive untouched.
      session_id = Repo.one!(from s in Session, select: type(s.id, Ecto.UUID))
      :ok = Accretion.reset(session_id)
      rederive_all()
      assert Repo.aggregate(LabeledTurn, :count) == 0
      assert Repo.aggregate(TurnInsight, :count) == 8

      results = label_all()

      assert Enum.all?(results, &match?({_turn_id, :ok}, &1))
      assert ExtractStubBackend.calls() == calls_after_labeling
      assert Repo.aggregate(TurnInsight, :count) == 8

      # Re-anchored by content identity: every turn points at a live boundary
      # message again, and so does the work-product evidence under it.
      live = MapSet.new(Repo.all(from m in Message, select: m.id))

      assert Repo.aggregate(LabeledTurn, :count) == 8

      for anchor <- Repo.all(LabeledTurn) do
        assert anchor.turn_id in live
      end

      for product <- Repo.all(WorkProduct) do
        assert product.turn_id in live
      end
    end
  end

  describe "call labeling" do
    test "labels a call and anchors the row to it", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      id = call_id(@big_bash)

      assert :ok = perform_call(id)

      assert [insight] = Repo.all(CallInsight)
      assert insight.summary == "listed the failing tests"
      assert insight.backend_id == "stub"

      # The label names no call; the anchor names this one (ADR-0037).
      assert [anchor] = Repo.all(LabeledCall)
      assert anchor.tool_call_id == id
      assert anchor.call_insight_id == insight.id
    end

    # The defect ADR-0037 fixes, stated at its smallest, and the exact shape
    # that capped call coverage at 96% on one deployment: labeling the
    # second of two byte-identical calls must not unlabel the first. This
    # failed before the anchor split — `reattach_call/3` moved the label's
    # single `tool_call_id`, and 214 calls were left permanently unlabelable,
    # since the label they needed already existed and no pass would mint
    # another.
    test "a second byte-identical call anchors beside the first, never instead of it", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      first = call_id(@big_bash)
      second = clone_call(@big_bash, "toolu_01SiblingOfTheBigBashCall")

      assert :ok = perform_call(first)
      assert :ok = perform_call(second)

      assert Repo.aggregate(CallInsight, :count) == 1
      # One backend call for two calls — the memo still earns its keep.
      assert ExtractStubBackend.calls() == 1

      assert Enum.sort(anchored_call_ids()) == Enum.sort([first, second])
    end

    test "an unchanged call digest is skipped with zero backend calls", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      id = call_id(@big_bash)

      assert :ok = perform_call(id)
      assert ExtractStubBackend.calls() == 1

      assert :ok = perform_call(id)
      assert ExtractStubBackend.calls() == 1
      assert Repo.aggregate(CallInsight, :count) == 1
    end

    test "reset and re-derive re-labels nothing and re-attaches by content identity", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      assert :ok = perform_call(call_id(@big_bash))
      assert ExtractStubBackend.calls() == 1

      # The reingest shape: tool_call rows cascade away with their agents and
      # re-mint on re-derivation. The anchor goes with the row it named — an
      # anchor to a call that no longer exists is not a fact worth keeping —
      # and the label survives, keyed by content.
      session_id = Repo.one!(from s in Session, select: type(s.id, Ecto.UUID))
      :ok = Accretion.reset(session_id)
      rederive_all()
      assert Repo.aggregate(LabeledCall, :count) == 0
      assert Repo.aggregate(CallInsight, :count) == 1

      fresh_id = call_id(@big_bash)
      assert :ok = perform_call(fresh_id)

      assert ExtractStubBackend.calls() == 1
      assert Repo.aggregate(CallInsight, :count) == 1
      assert anchored_call_ids() == [fresh_id]
    end

    test "a call with no retained content cancels — no label is possible, by design", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      id = call_id(@big_bash)

      assert {:cancel, :content_unavailable} = perform_call(id)
      assert ExtractStubBackend.calls() == 0
    end

    test "a call deleted between enqueue and execution cancels" do
      assert {:cancel, :call_missing} = perform_call(Ecto.UUID.generate())
    end

    @tag :regression
    test "extraction off snoozes rather than cancels — another node may be configured" do
      Application.delete_env(:ixway, Ixway.Observe.Extract)

      assert {:snooze, seconds} = perform_call(Ecto.UUID.generate())
      assert seconds > 0
    end

    test "a rate-limited backend snoozes; the call is never lost", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      id = call_id(@big_bash)

      Process.put(:extract_stub_call_response, {:error, {:rate_limited, 17}})
      assert {:snooze, 17} = perform_call(id)
      assert Repo.aggregate(CallInsight, :count) == 0

      Process.delete(:extract_stub_call_response)
      assert :ok = perform_call(id)
      assert Repo.aggregate(CallInsight, :count) == 1
    end
  end

  describe "backoff" do
    test "a rate-limited backend snoozes for its retry-after", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      [turn_id | _rest] = Eligibility.eligible_turn_ids()

      Process.put(:extract_stub_response, {:error, {:rate_limited, 17}})

      assert {:snooze, 17} = perform(turn_id)
      assert Repo.aggregate(TurnInsight, :count) == 0
    end

    test "an unreachable backend snoozes rather than burning retries", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      [turn_id | _rest] = Eligibility.eligible_turn_ids()

      Process.put(
        :extract_stub_response,
        {:error, %Req.TransportError{reason: :econnrefused}}
      )

      assert {:snooze, 60} = perform(turn_id)
    end

    test "a 529 snoozes — it is transient overload, on the self path our own", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      [turn_id | _rest] = Eligibility.eligible_turn_ids()

      Process.put(:extract_stub_response, {:error, {:status, 529}})

      assert {:snooze, 60} = perform(turn_id)
      assert Repo.aggregate(TurnInsight, :count) == 0
    end

    test "any other failure is an error for Oban's backoff — the turn is never lost", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      [turn_id | _rest] = Eligibility.eligible_turn_ids()

      Process.put(:extract_stub_response, {:error, :unparseable_label})

      assert {:error, :unparseable_label} = perform(turn_id)
      assert Repo.aggregate(TurnInsight, :count) == 0

      # The failure consumed nothing: the turn labels fine on the next attempt.
      Process.delete(:extract_stub_response)
      assert :ok = perform(turn_id)
      assert Repo.aggregate(TurnInsight, :count) == 1
    end
  end

  describe "a changed digest" do
    test "re-labels through the backend; the old row stays, stale and queryable", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      [turn_id | _rest] = Enum.sort(Eligibility.eligible_turn_ids())

      assert :ok = perform(turn_id)
      assert ExtractStubBackend.calls() == 1
      %TurnInsight{digest_hash: first_hash} = Repo.one!(TurnInsight)

      # Move the memo key at the source: rewrite one of the turn's content
      # blocks, the way a redaction pass or a changed detector would.
      block_hash =
        Repo.one!(
          from mb in MessageBlock,
            where: mb.message_id == ^turn_id,
            order_by: mb.position,
            limit: 1,
            select: mb.block_hash
        )

      Repo.update_all(
        from(c in ContentBlock, where: c.hash == ^block_hash),
        set: [content: Jason.encode!(%{"type" => "text", "text" => "edited at the source"})]
      )

      assert :ok = perform(turn_id)
      assert ExtractStubBackend.calls() == 2
      assert Repo.aggregate(TurnInsight, :count) == 2

      fresh = Repo.one!(from ti in TurnInsight, where: ti.digest_hash != ^first_hash)

      # The turn's anchor moved to the fresh label — a turn has one current
      # label — while the superseded row stays queryable with none. This is
      # the one case where an anchor legitimately changes hands: the *turn's*
      # content changed, not a sibling's (ADR-0033).
      assert [%{turn_id: ^turn_id, turn_insight_id: insight_id}] =
               Repo.all(
                 from lt in LabeledTurn,
                   select: %{
                     turn_id: type(lt.turn_id, Ecto.UUID),
                     turn_insight_id: type(lt.turn_insight_id, Ecto.UUID)
                   }
               )

      assert insight_id == fresh.id
    end
  end

  defp rederive_all do
    ids =
      Repo.all(
        from r in "gateway_requests",
          order_by: r.chain_seq,
          select: type(r.id, Ecto.UUID)
      )

    Enum.each(ids, fn id -> :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}}) end)
  end
end
