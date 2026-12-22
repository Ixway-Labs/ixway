defmodule Ixway.Observe.Extract.EphemeralTest do
  @moduledoc """
  The ephemeral retention tier (ADR-0031, ADR-0072): labeling from bytes in
  hand, in a deployment that writes no content down.

  Three properties carry the tier, and each is a separate `describe` below.

  **The digest is byte-identical to the stored path's, for a turn one branch
  produced.** That is the economic argument: an ephemeral label and a stored
  label of the same turn share one memo key, so a deployment that turns
  capture on later inherits every label it already bought, and a mixed
  deployment anchors its ephemeral rows for free. The corpus proves it by
  hash, against the very turn each request closed — and proves the exception
  in the same breath, because `Digest.load_turn/1` unions abandoned branches
  and a replayed history never does.

  **Exactly one turn is offered per request, and it is the one the newest
  boundary just closed.** Every request replays the whole conversation, so
  offering every closed turn would be quadratic in a session — the cost
  accretion exists to avoid. The last-closed rule is O(1) and self-repairing:
  a turn missed while the backend was down is re-offered by the next request.

  **The label anchors to the request first.** `labeled_requests` carries the
  pairing (ADR-0073), and once the request's thread is accreted the label is
  also pinned to the stored turn it closed (ADR-0278).

  Async false: the tier reads application env and the operator settings, the
  suite's one global.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe.{
    Accretion,
    Agent,
    Blocks,
    Derive,
    Envelope,
    Message,
    RequestRecord,
    Session,
    SessionAgents,
    Sessions,
    Settlement,
    ToolCall
  }

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Classify
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{Detectors, Digest, Ephemeral, Insights, SessionDigest}
  alias Ixway.Observe.Extract.{LabeledCall, LabeledRequest, LabeledRequestCall, LabeledTurn}
  alias Ixway.Observe.Extract.{TurnInsight, Worker, WorkProduct}
  alias Ixway.Observe.Extract.WorkContext
  alias Ixway.SessionFixture
  alias Ixway.TreeCorpus
  alias IxwayWeb.SessionReplay

  setup do
    original = Application.get_env(:ixway, Extract)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    :ok
  end

  defp configure(config), do: Application.put_env(:ixway, Extract, config)

  defp on(extra \\ []),
    do: configure([backend: Ixway.ExtractStubBackend, ephemeral: true] ++ extra)

  import Ixway.EphemeralMessages

  describe "closed_turn/1 — parity with the stored path" do
    test "an unbranched turn digests identically from bytes and from accreted rows" do
      TreeCorpus.seed_and_derive(store_content: true)

      pairs =
        TreeCorpus.name()
        |> SessionFixture.load()
        |> Enum.filter(fn exchange ->
          Classify.classify(exchange.request, %{
            agent_id: exchange.meta["agent_id"],
            path: exchange.meta["path"]
          }).in_thread?
        end)
        |> Enum.flat_map(&pair_with_stored_turn/1)

      unbranched = Enum.reject(pairs, & &1.branched?)

      # The fixture has to exercise the thing, or the assertion below passes
      # by describing an empty set.
      assert unbranched != []

      for pair <- unbranched do
        assert Digest.hash(pair.ephemeral) == Digest.hash(pair.stored),
               "request #{pair.seq} digests differently from bytes than from its own " <>
                 "accreted rows — the two tiers no longer share a memo key"
      end
    end

    test "a turn with abandoned branches keys twice, and that is a cost, not a defect" do
      # `Digest.load_turn/1` reads every message carrying the turn id, across
      # every branch that extended it; a client replays only the branch it
      # kept. This corpus has three requests extending one parent, so its
      # accreted first turn renders one assistant reply three times and the
      # replayed history renders it once.
      #
      # Named as a test rather than left to be discovered: it means a
      # deployment that turns capture on later re-labels its branched turns,
      # while every linear turn's label carries over free. Nothing is wrong
      # under either tier alone — the three ephemeral offers of that turn
      # agree with each other, which is what the memo needs.
      TreeCorpus.seed_and_derive(store_content: true)

      branched =
        TreeCorpus.name()
        |> SessionFixture.load()
        |> Enum.flat_map(&pair_with_stored_turn/1)
        |> Enum.filter(& &1.branched?)

      assert branched != []
      assert Enum.all?(branched, &(Digest.hash(&1.ephemeral) != Digest.hash(&1.stored)))

      # Self-consistent within the tier: every request that re-offers the same
      # branched turn produces the same bytes, so it costs one label.
      assert branched |> Enum.map(& &1.ephemeral) |> Enum.uniq() |> length() == 1
    end
  end

  # This request's ephemeral digest beside the digest the accreted rows produce
  # for the very turn it closed — found through the request's own thread, so
  # the two are the same turn rather than two turns that happen to look alike.
  defp pair_with_stored_turn(exchange) do
    with {:ok, turn} <- Ephemeral.closed_turn(exchange.request),
         request_id when is_binary(request_id) <- request_id(exchange.seq),
         boundaries = [_ | _] <- thread_boundaries(request_id),
         [_open, closed | _earlier] <- Enum.reverse(boundaries),
         {:ok, messages} <- Digest.load_turn(closed.turn_id) do
      candidates =
        messages |> Detectors.detect() |> Detectors.attach_tool_call_ids(closed.turn_id)

      [
        %{
          seq: exchange.seq,
          ephemeral: turn.digest,
          stored: Digest.build(messages, candidates),
          branched?: accreted_count(closed.turn_id) != closed.in_thread
        }
      ]
    else
      _no_closed_turn -> []
    end
  end

  defp request_id(seq) do
    Repo.one(
      from r in "gateway_requests", where: r.chain_seq == ^seq, select: type(r.id, :binary_id)
    )
  end

  # The boundary messages of this request's own thread, in replay order, each
  # with how many of that turn's messages this request actually carried.
  defp thread_boundaries(request_id) do
    turns = thread_turns(request_id)

    for {turn_id, true} <- turns do
      %{
        turn_id: turn_id,
        in_thread: Enum.count(turns, fn {turn, _boundary} -> turn == turn_id end)
      }
    end
  end

  # Each message of the request's thread as {turn, boundary?}, in replay
  # order, however accretion recorded the thread (ADR-0144).
  defp thread_turns(request_id) do
    ids = request_id |> Accretion.thread_rows() |> Enum.map(& &1.id)

    turns =
      Repo.all(
        from m in Message,
          where: m.id in ^ids,
          select: {m.id, {type(m.turn_id, :binary_id), m.turn_boundary}}
      )
      |> Map.new()

    Enum.map(ids, &Map.fetch!(turns, &1))
  end

  defp accreted_count(turn_id),
    do: Repo.aggregate(from(m in Message, where: m.turn_id == ^turn_id), :count)

  describe "offer/2 — the consent gate" do
    test "on by default once a backend is configured (ADR-0279)" do
      configure(backend: Ixway.ExtractStubBackend)

      assert %{digest: _} = Ephemeral.offer(two_turn_body(), main_verdict())
    end

    test "turned off by name, it offers nothing" do
      configure(backend: Ixway.ExtractStubBackend, ephemeral: false)

      refute Ephemeral.offer(two_turn_body(), main_verdict())
    end

    test "on, with no backend, is still off — a tier with nowhere to send is not a tier" do
      configure(ephemeral: true)

      refute Ephemeral.offer(two_turn_body(), main_verdict())
    end

    test "on, with a backend, offers the closed turn" do
      on()

      assert %{digest: digest} = Ephemeral.offer(two_turn_body(), main_verdict())
      assert digest =~ "fix the flaky login test"
    end

    test "client work context reaches an ephemeral digest without retained request bytes" do
      on()
      context = %{"name" => "notes", "repository" => "forge.example/team/notes"}
      provenance = %{"work_context" => %{"source" => "client_header", "context" => context}}

      body = Map.put(two_turn_body(), "metadata", %{"project" => "body project"})

      assert %{digest: digest} =
               Ephemeral.offer(body, main_verdict(), capture_provenance: provenance)

      assert WorkContext.resolve(digest, nil) ==
               WorkContext.normalize(%{"contexts" => [Map.put(context, "source", "reported")]})

      refute Repo.exists?(Ixway.Observe.RawCapture)
      refute Repo.exists?(Message)
    end

    test "ixway's own traffic is never offered — the loop rule, second layer" do
      on()

      for class <- [:ixway_extraction, :ixway_classification, :utility, :compaction] do
        refute Ephemeral.offer(two_turn_body(), %{class: class, in_thread?: false}),
               "#{class} reached the labeler"
      end
    end

    test "a request that has closed no turn offers nothing" do
      on()

      refute Ephemeral.offer(body([user([text("hello")])]), main_verdict())
    end

    test "an undecodable body is nothing to label, never a crash" do
      on()

      refute Ephemeral.offer(nil, main_verdict())
    end

    test "dispatching nothing is not an error" do
      assert Ephemeral.dispatch(nil, Ecto.UUID.generate()) == :none
    end
  end

  describe "label/3 — the label, and the anchor that makes it readable" do
    test "a fresh digest costs one backend call and anchors to the request" do
      request_id = seed_request()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, request_id)
      assert Ixway.ExtractStubBackend.calls() == 1

      assert %TurnInsight{} =
               insight = Repo.get_by(TurnInsight, digest_hash: Digest.hash(turn.digest))

      assert insight.summary == "fixed the flaky login test"

      # There is no turn row, so the turn-grain anchor stays empty; the
      # request-grain one is what a reader follows (ADR-0073).
      assert Repo.aggregate(LabeledTurn, :count) == 0

      assert %LabeledRequest{turn_insight_id: anchored} =
               Repo.get_by(LabeledRequest, gateway_request_id: request_id)

      assert anchored == insight.id
    end

    test "a memo hit anchors too — otherwise the second request reads as unlabeled" do
      # The defect ADR-0033 fixed at turn grain, which this grain would
      # reproduce by anchoring only on a fresh label: every request after the
      # first in a turn is a memo hit.
      first = seed_request()
      second = seed_request()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, first)
      before = Ixway.ExtractStubBackend.calls()

      assert :memo_hit = Ephemeral.label(Ixway.ExtractStubBackend, turn, second)
      assert Ixway.ExtractStubBackend.calls() == before
      assert Repo.aggregate(LabeledRequest, :count) == 2
    end

    test "a request that re-offers its own turn keeps one anchor, not two" do
      request_id = seed_request()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, request_id)
      assert :memo_hit = Ephemeral.label(Ixway.ExtractStubBackend, turn, request_id)

      assert Repo.aggregate(LabeledRequest, :count) == 1
    end

    test "a backend that refuses loses the label rather than retrying it" do
      # ADR-0031: the attempt rides the protocol's own redundancy. There is no
      # queue to retry from, because a queue would have to hold the digest.
      Process.put(:extract_stub_response, {:error, %Req.TransportError{reason: :econnrefused}})

      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :missed = Ephemeral.label(Ixway.ExtractStubBackend, turn, seed_request())
      assert Repo.aggregate(TurnInsight, :count) == 0
      assert Repo.aggregate(LabeledRequest, :count) == 0
    end
  end

  describe "what a reader can then see" do
    test "a serving span crosses a month boundary in chronological order" do
      {session_id, [first, second], closer} = seed_ephemeral_session(2)
      start = ~U[2026-08-31 23:59:58.000000Z]
      stop = ~U[2026-09-01 00:00:01.000000Z]

      # This lookup is scoped by session id, not a rolling time window.
      for {id, requested_at, completed_at} <- [
            {first, start, DateTime.add(start, 1, :second)},
            {second, DateTime.add(stop, -1, :second), stop},
            {closer, DateTime.add(stop, 1, :second), nil}
          ] do
        Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
          set: [requested_at: requested_at, completed_at: completed_at]
        )
      end

      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      assert [%{requests: 2, started_at: ^start, ended_at: ^stop}] =
               Insights.session_path(session_id).turns
    end

    test "the label reaches the insight rollups through the request anchor" do
      {session_id, _serving, closer} = seed_ephemeral_session()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      # The gap ADR-0073 closes: before the anchor these rollups were empty
      # however many labels the tier had written.
      assert [%{activity: "fix", domain: "software", turns: 1}] = Insights.category_mix()
      assert %{keyword: "flaky-test", turns: 1} in Insights.keyword_mix()
      assert Insights.org_coverage().labeled_turns == 1

      assert [%{summary: "fixed the flaky login test", turn_id: nil}] =
               Insights.for_session(session_id).turns
    end

    test "a no-capture session's turn facts carry work_context, as stored ones do" do
      # The session page reads `turn.work_context` for every turn; this tier
      # dropped the key, so every no-capture session page raised KeyError.
      {session_id, _serving, closer} = seed_ephemeral_session()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      assert [fact] = Insights.for_session(session_id).turns
      assert Map.has_key?(fact, :work_context)
    end

    test "a no-capture turn has a stored turn's shape: its agent is nil, not absent" do
      # A reader that asks a turn for its agent (the session page's ledger rows
      # and its replay) raised KeyError on every no-capture session, because
      # this tier's rows had `agent_key` and `agent_kind` but no `agent_id`.
      {session_id, _serving, closer} = seed_ephemeral_session()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      assert [row] = Insights.session_path(session_id).turns
      assert Map.fetch(row, :agent_id) == {:ok, nil}

      payload =
        SessionReplay.payload(%{
          requests: Sessions.timeline(session_id).requests,
          calls: [],
          turns: [row],
          roster: SessionAgents.roster(session_id),
          now: DateTime.utc_now()
        })

      # No agent was reconstructed, so the turn belongs to none and is not drawn.
      assert payload.turns == []
    end

    test "a no-capture turn has a stored turn's shape: its work context is nil, not absent" do
      # The session page merges every turn's work context, and raised
      # KeyError on any session whose turns came from this tier.
      {session_id, _serving, closer} = seed_ephemeral_session()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      assert [row] = Insights.for_session(session_id).turns
      assert Map.fetch(row, :work_context) == {:ok, nil}
    end

    test "a tool loop is one turn of work, not five" do
      # Five requests served turn 1 and the sixth closed it. Counting anchor
      # rows would call that five turns; counting runs calls it one.
      {session_id, serving, closer} = seed_ephemeral_session(5)
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      assert length(serving) == 5
      assert [%{requests: 5, billed_tokens: 500}] = Insights.session_path(session_id).turns
      assert [%{turns: 1}] = Insights.category_mix()
      assert Insights.org_coverage().labeled_turns == 1
    end

    test "the session tier is asked at all — accretion's trigger never fires here" do
      # ADR-0041's live trigger fires from accretion, which a no-capture
      # deployment never runs. Without a trigger of its own the session is
      # labelable and nothing ever asks.
      configure(backend: Ixway.ExtractStubBackend, ephemeral: true, session_tier: true)

      {session_id, _serving, closer} = seed_ephemeral_session()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      assert_enqueued(worker: Ixway.Observe.Extract.Worker, args: %{"session_id" => session_id})

      session = Repo.get(Ixway.Observe.Session, session_id)
      assert Insights.session_summary(session).state == :pending
    end

    test "detector-proven products reach the session, so `delivered` is reachable" do
      # `WorkProduct.turn_id` is nil under this tier, so `products_by_turn/1`
      # reached none of them — and `SessionInsight` gates `delivered` on a
      # product with a detector or confirmed source (ADR-0034), so every
      # no-capture session degraded to `partial` while its evidence sat in the
      # table unread.
      Process.put(
        :extract_stub_response,
        {:ok,
         %{
           label: %{
             "summary" => "committed the constraint fix",
             "activity" => "fix",
             "domain" => "software",
             "keywords" => ["spend-daily"],
             "work_products" => []
           },
           model_id: "stub-model-v1"
         }}
      )

      {session_id, _serving, closer} = seed_ephemeral_session()

      {:ok, turn} =
        Ephemeral.closed_turn(
          body([
            user([text("commit the fix")]),
            assistant([tool_use("t1", "Bash", %{"command" => "git commit -m wip"})]),
            user([tool_result("t1", "[main abc1234] wip")]),
            assistant([text("committed")]),
            user([text("thanks")])
          ])
        )

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      assert [%{products: products}] = Insights.session_path(session_id).turns

      assert %{kind: "commit", source: "deterministic"} =
               Enum.find(products, &(&1.kind == "commit"))

      assert {:ok, loaded} = SessionDigest.load_session(session_id)
      assert loaded.hard_products > 0
    end

    test "the session tier can summarize a session nothing was stored for" do
      # `SessionDigest` is driven entirely by `session_path/1`, so a session
      # with no boundary messages reported `coverage.labeled == 0` and the
      # whole tier answered `:not_labelable` — which is what the session page
      # rendered as "not eligible".
      {session_id, _serving, closer} = seed_ephemeral_session()
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      assert %{coverage: %{turns: 1, labeled: 1}} = Insights.session_path(session_id)
      assert {:ok, loaded} = SessionDigest.load_session(session_id)

      digest = SessionDigest.build(loaded)
      assert digest =~ "fixed the flaky login test"
      # ADR-0034 wrote this literal for exactly this posture, before the tier
      # that produces it existed.
      assert digest =~ "(opening text not retained)"
    end

    test "spend lands under the purpose of the turn the request was serving" do
      # The shift is the whole point: the anchor names the turn the *closer*
      # closed, and the requests being priced are the ones before it.
      {_session_id, _serving, closer} = seed_ephemeral_session(2)
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())

      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      by_activity = Map.new(Insights.purpose_spend(), &{&1.activity, &1})

      # Two requests served the labeled turn; the closer served the turn after
      # it, which nothing has closed, so it is unplaced rather than misfiled.
      assert %{requests: 2, tokens: 200} = by_activity["fix"]
      assert %{requests: 1} = by_activity[Insights.residual_labels().unplaced]
    end

    test "the split still conserves with an ephemeral session in it" do
      {_session_id, _serving, closer} = seed_ephemeral_session(2)
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, closer)

      rows = Insights.purpose_spend()

      assert rows |> Enum.map(& &1.requests) |> Enum.sum() ==
               Repo.aggregate(Ixway.Observe.RequestRecord, :count)
    end
  end

  describe "pinned to stored turns without a capture (ADR-0278)" do
    test "each label is pinned to the stored turn its request closed, and the path reads it" do
      session_id = TreeCorpus.seed_and_derive()
      on()
      labeled = label_corpus()

      # The fixture has to exercise the thing.
      assert labeled != []
      assert Repo.aggregate(LabeledTurn, :count) > 0
      assert_pins(labeled)

      # The session path reads stored turns, so a pinned label is what keeps
      # them from reading as unlabeled.
      path = Insights.session_path(session_id)
      pinned = Repo.all(from lt in LabeledTurn, select: type(lt.turn_id, :binary_id))

      for turn <- path.turns, turn.turn_id in pinned do
        assert turn.labeled?
        assert turn.summary == "fixed the flaky login test"
      end

      # A detector's product is written with no turn under this tier; the pin
      # is what places it on the stored turn.
      unanchored = from(wp in WorkProduct, where: is_nil(wp.turn_id))
      assert Repo.aggregate(unanchored, :count) > 0
      assert length(path.products) == Repo.aggregate(unanchored, :count)
      assert path.coverage.labeled >= length(Enum.uniq(pinned))
      assert Enum.all?(path.turns, &is_binary(&1.turn_id))
    end

    test "a label that lands before its request derives is pinned when it does" do
      TreeCorpus.seed_and_derive()
      on()
      labeled = label_corpus()
      Repo.delete_all(LabeledTurn)

      for {_exchange, request_id} <- labeled,
          do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})

      assert_pins(labeled)
    end

    test "a turn already labeled from its stored content keeps its label" do
      TreeCorpus.seed_and_derive()
      on()
      [{_exchange, request_id} | _] = labeled = label_corpus()
      [closed, _open] = request_id |> thread_boundaries() |> Enum.take(-2)

      other =
        Repo.insert!(%TurnInsight{
          digest_hash: :crypto.strong_rand_bytes(32),
          summary: "labeled from stored content",
          activity: "debugging",
          domain: "backend",
          keywords: [],
          model_id: "stored-tier",
          backend_id: "stub",
          taxonomy_version: "test"
        })

      Repo.update_all(from(lt in LabeledTurn, where: lt.turn_id == ^closed.turn_id),
        set: [turn_insight_id: other.id]
      )

      Enum.each(labeled, fn {_exchange, id} -> Ephemeral.anchor_turn(id) end)

      assert %LabeledTurn{turn_insight_id: kept} =
               Repo.get_by(LabeledTurn, turn_id: closed.turn_id)

      assert kept == other.id
    end
  end

  describe "tool calls from memory (ADR-0279)" do
    test "reused wire ids do not suppress labels for different call content" do
      on()
      first_request = seed_request()
      second_request = seed_request()

      [first] = finished_call("reused", "mix test", "2 failures")
      [second] = finished_call("reused", "mix format", "formatted the files")
      assert first.digest != second.digest

      assert :ok = Ephemeral.label_calls(ExtractStubBackend, [first], first_request)
      assert :ok = Ephemeral.label_calls(ExtractStubBackend, [second], second_request)

      first_anchor = Repo.get_by!(LabeledRequestCall, gateway_request_id: first_request)
      second_anchor = Repo.get_by!(LabeledRequestCall, gateway_request_id: second_request)
      assert first_anchor.call_insight_id != second_anchor.call_insight_id
    end

    test "a wire id alone cannot pin a label to a different stored call" do
      TreeCorpus.seed_and_derive()
      on()
      stored = Repo.one!(from t in ToolCall, order_by: t.id, limit: 1)
      [unrelated] = finished_call(stored.tool_use_id, "echo unrelated", "unrelated output")

      assert :ok = Ephemeral.label_calls(ExtractStubBackend, [unrelated], seed_request())
      refute Repo.get_by(LabeledCall, tool_call_id: stored.id)
    end

    test "a finished call digests identically from bytes and from stored rows" do
      TreeCorpus.seed_and_derive(store_content: true)
      on()

      pairs =
        for exchange <- in_thread_exchanges(),
            call <- Ephemeral.offered_calls(exchange.request),
            stored <- Repo.all(from t in ToolCall, where: t.tool_use_id == ^call.tool_use_id),
            {:ok, loaded} <- [Digest.load_call(stored.id)],
            do: {call.digest, Digest.build_call(loaded)}

      assert pairs != []
      assert Enum.all?(pairs, fn {memory, stored} -> memory == stored end)
    end

    test "without a capture, each finished call is labeled once and pinned to its stored call" do
      TreeCorpus.seed_and_derive()
      on()
      offered = label_corpus_calls()

      assert offered != []
      ids = offered |> Enum.map(& &1.tool_use_id) |> Enum.uniq()

      # Re-offered by every request of its turn, labeled and paired once.
      assert Repo.aggregate(LabeledRequestCall, :count) == length(ids)
      assert ExtractStubBackend.calls() <= length(ids)

      stored = Repo.all(from t in ToolCall, where: t.tool_use_id in ^ids, select: t.id)
      assert stored != []

      pinned =
        Repo.all(
          from lc in LabeledCall, where: lc.tool_call_id in ^stored, select: lc.tool_call_id
        )

      assert Enum.sort(pinned) == Enum.sort(stored)
    end

    test "a call label that lands before its request derives is pinned when it does" do
      TreeCorpus.seed_and_derive()
      on()
      offered = label_corpus_calls()
      Repo.delete_all(LabeledCall)

      for request_id <- offered |> Enum.map(& &1.request_id) |> Enum.uniq(),
          do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})

      ids = Enum.map(offered, & &1.tool_use_id)
      stored = Repo.aggregate(from(t in ToolCall, where: t.tool_use_id in ^ids), :count)
      assert stored > 0
      assert Repo.aggregate(LabeledCall, :count) == stored
    end

    test "turned off by name, no call is offered" do
      configure(backend: Ixway.ExtractStubBackend, ephemeral: false)

      body =
        body([
          user([text("run the tests")]),
          assistant([tool_use("t1", "Bash", %{"command" => "mix test"})]),
          user([tool_result("t1", "2 failures")])
        ])

      refute Ephemeral.offer(body, main_verdict())
      on()
      assert %{calls: [%{tool_use_id: "t1"}]} = Ephemeral.offer(body, main_verdict())
    end

    test "a request whose bodies are stored is left to the stored tier" do
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())
      assert Ephemeral.dispatch(turn, seed_request(), captured?: true) == :stored
    end
  end

  defp finished_call(id, command, result) do
    Ephemeral.offered_calls(
      body([
        user([text("run the command")]),
        assistant([tool_use(id, "Bash", %{"command" => command})]),
        user([tool_result(id, result)])
      ])
    )
  end

  defp in_thread_exchanges do
    for exchange <- SessionFixture.load(TreeCorpus.name()),
        Classify.classify(exchange.request, %{
          agent_id: exchange.meta["agent_id"],
          path: exchange.meta["path"]
        }).in_thread?,
        do: exchange
  end

  # Offers and labels every in-thread request's finished calls, the way the
  # labeling task would, and returns what was offered with its request.
  defp label_corpus_calls do
    for exchange <- in_thread_exchanges(),
        request_id = request_id(exchange.seq),
        calls = Ephemeral.offered_calls(exchange.request),
        :ok = Ephemeral.label_calls(ExtractStubBackend, calls, request_id),
        call <- calls,
        do: Map.put(call, :request_id, request_id)
  end

  # Labels every in-thread request's closed turn from its bytes, the way
  # settlement would, against the corpus derived without content.
  defp label_corpus do
    for exchange <- SessionFixture.load(TreeCorpus.name()),
        Classify.classify(exchange.request, %{
          agent_id: exchange.meta["agent_id"],
          path: exchange.meta["path"]
        }).in_thread?,
        {:ok, turn} <- [Ephemeral.closed_turn(exchange.request)],
        request_id = request_id(exchange.seq) do
      assert Ephemeral.label(Ixway.ExtractStubBackend, turn, request_id) in [:labeled, :memo_hit]
      {exchange, request_id}
    end
  end

  # The pin for each request is the second-to-last boundary of its own
  # thread, found here independently of `Ephemeral.anchor_turn/1`.
  defp assert_pins(labeled) do
    for {exchange, request_id} <- labeled do
      [closed, _open] = request_id |> thread_boundaries() |> Enum.take(-2)

      %LabeledRequest{turn_insight_id: insight} =
        Repo.get_by(LabeledRequest, gateway_request_id: request_id)

      assert %LabeledTurn{turn_insight_id: ^insight} =
               Repo.get_by(LabeledTurn, turn_id: closed.turn_id),
             "request #{exchange.seq}: its closed turn is not pinned to its label"
    end
  end

  describe "the turn a response finished (ADR-0282)" do
    # Turn 1: the user asks, the agent reads a file, the result comes back,
    # and the reply asks for nothing more. That reply is what ends the turn.
    defp finishing_body do
      body([
        user([text("fix the flaky login test")]),
        assistant([tool_use("toolu_f", "Read", %{"path" => "test.exs"})]),
        user([tool_result("toolu_f", "the test body")])
      ])
    end

    defp reply_blocks(blocks), do: Blocks.walk_response(blocks)

    test "is labeled from the reply, and the next request's closed turn reuses the label" do
      on()
      reply = text("Fixed the session plug.")
      assert {:ok, finished} = Ephemeral.finished_turn(finishing_body(), reply_blocks([reply]))

      # The next request replays that reply and opens turn 2, closing turn 1
      # from the replayed bytes. Same digest, so it costs no backend call.
      next =
        body(finishing_body()["messages"] ++ [assistant([reply]), user([text("now ship it")])])

      assert {:ok, closed} = Ephemeral.closed_turn(next)
      assert finished.digest == closed.digest

      assert :labeled = Ephemeral.label(ExtractStubBackend, finished, seed_request(), "finished")
      assert :memo_hit = Ephemeral.label(ExtractStubBackend, closed, seed_request())
    end

    test "a reply that asks for a tool finishes nothing" do
      blocks = reply_blocks([text("Running it."), tool_use("toolu_g", "Bash", %{})])
      assert :none = Ephemeral.finished_turn(finishing_body(), blocks)
    end

    test "a request with no boundary, or no reply, finishes nothing" do
      assert :none = Ephemeral.finished_turn(finishing_body(), [])

      no_boundary = body([user([tool_result("toolu_f", "the test body")])])
      assert :none = Ephemeral.finished_turn(no_boundary, reply_blocks([text("Done.")]))
    end

    test "is offered beside the closed turn only for a completed response" do
      on()
      blocks = reply_blocks([text("Fixed the session plug.")])
      opts = [response_blocks: blocks, completed?: true]

      assert %{finished: %{digest: _}} = Ephemeral.offer(finishing_body(), main_verdict(), opts)

      refute Map.has_key?(
               Ephemeral.offer(
                 finishing_body(),
                 main_verdict(),
                 Keyword.put(opts, :completed?, false)
               ) ||
                 %{},
               :finished
             )
    end

    test "a request anchors its closed and its finished turn side by side" do
      on()
      request_id = seed_request()
      {:ok, closed} = Ephemeral.closed_turn(two_turn_body())

      {:ok, finished} =
        Ephemeral.finished_turn(two_turn_body(), reply_blocks([text("Shipped it.")]))

      assert :labeled = Ephemeral.label(ExtractStubBackend, closed, request_id)

      assert Ephemeral.label(ExtractStubBackend, finished, request_id, "finished") in [
               :labeled,
               :memo_hit
             ]

      assert ["closed", "finished"] =
               Repo.all(
                 from l in LabeledRequest,
                   where: l.gateway_request_id == ^request_id,
                   order_by: l.boundary,
                   select: l.boundary
               )
    end
  end

  describe "observed branch work without retained content" do
    test "tool-calling branch tips get provisional labels without a later boundary" do
      on()
      session = seed_session()

      agent =
        Repo.insert!(%Agent{
          id: Ecto.UUID.generate(),
          session_id: session,
          kind: "main",
          agent_key: "main",
          first_seen_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now()
        })

      root = seed_request(session)
      seed_observed_boundary(root, agent.id)

      context = %{"name" => "ixway", "repository" => "forge.example/team/ixway"}
      provenance = %{"work_context" => %{"source" => "client_header", "context" => context}}

      for n <- 1..2 do
        request = seed_request(session, n)
        boundary = seed_observed_boundary(request, agent.id, root)

        input =
          body([
            user([text("the original task")]),
            assistant([text("Working on it.")]),
            user([text("branch #{n}: inspect the router")])
          ])

        response = Blocks.walk_response([tool_use("read-#{n}", "Read", %{"path" => "router.ex"})])

        assert %{observed: observed} =
                 Ephemeral.offer(input, main_verdict(),
                   completed?: true,
                   response_blocks: response,
                   capture_provenance: provenance
                 )

        assert observed.digest =~ "Partial observation"
        assert observed.digest =~ "branch #{n}"
        assert observed.digest =~ "Read pending"
        refute observed.digest =~ "the original task"
        assert :labeled = Ephemeral.label(ExtractStubBackend, observed, request, "observed")

        assert %LabeledTurn{provisional: true, turn_insight_id: insight_id} =
                 Repo.get_by!(LabeledTurn, turn_id: boundary)

        assert [%{"repository" => "forge.example/team/ixway", "source" => "reported"}] =
                 Repo.get!(TurnInsight, insight_id).work_context["contexts"]
      end

      assert Repo.aggregate(LabeledTurn, :count) == 2
      path = Insights.session_path(session)
      assert Enum.count(path.turns, & &1.provisional?) == 2
      assert {:ok, data} = SessionDigest.load_session(session)
      assert SessionDigest.build(data) =~ "observed so far; incomplete turn"
      # Truncation must not erase the provisional status of the middle.
      complete = data.turns |> Enum.find(& &1.provisional?) |> Map.put(:provisional?, false)
      observed = Map.put(complete, :provisional?, true)
      long_path = List.duplicate(complete, 30) ++ [observed] ++ List.duplicate(complete, 30)
      digest = SessionDigest.build(%{data | turns: long_path})
      assert digest =~ "1 turn label(s) describe observed work only"
      refute digest =~ "(observed so far; incomplete turn)"
      assert Repo.aggregate(Ixway.Observe.RawCapture, :count) == 0
    end

    test "a complete label upgrades a provisional label and a delayed observation cannot undo it" do
      on()
      session = seed_session()

      agent =
        Repo.insert!(%Agent{
          id: Ecto.UUID.generate(),
          session_id: session,
          kind: "main",
          agent_key: "main",
          first_seen_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now()
        })

      request = seed_request(session)
      turn = seed_observed_boundary(request, agent.id)
      input = body([user([text("inspect the router")])])
      response = Blocks.walk_response([tool_use("read", "Read", %{})])

      %{observed: observed} =
        Ephemeral.offer(input, main_verdict(), completed?: true, response_blocks: response)

      assert :labeled = Ephemeral.label(ExtractStubBackend, observed, request, "observed")
      assert %LabeledTurn{provisional: true} = Repo.get_by!(LabeledTurn, turn_id: turn)

      {:ok, finished} =
        Ephemeral.finished_turn(input, Blocks.walk_response([text("Inspected it.")]))

      assert :labeled = Ephemeral.label(ExtractStubBackend, finished, request, "finished")

      assert %LabeledTurn{provisional: false, turn_insight_id: final} =
               Repo.get_by!(LabeledTurn, turn_id: turn)

      assert :memo_hit = Ephemeral.label(ExtractStubBackend, observed, request, "observed")

      assert %LabeledTurn{provisional: false, turn_insight_id: ^final} =
               Repo.get_by!(LabeledTurn, turn_id: turn)
    end

    test "interrupted responses and disabled consent never offer observations" do
      input = body([user([text("inspect the router")])])
      response = Blocks.walk_response([tool_use("read", "Read", %{})])
      on()

      refute Map.has_key?(
               Ephemeral.offer(input, main_verdict(),
                 completed?: false,
                 response_blocks: response
               ) || %{},
               :observed
             )

      configure(backend: ExtractStubBackend, ephemeral: false)
      refute Ephemeral.offer(input, main_verdict(), completed?: true, response_blocks: response)
    end

    test "an already observed turn costs no second inference" do
      on()
      session = seed_session()

      agent =
        Repo.insert!(%Agent{
          id: Ecto.UUID.generate(),
          session_id: session,
          kind: "main",
          agent_key: "main",
          first_seen_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now()
        })

      request = seed_request(session)
      boundary = seed_observed_boundary(request, agent.id)
      response = Blocks.walk_response([tool_use("read", "Read", %{})])
      input = body([user([text("inspect the router")])])

      %{observed: observed} =
        offer =
        Ephemeral.offer(input, main_verdict(), completed?: true, response_blocks: response)

      assert :labeled = Ephemeral.label(ExtractStubBackend, observed, request, "observed")
      before = Repo.aggregate(TurnInsight, :count)

      # Change the snapshot so a memo hit could not hide an unnecessary call.
      offer = put_in(offer.observed.digest, observed.digest <> "\nMore tool work")
      assert {:ok, pid} = Ephemeral.dispatch(offer, request)
      monitor = Process.monitor(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, reason}
      assert reason in [:normal, :noproc]
      assert Repo.aggregate(TurnInsight, :count) == before
      assert Repo.get_by!(LabeledTurn, turn_id: boundary).provisional
    end

    test "an observation arriving before accretion is pinned once derivation completes" do
      on()
      session = seed_session()
      request = seed_request(session)
      input = body([user([text("inspect the router")])])
      response = Blocks.walk_response([tool_use("read", "Read", %{})])

      %{observed: observed} =
        Ephemeral.offer(input, main_verdict(), completed?: true, response_blocks: response)

      assert :labeled = Ephemeral.label(ExtractStubBackend, observed, request, "observed")
      assert Repo.aggregate(LabeledTurn, :count) == 0

      agent =
        Repo.insert!(%Agent{
          id: Ecto.UUID.generate(),
          session_id: session,
          kind: "main",
          agent_key: "main",
          first_seen_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now()
        })

      turn = seed_observed_boundary(request, agent.id)
      assert :ok = Ephemeral.anchor_turn(request)
      assert Repo.get_by!(LabeledTurn, turn_id: turn).provisional
    end

    test "the path explains that absent content cannot be backfilled" do
      session = TreeCorpus.seed_and_derive()
      on()
      turns = Insights.session_path(session).turns
      assert turns != []
      assert Enum.all?(turns, &(&1.reason =~ "content is unavailable for backfill"))
    end
  end

  defp seed_observed_boundary(request, agent, parent \\ nil) do
    boundary = Ecto.UUID.generate()

    Repo.insert!(%Message{
      id: boundary,
      agent_id: agent,
      identity: :crypto.strong_rand_bytes(32),
      role: "user",
      seq: if(parent, do: 1, else: 0),
      turn_boundary: true,
      turn_id: boundary,
      first_request_id: request,
      inserted_at: DateTime.utc_now()
    })

    Repo.update_all(from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request)),
      set: [
        derived_agent_id: Ecto.UUID.dump!(agent),
        accreted_at: DateTime.utc_now(),
        thread_parent_id: parent && Ecto.UUID.dump!(parent),
        serving_turn_id: Ecto.UUID.dump!(boundary),
        thread_len: if(parent, do: 2, else: 1),
        thread_tail_id: Ecto.UUID.dump!(boundary)
      ]
    )

    boundary
  end

  describe "the audit, under this tier" do
    test "a request-anchored label is neither superseded history nor a memo-health gap" do
      # The three must not read alike. A label the ephemeral tier anchored is
      # doing its job; a label nothing anchors is the permanent supersession
      # ADR-0035 reports as a class of its own; content that was stored and
      # expired is a gap. The first was never stored, so it is a note
      # (ADR-0282) — counted, and never what keeps the audit from passing.
      {:ok, turn} = Ephemeral.closed_turn(two_turn_body())
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, seed_request())

      assert [{:note, note}] = Extract.memo_findings(nil)
      assert note =~ "1 turn insight row(s) were labeled from bytes in memory"
    end

    test "a call labeled from memory is a note, at call grain too" do
      on()
      [call] = finished_call("toolu_memo", "mix test", "2 failures")
      assert :ok = Ephemeral.label_calls(ExtractStubBackend, [call], seed_request())

      assert [{:note, note}] = Extract.memo_findings(nil)
      assert note =~ "1 call insight row(s) were labeled from bytes in memory"
    end
  end

  defp two_turn_body do
    body([
      user([text("fix the flaky login test")]),
      assistant([text("Fixed the session plug.")]),
      user([text("now ship it")])
    ])
  end

  # The two fields `offer/2` reads, out of the five a real verdict carries.
  defp main_verdict, do: %{class: :main, in_thread?: true}

  describe "auxiliary requests without captures" do
    test "independent consent and completion gates exclude internal traffic" do
      body = body([user([text("classify this change")])])
      opts = auxiliary_opts(body)
      on()
      refute Ephemeral.offer(body, %{class: :utility, in_thread?: false}, opts)
      on(include_utility: true)
      assert Ephemeral.offer(body, %{class: :utility, in_thread?: false}, opts)

      refute Ephemeral.offer(
               body,
               %{class: :utility, in_thread?: false},
               Keyword.put(opts, :completed?, false)
             )

      refute Ephemeral.offer(body, %{class: :compaction, in_thread?: false}, opts)
      on(include_compaction: true)
      assert Ephemeral.offer(body, %{class: :compaction, in_thread?: false}, opts)
      on(include_utility: true, include_compaction: true)

      for class <- [:ixway_extraction, :ixway_classification, :ixway_ask, :ixway_routing] do
        refute Ephemeral.offer(body, %{class: class, in_thread?: false}, opts)
      end

      configure(backend: Ixway.ExtractStubBackend, include_utility: true, ephemeral: false)
      refute Ephemeral.offer(body, %{class: :utility, in_thread?: false}, opts)
    end

    test "a single request feeds its own session path and summary without content rows" do
      on(include_utility: true, session_tier: true)
      session = seed_session()
      id = seed_request(session)
      quiet = DateTime.add(DateTime.utc_now(), -2, :hour)

      Repo.insert!(%Agent{
        id: Ecto.UUID.generate(),
        session_id: session,
        agent_key: "utility-client",
        kind: "utility",
        first_seen_at: quiet,
        last_seen_at: quiet
      })

      Repo.query!(
        "UPDATE gateway_requests SET request_class='utility', in_thread=false WHERE id=$1",
        [Ecto.UUID.dump!(id)]
      )

      body = body([user([text("classify this change")])])
      turn = Ephemeral.offer(body, %{class: :utility, in_thread?: false}, auxiliary_opts(body))
      assert turn.digest =~ "safe to execute"
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, id)

      assert [%{agent_kind: "utility", requests: 1, labeled?: true}] =
               Insights.session_path(session).turns

      assert {:ok, loaded} = SessionDigest.load_session(session)
      assert loaded.shape.requests == 1
      assert loaded.shape.utility == 1

      assert :ok =
               Worker.perform(%Oban.Job{
                 args: Extract.automatic_args(%{"session_id" => session})
               })

      assert Insights.session_summary(Repo.get!(Session, session)).state == :labeled
      assert Repo.aggregate(Message, :count) == 0
      assert Repo.aggregate(LabeledTurn, :count) == 0
      assert Repo.aggregate("raw_captures", :count) == 0
      assert [%{activity: "fix", tokens: 100}] = Insights.purpose_spend()
    end

    test "utility labels describe their own request without shifting main-loop labels" do
      on(include_utility: true)
      session = seed_session()
      first = seed_request(session, 0)
      auxiliary = seed_request(session, 1)
      closer = seed_request(session, 2)

      Repo.query!(
        "UPDATE gateway_requests SET request_class='utility', in_thread=false WHERE id=$1",
        [Ecto.UUID.dump!(auxiliary)]
      )

      {:ok, closed} = Ephemeral.closed_turn(two_turn_body())
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, closed, closer)
      body = body([user([text("classify this change")])])
      turn = Ephemeral.offer(body, %{class: :utility, in_thread?: false}, auxiliary_opts(body))
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, auxiliary)

      assert [%{requests: 1, agent_kind: nil}, %{requests: 1, agent_kind: "utility"}] =
               Insights.session_path(session).turns

      assert first != auxiliary
    end

    test "dispatch rechecks auxiliary and ephemeral consent" do
      body = body([user([text("classify this change")])])

      for revoked <- [[include_utility: false], [include_utility: true, ephemeral: false]] do
        on(include_utility: true)
        turn = Ephemeral.offer(body, %{class: :utility, in_thread?: false}, auxiliary_opts(body))
        configure(Keyword.merge([backend: Ixway.ExtractStubBackend, ephemeral: true], revoked))
        assert {:ok, pid} = Ephemeral.dispatch(turn, seed_request())
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, reason}
        assert reason in [:normal, :noproc]
        assert Repo.aggregate(LabeledRequest, :count) == 0
      end
    end

    test "a label arriving before derivation still schedules its single-request session" do
      on(include_utility: true, session_tier: true)
      id = seed_request()
      body = body([user([text("classify this change")])])
      turn = Ephemeral.offer(body, %{class: :utility, in_thread?: false}, auxiliary_opts(body))
      assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, id)
      session = seed_session()

      Repo.query!("UPDATE gateway_requests SET derived_session_id=$1 WHERE id=$2", [
        Ecto.UUID.dump!(session),
        Ecto.UUID.dump!(id)
      ])

      assert :ok = Ephemeral.schedule_derived_session(id, session)
      assert_enqueued(worker: Ixway.Observe.Extract.Worker, args: %{"session_id" => session})
    end

    test "settlement builds the protected request and response digest before bytes disappear" do
      on(include_utility: true)
      context = %{"name" => "notes", "repository" => "forge.example/team/notes"}
      provenance = %{"work_context" => %{"source" => "client_header", "context" => context}}

      body =
        body([user([text("classify this change")])]) |> Map.put("system", "review command safety")

      envelope = %Envelope{
        session: %{provenance: provenance},
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: DateTime.utc_now(),
        requested_model: body["model"],
        resolved_model: body["model"],
        status: :ok,
        http_status: 200,
        stream: false,
        request_body: Jason.encode!(body),
        response_body:
          Jason.encode!(%{
            "content" => [text("safe to execute")],
            "usage" => %{"input_tokens" => 10, "output_tokens" => 3}
          })
      }

      settlement = Settlement.prepare(envelope)
      assert settlement.fields.request_class == "utility"
      refute settlement.fields.in_thread
      assert settlement.ephemeral_turn.digest =~ "review command safety"
      assert settlement.ephemeral_turn.digest =~ "safe to execute"

      assert WorkContext.resolve(settlement.ephemeral_turn.digest, nil) ==
               WorkContext.normalize(%{"contexts" => [Map.put(context, "source", "reported")]})

      assert is_nil(Settlement.prepare(%{envelope | interrupted: true}).ephemeral_turn)
    end
  end

  defp auxiliary_opts(body),
    do: [
      completed?: true,
      input_blocks: Blocks.walk(body),
      response_blocks: Blocks.walk_response([text("safe to execute")])
    ]

  # A ledger row is all the ephemeral anchor needs, and all a no-capture
  # deployment has: no capture, no blocks, no messages.
  defp seed_session do
    # Settled: anchored off `utc_now/0` rather than a calendar literal, because
    # the boundary it must clear is a rolling window (`settle_after_seconds`,
    # 30 minutes by default).
    quiet = DateTime.add(DateTime.utc_now(), -2, :hour)

    Repo.insert!(%Session{
      id: Ecto.UUID.generate(),
      asserted_key: "ephemeral-#{System.unique_integer([:positive])}",
      source: "client_header",
      started_at: quiet,
      last_seen_at: quiet
    }).id
  end

  # A no-capture session as the tier actually leaves it: the requests that
  # served turn 1 closed nothing and carry no anchor, and the request that
  # opened turn 2 closed turn 1 and carries its label.
  defp seed_ephemeral_session(serving_requests \\ 1) do
    session_id = seed_session()
    serving = for index <- 1..serving_requests, do: seed_request(session_id, index)
    {session_id, serving, seed_request(session_id, serving_requests + 1)}
  end

  defp seed_request(session_id \\ nil, at \\ 0) do
    id = Ecto.UUID.generate()
    seq = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        derived_session_id: session_id && Ecto.UUID.dump!(session_id),
        requested_at: DateTime.add(~U[2026-08-25 12:00:00.000000Z], at, :second),
        total_input_tokens: 100,
        request_class: "main",
        status: "ok",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "ephemeral-#{seq}"),
        chain_id: "ephemeral-test",
        chain_seq: seq,
        row_hash: :crypto.hash(:sha256, "ephemeral-row-#{seq}"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      }
    ])

    id
  end

  # The Codex wire shape: instructions as `developer` messages, user turns as
  # `input_text` content parts, all inside `input` (ADR-0025).
end
