defmodule Ixway.Observe.AccretionTest do
  @moduledoc """
  Message accretion over the real corpus.

  Every number here was measured from the fixture bytes and independently
  re-derived before being written down. Two of them corrected the design.

  **The thread is a tree.** Exchange 12 (a cancelled stream) and exchange 13
  (the identical turn, resent) both extend exchange 11, so no
  candidate-ordering policy could linearize them. That forces the accretion
  pool to be scoped to the *prefix parent's* thread rather than to the agent: a
  per-agent pool silently consumes rows from an abandoned branch, merging them.

  **Order independence has to be built, not inherited.** The prefix graph got
  it free because its candidate scan reads settlement-written columns.
  Accretion inherits its parent's *derived* thread, so deriving a child first
  would leave it nothing to inherit — measured on the earlier 2.1.220
  recording, that degenerated the subagent from 11 rows and 1 turn to 34 rows
  and 5. `accrete/1` ensures its parent recursively, and the reverse-order
  test is what proves it.
  """

  # The scheduling cases mutate Extract's application environment, which is
  # shared with every derivation in the VM. A :corpus group would serialize
  # only the other corpus writers, leaving unrelated readers exposed to these
  # temporary consent and backend settings.
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Accretion, Agent, Blocks, Classify, Derive, Message}
  alias Ixway.Observe.Blocks.{Sequence, Store}
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Pricing
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  describe "the corpus" do
    # ADR-0144. On the fast path a thread is its parent's plus the messages
    # the request minted, and recording that instead of copying the whole
    # thread each turn is what took ~140 rows a request off the load lane.
    test "a thread that extends its parent's is recorded, not copied" do
      ids = seed()
      derive_all(ids)

      extending =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.thread_parent_id),
            select: %{
              id: type(r.id, Ecto.UUID),
              parent: type(r.thread_parent_id, Ecto.UUID),
              len: r.thread_len
            }
        )

      assert extending != []

      for %{id: id, parent: parent, len: len} <- extending do
        assert Repo.aggregate(
                 from(rm in Ixway.Observe.RequestMessage,
                   where: rm.gateway_request_id == type(^id, :binary_id)
                 ),
                 :count
               ) == 0

        minted =
          Repo.all(
            from m in Message, where: m.first_request_id == ^id, order_by: m.seq, select: m.id
          )

        thread = id |> Accretion.thread_rows() |> Enum.map(& &1.id)
        assert thread == Enum.map(Accretion.thread_rows(parent), & &1.id) ++ minted
        assert length(thread) == len
      end
    end

    test "a request's serving turn is its thread's last boundary" do
      ids = seed()
      derive_all(ids)

      accreted =
        Repo.all(
          from r in "gateway_requests",
            where: r.thread_len > 0,
            select: {type(r.id, Ecto.UUID), type(r.serving_turn_id, Ecto.UUID)}
        )

      assert accreted != []

      for {id, serving} <- accreted do
        last_boundary =
          id |> Accretion.thread_rows() |> Enum.filter(& &1.turn_boundary) |> List.last()

        assert serving == (last_boundary && last_boundary.id)
      end
    end

    test "every accreted message belongs to exactly one turn" do
      ids = seed()
      derive_all(ids)

      unassigned = Repo.aggregate(from(m in Message, where: is_nil(m.turn_id)), :count)
      assert unassigned == 0
    end

    test "the same content on two branches mints two rows" do
      # Not a bug and not a duplicate: identity is deliberately non-unique,
      # because merging these would merge the branches they distinguish.
      ids = seed()
      derive_all(ids)

      duplicated =
        Repo.all(
          from m in Message,
            group_by: m.identity,
            having: count(m.id) > 1,
            select: count(m.id)
        )

      assert duplicated != [], "expected at least one identity to recur across branches"
    end

    test "out-of-thread requests do not accrete" do
      # Utility one-shots and probes are billed and appear in spend, but
      # threading them shows a per-Bash monitor's transcript-sized persona as
      # a fake conversation turn.
      ids = seed()
      derive_all(ids)

      accreted =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.accreted_at),
            select: r.request_class
        )

      assert Enum.uniq(accreted) |> Enum.sort() == ["main", "subagent"]
    end
  end

  describe "order independence" do
    test "deriving in reverse produces the same rows and turns" do
      # Without parent-first recursion this collapses: with no parent thread to
      # inherit, accretion degenerates into per-request counting and the
      # subagent reports 34 rows and 5 turns instead of 11 and 1. That is
      # exactly where an earlier "5 subagent turns" count came from.
      ids = seed()
      ids |> Map.keys() |> Enum.sort(:desc) |> Enum.each(&derive(ids[&1]))

      assert rows_for(:main) == 16
      assert rows_for(:subagent) == 11
      assert turns_for(:main) == 7
      assert turns_for(:subagent) == 1
    end
  end

  describe "message identity" do
    test "is pinned to one encoding" do
      # A hex-vs-binary join yields entirely different literals for the same
      # content, and a golden test written against one fails against the other
      # while both are "correct". Earlier reference literals were generated
      # by a third variant that did not strip thinking.
      hash_a = :crypto.hash(:sha256, "a")
      hash_b = :crypto.hash(:sha256, "b")

      identity = Accretion.message_identity("user", [hash_a, hash_b])

      assert Base.encode16(identity) ==
               "5E5DD77E78A15202C07716500F83513FC17AFFE7A18EA03B15BEE1CFC6C0F99E"

      refute identity == Accretion.message_identity("assistant", [hash_a, hash_b])
      refute identity == Accretion.message_identity("user", [hash_b, hash_a])
    end

    test "length-prefixing stops two block lists forging the same identity" do
      refute Accretion.message_identity("user", [<<1, 2>>, <<3>>]) ==
               Accretion.message_identity("user", [<<1>>, <<2, 3>>])
    end
  end

  describe "turn boundaries" do
    test "a user message with real content opens a turn" do
      assert Accretion.turn_boundary?("user", ["text"])
      assert Accretion.turn_boundary?("user", ["tool_result", "text"])
    end

    test "a tool_result-only user message does not" do
      refute Accretion.turn_boundary?("user", ["tool_result"])
      refute Accretion.turn_boundary?("user", ["tool_result", "tool_result"])
    end

    test "no other role opens a turn" do
      # Loosening this to "not assistant" makes the corpus's role:"system"
      # messages boundaries and moves the subagent from 1 turn to 3. A system
      # reminder injected mid-history is not a human starting something.
      refute Accretion.turn_boundary?("assistant", ["text"])
      refute Accretion.turn_boundary?("system", ["text"])
    end
  end

  describe "agent spans" do
    test "widen as an agent keeps working, rather than freezing at creation" do
      # `ensure_agent/1` returned the existing row untouched on every request
      # after the first, so both ends stayed at the first request's arrival and
      # every agent in every database reported a span of exactly zero. Nothing
      # read the column, which is the only reason it survived.
      ids = seed()
      derive_all(ids)

      for kind <- [:main, :subagent] do
        agent = Repo.one!(from a in Agent, where: a.kind == ^Atom.to_string(kind))

        {first, last} = request_window(agent.id)

        assert DateTime.compare(agent.last_seen_at, agent.first_seen_at) == :gt,
               "#{kind} reports a zero-length span across #{inspect({first, last})}"

        assert DateTime.compare(agent.first_seen_at, first) == :eq
        assert DateTime.compare(agent.last_seen_at, last) == :eq
      end
    end

    test "reach the end of the last request, not its arrival" do
      # A subagent that made one sixty-second call has a sixty-second span.
      # Stamping `requested_at` at both ends leaves every single-request agent
      # reporting zero — the same defect, surviving the obvious fix.
      ids = seed()
      derive_all(ids)

      agent = Repo.one!(from a in Agent, where: a.kind == "subagent")
      {_first, last_arrival} = arrival_window(agent.id)

      assert DateTime.compare(agent.last_seen_at, last_arrival) == :gt,
             "the span ends when the last request was sent, not when it finished"
    end

    test "re-deriving out of order cannot rewind a span" do
      ids = seed()
      derive_all(ids)

      before = Repo.one!(from a in Agent, where: a.kind == "main")

      # The earliest request again, last. `least`/`greatest` is what keeps this
      # from dragging the far end backwards.
      ids |> Map.keys() |> Enum.min() |> then(&derive(ids[&1]))

      after_ = Repo.one!(from a in Agent, where: a.kind == "main")

      assert DateTime.compare(after_.first_seen_at, before.first_seen_at) == :eq
      assert DateTime.compare(after_.last_seen_at, before.last_seen_at) == :eq
    end
  end

  describe "reset" do
    test "clears the session's thread and re-derivation rebuilds it" do
      # Accretion is deliberately not idempotent — `accrete/2` skips rows with
      # `accreted_at` set — so `reset/1` is the only path to a rebuild. It had
      # zero callers until `mix ixway.reingest --reset-accretion` wired it in;
      # this proves the clear-then-rebuild round trip converges.
      ids = seed()
      derive_all(ids)

      # This corpus has seven main turns. The subagent's tool results stay within one turn.
      assert rows_for(:main) == 16
      assert rows_for(:subagent) == 11
      assert turns_for(:main) == 7
      assert turns_for(:subagent) == 1

      sessions =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.derived_session_id),
            distinct: true,
            select: type(r.derived_session_id, Ecto.UUID)
        )

      Enum.each(sessions, fn session_id -> :ok = Accretion.reset(session_id) end)

      assert Repo.aggregate(Message, :count) == 0
      assert Repo.aggregate(Agent, :count) == 0

      assert Repo.aggregate(
               from(r in "gateway_requests", where: not is_nil(r.accreted_at)),
               :count
             ) == 0

      derive_all(ids)

      assert rows_for(:main) == 16
      assert rows_for(:subagent) == 11
      assert turns_for(:main) == 7
      assert turns_for(:subagent) == 1
    end
  end

  # The sandbox puts every test process on one connection, where the lock is
  # re-entrant, so contention is staged from a second connection outside it.
  # Session-level and transaction-level advisory locks share one key space,
  # so a hold there contends with the job's transaction-level try.
  describe "a contended session lock" do
    test "is waited out when its holder finishes quickly, instead of snoozed" do
      ids = seed()
      sessions = rebuildable_sessions(ids)
      holder = hold_session_locks(sessions)

      {:ok, _} =
        Task.start(fn ->
          Process.sleep(200)
          release(holder, sessions)
        end)

      started = System.monotonic_time(:millisecond)

      # Each derive matches `:ok`; a snooze would fail the match.
      derive_all(ids)

      assert System.monotonic_time(:millisecond) - started >= 150
      assert rows_for(:main) == 16
      assert rows_for(:subagent) == 11
    end

    test "still snoozes when its holder outlasts the wait" do
      ids = seed()
      sessions = rebuildable_sessions(ids)
      _holder = hold_session_locks(sessions)
      started = System.monotonic_time(:millisecond)

      # The first request that reaches accretion contends; stop there rather
      # than wait out the lock once per request.
      first_contended =
        ids
        |> Map.keys()
        |> Enum.sort()
        |> Enum.find_value(fn key ->
          case Derive.perform(%Oban.Job{args: %{"request_id" => ids[key]}}) do
            :ok -> nil
            other -> other
          end
        end)

      assert first_contended == {:snooze, 5}
      assert System.monotonic_time(:millisecond) - started >= 1_000
      assert Repo.aggregate(Message, :count) == 0
    end
  end

  # A job loads its request, then waits for the session lock. If the job it
  # waited on accreted that same request — a break root ensures its thread
  # reference inline — the snapshot's `accreted_at` is stale by the time the
  # lock is taken. Written again, the thread would collide with its own rows
  # on (gateway_request_id, position) and the job would fail into a retry.
  describe "a request accreted while its job waited for the lock" do
    test "is skipped, not written twice" do
      ids = seed()
      _sessions = rebuildable_sessions(ids)

      # The first request that accretes, snapshotted before the job that
      # beats it there: the snapshot is what the waiting job still holds.
      {id, stale} =
        ids
        |> Map.keys()
        |> Enum.sort()
        |> Enum.find_value(fn key ->
          stale = Accretion.load_for_accretion(ids[key], body: :none)
          fresh = Accretion.load_for_accretion(ids[key], body: :none)

          case Accretion.accrete_stored(fresh, Sequence.input_blocks(ids[key])) do
            {:ok, _rows} -> {ids[key], stale}
            _skipped -> nil
          end
        end)

      assert is_nil(stale.accreted_at)

      messages = Repo.aggregate(Message, :count)
      thread = Repo.aggregate("request_messages", :count)
      assert messages > 0

      assert Accretion.accrete_stored(stale, Sequence.input_blocks(id)) == :skip
      assert Repo.aggregate(Message, :count) == messages
      assert Repo.aggregate("request_messages", :count) == thread
    end
  end

  # Sessions are only known once identity is derived, and a transaction-level
  # lock taken inside the sandbox lasts until the test ends. So identity is
  # derived with every request marked accreted, which skips accretion and its
  # lock, and the mark is cleared for the derivation under test.
  defp rebuildable_sessions(ids) do
    Repo.update_all("gateway_requests", set: [accreted_at: DateTime.utc_now()])
    derive_all(ids)
    Repo.update_all("gateway_requests", set: [accreted_at: nil])

    Repo.all(
      from r in "gateway_requests",
        where: not is_nil(r.derived_session_id),
        distinct: true,
        select: type(r.derived_session_id, Ecto.UUID)
    )
  end

  # Same key as `Accretion`'s lock: its class and the session's hash.
  defp hold_session_locks(sessions) do
    {:ok, conn} =
      Repo.config() |> Keyword.drop([:pool, :pool_size, :url]) |> Postgrex.start_link()

    for session_id <- sessions do
      Postgrex.query!(conn, "SELECT pg_advisory_lock($1, $2)", [
        20_260_804,
        :erlang.phash2(session_id)
      ])
    end

    conn
  end

  defp release(conn, sessions) do
    for session_id <- sessions do
      Postgrex.query!(conn, "SELECT pg_advisory_unlock($1, $2)", [
        20_260_804,
        :erlang.phash2(session_id)
      ])
    end
  end

  describe "the accretion loader" do
    test "carries the span's far end" do
      # Derive and Accretion once held private twin loaders; `completed_at`
      # was added to Derive's and not this one, so a parent accreted via
      # `ensure_parent/1` fell back to arrival-stamping — the defect the
      # field exists to fix, surviving in the second copy. One shared loader
      # now, and this pins its shape.
      ids = seed()
      id = ids |> Map.keys() |> Enum.min() |> then(&ids[&1])

      loaded = Accretion.load_for_accretion(id)

      assert %DateTime{} = loaded.completed_at
      assert DateTime.compare(loaded.completed_at, loaded.requested_at) == :gt
      assert loaded.session_source == "client_header"
    end
  end

  # ADR-0039. Before this, a deployment with a configured backend, a warm
  # model and every environment variable set still labeled nothing until a
  # human ran `mix ixway.extract` — the only caller of the backfill.
  describe "labeling follows traffic" do
    setup do
      original = Application.get_env(:ixway, Ixway.Observe.Extract)

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Ixway.Observe.Extract, original),
          else: Application.delete_env(:ixway, Ixway.Observe.Extract)
      end)

      :ok
    end

    test "accreting a thread schedules a label for every turn it gave content to" do
      Application.put_env(:ixway, Ixway.Observe.Extract, backend: Ixway.ExtractStubBackend)

      ids = seed()
      derive_all(ids)

      scheduled = scheduled_turn_ids()

      # Every turn the corpus minted is scheduled, and only turns — a message
      # that precedes any boundary belongs to no turn and is nothing to label.
      assert scheduled != []

      assert Enum.all?(scheduled, fn turn_id ->
               Repo.exists?(from m in Message, where: m.id == type(^turn_id, :binary_id))
             end)

      assert MapSet.subset?(MapSet.new(scheduled), MapSet.new(Eligibility.eligible_turn_ids()))
    end

    test "one turn costs one job however many requests carried it" do
      Application.put_env(:ixway, Ixway.Observe.Extract, backend: Ixway.ExtractStubBackend)

      ids = seed()
      derive_all(ids)

      # The corpus replays each turn across many requests. Uniqueness plus
      # `replace` means the label is pushed out rather than bought again —
      # otherwise a busy turn mints one superseded row per request in it.
      per_turn =
        Repo.all(
          from j in "oban_jobs",
            where: j.queue == "extract" and fragment("? \\? 'turn_id'", j.args),
            group_by: fragment("? ->> 'turn_id'", j.args),
            select: count(j.id)
        )

      assert per_turn != []
      assert Enum.all?(per_turn, &(&1 == 1))
    end

    # ADR-0041: the same debounce one grain up, on ADR-0040's window.
    test "accreting also schedules the session's own label" do
      Application.put_env(:ixway, Ixway.Observe.Extract,
        backend: Ixway.ExtractStubBackend,
        session_tier: true
      )

      ids = seed()
      derive_all(ids)

      session_ids =
        Repo.all(
          from j in "oban_jobs",
            where: j.queue == "extract" and fragment("? \\? 'session_id'", j.args),
            select: fragment("? ->> 'session_id'", j.args)
        )

      # One job for the session, however many requests it took — and it names
      # the derived session those requests accreted into.
      assert [session_id] = Enum.uniq(session_ids)
      assert length(session_ids) == 1
      assert Repo.exists?(from a in Agent, where: a.session_id == type(^session_id, :binary_id))
    end

    # ADR-0070: the call tier gets both of its clocks from the same place.
    # Pinned to `sampled`, because the ranking pass is that policy's — under
    # the `all` default (ADR-0077) there is no ranking to take and accretion
    # deliberately schedules none.
    test "accreting also schedules the call tier's ranking pass" do
      Application.put_env(:ixway, Ixway.Observe.Extract,
        backend: Ixway.ExtractStubBackend,
        call_policy: "sampled"
      )

      ids = seed()
      derive_all(ids)

      ranking =
        Repo.all(
          from j in "oban_jobs",
            where: j.queue == "extract" and fragment("? \\? 'session_calls_id'", j.args),
            select: fragment("? ->> 'session_calls_id'", j.args)
        )

      # One pass per session, however many requests it took — the ranking is
      # read once, when the session settles.
      assert [session_id] = Enum.uniq(ranking)
      assert length(ranking) == 1
      assert Repo.exists?(from a in Agent, where: a.session_id == type(^session_id, :binary_id))
    end

    # The other half of ADR-0077: the default policy answers on the call's own
    # clock, so accretion schedules the calls themselves and no ranking pass.
    test "under the `all` policy accretion schedules calls and no ranking pass" do
      Application.put_env(:ixway, Ixway.Observe.Extract, backend: Ixway.ExtractStubBackend)

      ids = seed()
      derive_all(ids)

      ranking =
        Repo.aggregate(
          from(j in "oban_jobs",
            where: j.queue == "extract" and fragment("? \\? 'session_calls_id'", j.args)
          ),
          :count
        )

      calls =
        Repo.aggregate(
          from(j in "oban_jobs",
            where: j.queue == "extract" and fragment("? \\? 'tool_call_id'", j.args)
          ),
          :count
        )

      assert ranking == 0
      assert calls > 0
    end

    # The ranking pass is enabled by a configured backend, like turns — the
    # session tier's switch governs what the *summary* sends (ADR-0031).
    test "the ranking pass does not wait on the session tier's switch" do
      Application.put_env(:ixway, Ixway.Observe.Extract,
        backend: Ixway.ExtractStubBackend,
        session_tier: false,
        call_policy: "sampled"
      )

      ids = seed()
      derive_all(ids)

      assert Repo.aggregate(
               from(j in "oban_jobs",
                 where: j.queue == "extract" and fragment("? \\? 'session_calls_id'", j.args)
               ),
               :count
             ) == 1
    end

    test "the session tier's own switch gates its schedule, not the backend alone" do
      Application.put_env(:ixway, Ixway.Observe.Extract,
        backend: Ixway.ExtractStubBackend,
        session_tier: false
      )

      ids = seed()
      derive_all(ids)

      # Turns still schedule — the backend is configured — but the session
      # tier sends more than a turn digest and is its own consent decision.
      refute scheduled_turn_ids() == []

      assert Repo.aggregate(
               from(j in "oban_jobs",
                 where: j.queue == "extract" and fragment("? \\? 'session_id'", j.args)
               ),
               :count
             ) == 0
    end

    test "an unconfigured node schedules nothing" do
      Application.put_env(:ixway, Ixway.Observe.Extract, backend: nil)

      ids = seed()
      derive_all(ids)

      # A node that cannot label must not fill the queue with jobs that can
      # only snooze — the rule `mix ixway.extract` already follows.
      assert scheduled_turn_ids() == []
    end

    defp scheduled_turn_ids do
      Repo.all(
        from j in "oban_jobs",
          where: j.queue == "extract" and fragment("? \\? 'turn_id'", j.args),
          select: fragment("? ->> 'turn_id'", j.args)
      )
    end
  end

  describe "reset atomicity" do
    # Run statement by statement, a timeout deleting a large session's agents
    # left its messages gone but its agents and `accreted_at` in place, so
    # re-derivation skipped a thread that no longer existed. A failure part way
    # must now leave the session exactly as it was.
    test "is atomic: a failure part way leaves the thread untouched" do
      ids = seed()
      session_id = derived_session(ids)
      messages = Repo.aggregate(Message, :count)
      agents = Repo.aggregate(Agent, :count)
      assert messages > 0

      accreted = fn ->
        Repo.aggregate(
          from(r in "gateway_requests",
            where: r.derived_session_id == type(^session_id, Ecto.UUID),
            where: not is_nil(r.accreted_at)
          ),
          :count
        )
      end

      accreted_before = accreted.()
      assert accreted_before > 0

      Repo.query!("""
      CREATE FUNCTION ixway_test_refuse_delete() RETURNS trigger LANGUAGE plpgsql
      AS $$ BEGIN RAISE EXCEPTION 'refused'; END $$
      """)

      Repo.query!("""
      CREATE TRIGGER ixway_test_refuse_agent_delete BEFORE DELETE ON agents
      FOR EACH ROW EXECUTE FUNCTION ixway_test_refuse_delete()
      """)

      assert_raise Postgrex.Error, fn -> Accretion.reset(session_id) end

      assert Repo.aggregate(Message, :count) == messages
      assert Repo.aggregate(Agent, :count) == agents

      assert accreted.() == accreted_before
    end
  end

  describe "without a capture (ADR-0278)" do
    # A session whose key stores no bodies still has every block identity,
    # role and message count, and the tool metadata settlement keeps beside
    # them. That is all the thread needs, so capture off must build the same
    # thread, turns and tool calls that a capture builds.
    test "builds the thread and tool calls a capture builds" do
      ids = seed()
      session_id = derived_session(ids)
      tags = tool_tags()
      assert tags != [], "the corpus must carry tool calls, or this proves nothing"

      # The reference: blocks with no call metadata, as stored before
      # ADR-0278, so the capture answers every tool half.
      untag()
      :ok = Accretion.reset(session_id)
      derive_all(ids)
      with_capture = thread_snapshot()
      assert with_capture.tool_calls != []
      # The operation digests are part of what must match, or capture off
      # silently disables every analysis keyed on them.
      assert Enum.any?(with_capture.tool_calls, &is_binary(elem(&1, 8)))
      # So is a call's invocation (ADR-0289): the corpus's Agent calls name a
      # subagent type, and capture off must still know it.
      assert Enum.any?(with_capture.tool_calls, &(elem(&1, 10) == "agent_type"))

      # Now the other way round: no capture, metadata present.
      :ok = Accretion.reset(session_id)
      Repo.delete_all("raw_captures")
      retag(tags)
      derive_all(ids)

      assert thread_snapshot() == with_capture
    end

    test "with no call metadata either, mints the thread and loses only the calls" do
      ids = seed()
      session_id = derived_session(ids)
      untag()
      :ok = Accretion.reset(session_id)
      Repo.delete_all("raw_captures")

      derive_all(ids)

      snapshot = thread_snapshot()
      assert snapshot.messages != []
      assert snapshot.tool_calls == []

      # Marked, so the session is not re-walked forever.
      assert Repo.aggregate(
               from(r in "gateway_requests", where: r.in_thread and is_nil(r.accreted_at)),
               :count
             ) == 0
    end
  end

  defp derived_session(ids) do
    derive_all(ids)
    Repo.one!(from a in Agent, select: type(a.session_id, Ecto.UUID), limit: 1)
  end

  defp tool_tags do
    Repo.all(
      from c in "content_blocks",
        where: not is_nil(c.tool_call_id),
        select:
          {c.hash, c.tool_call_id, c.tool_is_error, c.tool_prompt_sha256s, c.tool_input_sha256,
           c.tool_result_sha256, c.invoked_kind, c.invoked_name}
    )
  end

  defp untag do
    Repo.update_all("content_blocks",
      set: [
        tool_call_id: nil,
        tool_is_error: nil,
        tool_prompt_sha256s: nil,
        tool_input_sha256: nil,
        tool_result_sha256: nil,
        invoked_kind: nil,
        invoked_name: nil
      ]
    )
  end

  defp retag(tags) do
    for {hash, call_id, is_error, shas, input_sha, result_sha, invoked_kind, invoked_name} <- tags do
      Repo.update_all(from(c in "content_blocks", where: c.hash == ^hash),
        set: [
          tool_call_id: call_id,
          tool_is_error: is_error,
          tool_prompt_sha256s: shas,
          tool_input_sha256: input_sha,
          tool_result_sha256: result_sha,
          invoked_kind: invoked_kind,
          invoked_name: invoked_name
        ]
      )
    end
  end

  # Rebuild-stable: generated ids are mapped to what they identify.
  defp thread_snapshot do
    messages =
      Repo.all(
        from m in Message,
          join: a in Agent,
          on: a.id == m.agent_id,
          select: {a.kind, a.agent_key, m.seq, m.role, m.identity, m.turn_boundary, m.provenance}
      )
      |> Enum.sort()

    tool_calls =
      Repo.all(
        from t in Ixway.Observe.ToolCall,
          join: a in Agent,
          on: a.id == t.agent_id,
          left_join: u in Message,
          on: u.id == t.use_message_id,
          left_join: r in Message,
          on: r.id == t.result_message_id,
          select:
            {a.kind, t.tool_use_id, t.tool_name, t.is_error, u.seq, r.seq, t.prompt_sha256s,
             not is_nil(t.spawned_agent_id), t.input_sha256, t.result_sha256, t.invoked_kind,
             t.invoked_name}
      )
      |> Enum.sort()

    %{messages: messages, tool_calls: tool_calls}
  end

  describe "an unreadable body" do
    # The defect this guards: `load_for_accretion/1` LEFT JOINs the capture,
    # so an absent one decodes to `%{}` and looks exactly like a request with
    # no messages. Accretion used to write an empty thread and mark the
    # request accreted anyway — and `accretable?/1` requires a nil
    # `accreted_at`, so it could never be retried. On an early deployment
    # that silently stranded 4,492 requests with an agent, an `accreted_at`,
    # and no thread at all.
    setup do
      ids = seed()
      derive_all(ids)

      session_id = Repo.one!(from a in Agent, select: type(a.session_id, Ecto.UUID), limit: 1)
      # Back to pre-accretion, the state a re-derive starts from.
      :ok = Accretion.reset(session_id)

      # An in-thread request, or `accretable?/1` refuses it for an unrelated
      # reason and the test proves nothing.
      id =
        Repo.one!(
          from r in "gateway_requests",
            where: r.in_thread and not r.interrupted and is_nil(r.accreted_at),
            order_by: r.requested_at,
            limit: 1,
            select: type(r.id, Ecto.UUID)
        )

      %{id: id}
    end

    test "is skipped rather than marked accreted with an empty thread", %{id: id} do
      # The shape of a capture that has not landed — or of a deployment that
      # never captures, which is the default.
      Repo.delete_all(
        from c in "raw_captures", where: c.gateway_request_id == type(^id, :binary_id)
      )

      request = Accretion.load_for_accretion(id)
      assert is_nil(request.raw_body)
      assert is_nil(request.accreted_at)

      assert :skip = Accretion.accrete(request, request.body)

      # Not marked, so the next pass picks it up for free — and it wrote no
      # thread, which is what it would otherwise have claimed to derive.
      assert Repo.one!(
               from r in "gateway_requests",
                 where: r.id == type(^id, :binary_id),
                 select: is_nil(r.accreted_at)
             )

      assert Repo.aggregate(
               from(rm in Ixway.Observe.RequestMessage,
                 where: rm.gateway_request_id == type(^id, :binary_id)
               ),
               :count
             ) == 0
    end

    test "a readable body is accreted as before", %{id: id} do
      request = Accretion.load_for_accretion(id)
      refute is_nil(request.raw_body)

      assert {:ok, count} = Accretion.accrete(request, request.body)
      assert count > 0

      refute Repo.one!(
               from r in "gateway_requests",
                 where: r.id == type(^id, :binary_id),
                 select: is_nil(r.accreted_at)
             )

      # A root mints every message it carries, so its thread is recorded
      # by length rather than copied into rows (ADR-0144).
      assert Repo.one!(
               from r in "gateway_requests",
                 where: r.id == type(^id, :binary_id),
                 select: r.thread_len
             ) > 0
    end
  end

  defp request_window(agent_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: type(r.derived_agent_id, Ecto.UUID) == ^agent_id,
        select: {
          type(min(r.requested_at), :utc_datetime_usec),
          type(max(coalesce(r.completed_at, r.requested_at)), :utc_datetime_usec)
        }
    )
  end

  defp arrival_window(agent_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: type(r.derived_agent_id, Ecto.UUID) == ^agent_id,
        select: {
          type(min(r.requested_at), :utc_datetime_usec),
          type(max(r.requested_at), :utc_datetime_usec)
        }
    )
  end

  defp derive_all(ids), do: ids |> Map.keys() |> Enum.sort() |> Enum.each(&derive(ids[&1]))
  defp derive(id), do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})

  defp agent_id(kind) do
    Repo.one!(from a in Agent, where: a.kind == ^Atom.to_string(kind), select: a.id)
  end

  defp rows_for(kind) do
    id = agent_id(kind)
    Repo.aggregate(from(m in Message, where: m.agent_id == ^id), :count)
  end

  defp turns_for(kind) do
    id = agent_id(kind)
    Repo.aggregate(from(m in Message, where: m.agent_id == ^id and m.turn_boundary), :count)
  end

  defp seed do
    {:ok, key, _token} = Keys.create_key(%{name: "accr-#{System.unique_integer([:positive])}"})

    for exchange <- SessionFixture.load(@session), into: %{} do
      # Counted, as settlement walks it: the message count is what tells
      # accretion the stored blocks cover the whole request (ADR-0146).
      {blocks, message_count} = Blocks.walk_counted(exchange.request)
      id = Ecto.UUID.generate()
      usage = exchange.meta["usage"]

      verdict =
        Classify.classify(exchange.request, %{
          agent_id: exchange.meta["agent_id"],
          path: exchange.meta["path"]
        })

      row =
        Map.merge(Store.request_fields(blocks), %{
          id: Ecto.UUID.dump!(id),
          virtual_key_id: Ecto.UUID.dump!(key.id),
          session_id: "accretion-corpus",
          session_source: "client_header",
          agent_id: exchange.meta["agent_id"],
          resolved_model: exchange.meta["resolved_model"],
          status: exchange.meta["status"],
          requested_at: DateTime.add(~U[2026-08-03 20:00:00.000000Z], exchange.seq, :second),
          # A request occupies time. Without these the whole corpus is a row of
          # instants, and anything that draws a duration draws nothing.
          first_byte_at:
            DateTime.add(
              ~U[2026-08-03 20:00:00.000000Z],
              exchange.seq * 1000 + 400,
              :millisecond
            ),
          completed_at:
            DateTime.add(
              ~U[2026-08-03 20:00:00.000000Z],
              exchange.seq * 1000 + 400 + rem(exchange.seq * 137, 900),
              :millisecond
            ),
          total_input_tokens: Pricing.total_input(usage),
          usage: usage,
          request_class: Atom.to_string(verdict.class),
          request_subclass: verdict.subclass && Atom.to_string(verdict.subclass),
          class_method: Atom.to_string(verdict.method),
          class_confidence: Atom.to_string(verdict.confidence),
          in_thread: verdict.in_thread?,
          unpriced: true,
          interrupted: false,
          policy_source: "test",
          idempotency_key: :crypto.hash(:sha256, "accr-#{exchange.seq}"),
          chain_id: "accr-test",
          chain_seq: exchange.seq,
          row_hash: :crypto.hash(:sha256, "accr-row-#{exchange.seq}"),
          hash_version: 1,
          inserted_at: DateTime.utc_now()
        })

      Repo.insert_all("gateway_requests", [row])
      Store.put(id, blocks, false, :input, message_count: message_count)

      # Accretion reads the body from the capture, so the fixture needs one.
      Repo.insert_all("raw_captures", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: Ecto.UUID.dump!(id),
          method: "POST",
          path: exchange.meta["path"] || "/v1/messages",
          request_body: Jason.encode!(exchange.request),
          chunk_timings: [],
          inserted_at: DateTime.utc_now()
        }
      ])

      {exchange.seq, id}
    end
  end
end
