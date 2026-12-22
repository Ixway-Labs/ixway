defmodule Ixway.Observe.ExtractTest do
  @moduledoc """
  The extraction context: operator-config resolution, the probe
  gate, and the backfill enqueue.

  Resolution is deliberately quiet: extraction that is misconfigured or
  unconfigured resolves `:off` — never a crash, never a guess (ADR-0030's
  "silently off" posture). The probe is the local-first gate: any HTTP
  answer means the engine is there (a 404 from a base path is still an
  engine), only a transport error means it is not.

  Async false: config is application env, the suite's one global.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.Backend.{Anthropic, OpenAI, Self}
  alias Ixway.Observe.Extract.{CallSelection, Eligibility, Worker}
  alias Ixway.Observe.{Sessions, ToolCall}
  alias Ixway.TreeCorpus

  # The corpus's smallest Bash call: outside the top three by attributed
  # tokens, so it crosses only when something per-call makes it cross.
  @small_bash "toolu_019cL7iDS9XiwSDHKU6vPUME"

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

  describe "configured_backend/0" do
    test "unconfigured is off — the default posture" do
      Application.delete_env(:ixway, Extract)

      assert Extract.configured_backend() == :off
    end

    test ":off is off, explicitly" do
      configure(backend: :off)

      assert Extract.configured_backend() == :off
    end

    test "an HTTP backend without a model is silently off, never a crash" do
      configure(backend: :openai, base_url: "http://localhost:11434/v1")

      assert Extract.configured_backend() == :off
    end

    test "openai and anthropic resolve to their clients when a model is set" do
      configure(backend: :openai, base_url: "http://x/v1", model: "qwen3:4b")
      assert Extract.configured_backend() == {:ok, OpenAI}

      configure(backend: :anthropic, base_url: "http://x", model: "m")
      assert Extract.configured_backend() == {:ok, Anthropic}
    end

    test "self needs an active role key and a model, with plaintext-key compatibility" do
      # Earlier sandbox fixtures can leave a role in node-local authority after
      # their database rows roll back. Rebuild from this test's database view;
      # deleting the compatibility mirror cannot revoke snapshot authority.
      :ok = Keys.warm_cache()
      assert Keys.key_for_role("extraction") == :error
      configure(backend: :self, model: "qwen3:4b")
      assert Extract.configured_backend() == :off

      {:ok, role_key, _discarded_token} =
        Keys.create_key(%{
          name: "self-role-#{System.unique_integer([:positive])}",
          role: "extraction"
        })

      assert Extract.configured_backend() == {:ok, Self}
      assert {:ok, _revoked} = Keys.revoke_key(role_key.name)

      configure(backend: :self, model: "qwen3:4b", gateway_key: "ixk_x")
      assert Extract.configured_backend() == {:ok, Self}
    end

    test "a module is taken as the backend itself — the test seam" do
      configure(backend: Ixway.ExtractStubBackend)

      assert Extract.configured_backend() == {:ok, Ixway.ExtractStubBackend}
    end
  end

  describe "probe/0" do
    test "any HTTP answer gates open — a 404 from a base path is still an engine" do
      Req.Test.stub(ExtractProbeStub, fn conn ->
        Plug.Conn.send_resp(conn, 404, "not found")
      end)

      configure(
        backend: :openai,
        base_url: "http://probe.test/v1",
        model: "m",
        req_options: [plug: {Req.Test, ExtractProbeStub}]
      )

      assert Extract.probe() == :ok
    end

    test "a transport error gates closed — the engine is not there" do
      Req.Test.stub(ExtractProbeStub, fn conn ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      configure(
        backend: :openai,
        base_url: "http://probe.test/v1",
        model: "m",
        req_options: [plug: {Req.Test, ExtractProbeStub}]
      )

      assert {:error, %Req.TransportError{reason: :econnrefused}} = Extract.probe()
    end

    test "self and module backends need no probe — the endpoint is this node" do
      configure(backend: :self, model: "m", gateway_key: "ixk_x")
      assert Extract.probe() == :ok

      configure(backend: Ixway.ExtractStubBackend)
      assert Extract.probe() == :ok
    end
  end

  describe "backfill/1" do
    test "enqueues one job per eligible turn and returns the count" do
      TreeCorpus.seed_and_derive()

      assert Extract.backfill() == 8

      for turn_id <- Eligibility.eligible_turn_ids() do
        assert_enqueued(worker: Worker, args: %{"turn_id" => turn_id})
      end
    end

    test "respects a limit, deterministically" do
      TreeCorpus.seed_and_derive()

      assert Extract.backfill(2) == 2
      assert Extract.backfill(2) == 2

      jobs = all_enqueued(worker: Worker)
      assert jobs |> Enum.map(& &1.args) |> Enum.uniq() |> length() == 2
    end

    test "an empty plane enqueues nothing" do
      assert Extract.backfill() == 0
      assert all_enqueued(worker: Worker) == []
    end

    # An Oban job binds 9 parameters, so one unchunked `insert_all` fails
    # outright past 65,535 / 9 ≈ 7,200 jobs. That put a ceiling on *coverage*
    # rather than on the queue: raising the call tier's sampling knob to label
    # every call selected 10,702 of them, asked Postgres for 96,318
    # parameters, and crashed having enqueued nothing at all.
    test "enqueue_all/1 chunks, so a backfill past Postgres' bind-parameter limit still enqueues" do
      args = for _ <- 1..8_000, do: %{"turn_id" => Ecto.UUID.generate()}

      assert Extract.enqueue_all(args) == 8_000

      assert Repo.aggregate(from(j in Oban.Job, where: j.worker == ^inspect(Worker)), :count) ==
               8_000
    end
  end

  describe "loop_findings/1 (the loop rule, live)" do
    test "a clean plane has no findings" do
      TreeCorpus.seed_and_derive()

      assert Extract.loop_findings(nil) == []
    end

    test "an in-thread extraction request is a defect finding" do
      TreeCorpus.seed_and_derive()

      # Force the state both structural layers prevent: flagged traffic that
      # accreted anyway. The audit exists for exactly this — a future change
      # quietly breaking a layer the suite proves in isolation.
      Repo.update_all("gateway_requests", set: [request_class: "ixway_extraction"])

      findings = Extract.loop_findings(nil)
      assert findings != []
      assert Enum.any?(findings, &(&1 =~ "in_thread"))
      assert Enum.any?(findings, &(&1 =~ "accreted"))
    end
  end

  # ADR-0039. The gap this closes was found by a user noticing a session with
  # no purpose on it, not by the audit — every invariant the audit checks is
  # about labels that exist, and there is none for "eligible turn nobody ever
  # offered to a model".
  describe "schedule_turns/1 (labeling follows traffic)" do
    setup do
      Application.put_env(:ixway, Extract,
        backend: Ixway.ExtractStubBackend,
        turn_idle_ms: 60_000
      )

      :ok
    end

    test "schedules the label an idle window out, not immediately" do
      turn_id = Ecto.UUID.generate()

      assert Extract.schedule_turns([turn_id]) == 1

      job =
        Repo.one!(
          from j in "oban_jobs",
            where: fragment("? ->> 'turn_id' = ?", j.args, ^turn_id),
            select: %{state: j.state, scheduled_at: j.scheduled_at}
        )

      assert job.state == "scheduled"
      # A turn is not finished when its boundary is minted: labeling now would
      # describe one user message and buy a fresh label for every request
      # after it.
      assert DateTime.compare(
               DateTime.from_naive!(job.scheduled_at, "Etc/UTC"),
               DateTime.add(DateTime.utc_now(), 30, :second)
             ) == :gt
    end

    test "reschedules rather than duplicating when the turn takes more content" do
      turn_id = Ecto.UUID.generate()

      assert Extract.schedule_turns([turn_id]) == 1
      first = scheduled_at(turn_id)

      # The next request in the same turn — its assistant reply, a tool
      # result — pushes the label out rather than buying a second one.
      #
      # Widen the idle window before the second call so the push-out is
      # *observable*: with one window both calls land in the same second and
      # `[:gt, :eq]` would pass whether or not the timer moved. It did not
      # move for the life of this tier — `:replace` was being passed to
      # `Oban.insert!/2`, which ignores it, instead of to `Worker.new/2` —
      # and this assertion is what holds that fix in place.
      config = Application.get_env(:ixway, Ixway.Observe.Extract)
      Application.put_env(:ixway, Ixway.Observe.Extract, config ++ [turn_idle_ms: 600_000])
      on_exit(fn -> Application.put_env(:ixway, Ixway.Observe.Extract, config) end)

      assert Extract.schedule_turns([turn_id]) == 1

      assert count_jobs(turn_id) == 1
      assert NaiveDateTime.compare(scheduled_at(turn_id), first) == :gt
    end

    test "counts a turn once however many messages it took" do
      turn_id = Ecto.UUID.generate()

      assert Extract.schedule_turns([turn_id, turn_id, turn_id]) == 1
      assert count_jobs(turn_id) == 1
    end

    test "enqueues nothing when extraction is unconfigured" do
      Application.put_env(:ixway, Extract, backend: nil)
      turn_id = Ecto.UUID.generate()

      # The rule `mix ixway.extract` already follows: a node that cannot label
      # must not fill the queue with jobs that can only snooze.
      assert Extract.schedule_turns([turn_id]) == 0
      assert count_jobs(turn_id) == 0
    end

    test "does nothing for a request that added no turns" do
      assert Extract.schedule_turns([]) == 0
    end

    # ADR-0041, the same debounce one grain up. A session becoming labelable
    # is caused by the *absence* of requests, which fires no event of its own.
    test "schedules the session past its settle boundary, not onto it" do
      Application.put_env(:ixway, Extract,
        backend: Ixway.ExtractStubBackend,
        session_tier: true
      )

      session_id = Ecto.UUID.generate()
      assert Extract.schedule_session(session_id) == 1

      scheduled =
        Repo.one!(
          from j in "oban_jobs",
            where: fragment("? ->> 'session_id' = ?", j.args, ^session_id),
            select: j.scheduled_at
        )

      # `Sessions.settled?/2` is a strict `>`, and the worker *drops* a job
      # for an unsettled session rather than retrying — so landing exactly on
      # the boundary loses the label permanently, there being no next run.
      elapsed = NaiveDateTime.diff(scheduled, NaiveDateTime.utc_now())
      assert elapsed > Sessions.settle_after_seconds()
    end

    test "reschedules rather than duplicating while the conversation continues" do
      Application.put_env(:ixway, Extract,
        backend: Ixway.ExtractStubBackend,
        session_tier: true
      )

      session_id = Ecto.UUID.generate()

      assert Extract.schedule_session(session_id) == 1
      assert Extract.schedule_session(session_id) == 1

      assert Repo.aggregate(
               from(j in "oban_jobs",
                 where: fragment("? ->> 'session_id' = ?", j.args, ^session_id)
               ),
               :count
             ) == 1
    end

    # The session tier's own opt-in, not one a configured backend implies:
    # it sends turn summaries and the session's opening line, which ADR-0031
    # holds is a second consent decision.
    test "schedules nothing when the session tier is off, backend or not" do
      Application.put_env(:ixway, Extract,
        backend: Ixway.ExtractStubBackend,
        session_tier: false
      )

      session_id = Ecto.UUID.generate()
      assert Extract.schedule_session(session_id) == 0

      Application.put_env(:ixway, Extract, backend: nil, session_tier: true)
      assert Extract.schedule_session(Ecto.UUID.generate()) == 0
    end

    test "schedules nothing for a request with no derived session" do
      assert Extract.schedule_session(nil) == 0
    end

    defp count_jobs(turn_id) do
      Repo.aggregate(
        from(j in "oban_jobs", where: fragment("? ->> 'turn_id' = ?", j.args, ^turn_id)),
        :count
      )
    end

    defp scheduled_at(turn_id) do
      Repo.one!(
        from j in "oban_jobs",
          where: fragment("? ->> 'turn_id' = ?", j.args, ^turn_id),
          select: j.scheduled_at
      )
    end
  end

  # ADR-0070. The call tier was the one tier ADR-0039 left backfill-driven,
  # and the reason it gave — a per-session ranking that is not knowable while
  # the session produces calls — is true of exactly one of its three
  # criteria. The other two settle with the call.
  describe "the call tier follows traffic (ADR-0070)" do
    setup do
      TreeCorpus.seed_and_derive(store_content: true)

      # ADR-0070's two-clock split is the `sampled` policy's, and `sampled` is
      # no longer the default (ADR-0077). These assert the split, so they ask
      # for it.
      Application.put_env(:ixway, Extract,
        backend: Ixway.ExtractStubBackend,
        call_policy: "sampled"
      )

      :ok
    end

    defp result_message_ids do
      Repo.all(
        from t in ToolCall,
          where: not is_nil(t.result_message_id),
          select: type(t.result_message_id, Ecto.UUID)
      )
    end

    defp call_jobs do
      Repo.all(
        from j in "oban_jobs",
          where: fragment("? \\? 'tool_call_id'", j.args),
          select: fragment("? ->> 'tool_call_id'", j.args)
      )
    end

    # The ranking is the criterion that cannot be answered here, so a corpus
    # whose only crossings are top-N schedules nothing at call-settle time.
    test "a call that only ranks is left for the session's settle pass" do
      assert Extract.schedule_calls(result_message_ids()) == 0
      assert call_jobs() == []
    end

    test "an errored call is scheduled the moment its result lands" do
      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      assert Extract.schedule_calls(result_message_ids()) == 1

      assert call_jobs() == [errored_call_id()]
    end

    test "an operator-listed tool is scheduled the same way" do
      Application.put_env(:ixway, Extract,
        backend: Ixway.ExtractStubBackend,
        call_tools: ["Agent"],
        call_policy: "sampled"
      )

      assert Extract.schedule_calls(result_message_ids()) == 1
    end

    # Not a debounce: a turn is still gathering content when its boundary is
    # minted, and a call with both halves is finished.
    test "a settled call is enqueued now, not an idle window out" do
      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      Extract.schedule_calls(result_message_ids())

      assert Repo.one!(
               from j in "oban_jobs",
                 where: fragment("? \\? 'tool_call_id'", j.args),
                 select: j.state
             ) == "available"
    end

    test "only calls completed by *these* messages are considered" do
      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      # The errored call's result arrived on an earlier accretion; this one
      # carried nothing of it.
      assert Extract.schedule_calls([Ecto.UUID.generate()]) == 0
      assert Extract.schedule_calls([]) == 0
    end

    test "enqueues nothing when extraction is unconfigured" do
      Application.put_env(:ixway, Extract, backend: nil)

      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      assert Extract.schedule_calls(result_message_ids()) == 0
    end

    # The ranking pass rides the session's settle window, like the summary —
    # and unlike the summary, it is gated on the backend alone.
    test "the ranking pass is scheduled past the settle boundary" do
      session_id = Ecto.UUID.generate()

      assert Extract.schedule_session_calls(session_id) == 1

      scheduled =
        Repo.one!(
          from j in "oban_jobs",
            where: fragment("? ->> 'session_calls_id' = ?", j.args, ^session_id),
            select: j.scheduled_at
        )

      assert NaiveDateTime.diff(scheduled, NaiveDateTime.utc_now()) >
               Sessions.settle_after_seconds()
    end

    # The tiers carry different consent (ADR-0031): folding this into the
    # summary's job would have made every call label wait on a switch that
    # governs sending turn summaries somewhere.
    test "the ranking pass does not inherit the session tier's opt-in" do
      Application.put_env(:ixway, Extract,
        backend: Ixway.ExtractStubBackend,
        session_tier: false,
        call_policy: "sampled"
      )

      assert Extract.schedule_session_calls(Ecto.UUID.generate()) == 1

      Application.put_env(:ixway, Extract,
        backend: nil,
        session_tier: true,
        call_policy: "sampled"
      )

      assert Extract.schedule_session_calls(Ecto.UUID.generate()) == 0
    end

    test "reschedules rather than duplicating while the conversation continues" do
      session_id = Ecto.UUID.generate()

      assert Extract.schedule_session_calls(session_id) == 1
      assert Extract.schedule_session_calls(session_id) == 1

      assert Repo.aggregate(
               from(j in "oban_jobs",
                 where: fragment("? ->> 'session_calls_id' = ?", j.args, ^session_id)
               ),
               :count
             ) == 1
    end

    test "schedules no ranking pass for a request with no derived session" do
      assert Extract.schedule_session_calls(nil) == 0
    end

    defp errored_call_id do
      Repo.one!(
        from t in ToolCall,
          where: t.tool_use_id == ^@small_bash,
          select: type(t.id, Ecto.UUID)
      )
    end
  end

  describe "memo_findings/1 (memo health)" do
    setup do
      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)
      :ok
    end

    defp label_all_turns do
      for turn_id <- Eligibility.eligible_turn_ids(),
          do:
            :ok =
              Worker.perform(%Oban.Job{
                args: Extract.automatic_args(%{"turn_id" => turn_id})
              })
    end

    test "a freshly labeled plane is healthy" do
      TreeCorpus.seed_and_derive(store_content: true)
      label_all_turns()

      assert Extract.memo_findings(nil) == []
    end

    test "a superseded label is reported stale, not failed" do
      TreeCorpus.seed_and_derive(store_content: true)
      [turn_id | _rest] = Enum.sort(Eligibility.eligible_turn_ids())

      :ok =
        Worker.perform(%Oban.Job{
          args: Extract.automatic_args(%{"turn_id" => turn_id})
        })

      # Move the digest at the source and re-label: the old row stays behind,
      # queryable, but the turn's anchor moved to the fresh label — a turn has
      # one current label (ADR-0033), so the superseded row now anchors
      # nothing.
      block_hash =
        Repo.one!(
          from mb in Ixway.Observe.MessageBlock,
            where: mb.message_id == ^turn_id,
            order_by: mb.position,
            limit: 1,
            select: mb.block_hash
        )

      Repo.update_all(
        from(c in Ixway.Observe.ContentBlock, where: c.hash == ^block_hash),
        set: [content: Jason.encode!(%{"type" => "text", "text" => "edited at the source"})]
      )

      :ok =
        Worker.perform(%Oban.Job{
          args: Extract.automatic_args(%{"turn_id" => turn_id})
        })

      findings = Extract.memo_findings(nil)

      # Reported, and reported as a state rather than a failure: the row is
      # still there and still queryable. The content it described is gone, so
      # nothing will ever anchor it again — permanent supersession, which
      # ADR-0035 makes a counted **note** rather than a flag. Reporting a
      # permanent state as a flag is what trained everyone to ignore it.
      assert [{:note, note}] = findings
      assert note =~ "1 turn insight row(s) describe content no live turn or call carries"
      assert note =~ "superseded"
      assert note =~ "retention"
    end

    test "an unattached row is pending re-attachment, named as such" do
      TreeCorpus.seed_and_derive(store_content: true)
      label_all_turns()

      # Drop *every* anchor of one label, the way reingest's cascade does,
      # leaving the label itself. All of them: the corpus's byte-identical
      # branch pair gives one label two anchors, so deleting an arbitrary
      # single anchor leaves that label still attached and finds nothing.
      insight = Repo.one!(from ti in Ixway.Observe.Extract.TurnInsight, limit: 1)

      Repo.delete_all(
        from lt in Ixway.Observe.Extract.LabeledTurn, where: lt.turn_insight_id == ^insight.id
      )

      findings = Extract.memo_findings(nil)

      # The content is untouched, so the label's digest still matches a live
      # turn and the next pass re-anchors it for free. A backfill owes work,
      # so this half stays a flag (ADR-0035).
      assert Enum.any?(
               findings,
               &(is_binary(&1) and &1 =~ "anchor nothing while their digest still matches")
             )
    end

    test "detail lists the superseded rows behind a flag" do
      TreeCorpus.seed_and_derive(store_content: true)
      label_all_turns()

      insight = Repo.one!(from ti in Ixway.Observe.Extract.TurnInsight, limit: 1)

      # Delete the turns themselves, the way a re-derive does: the anchors
      # cascade and no live turn can ever hash to that digest again.
      anchored =
        Repo.all(
          from lt in Ixway.Observe.Extract.LabeledTurn,
            where: lt.turn_insight_id == ^insight.id,
            select: lt.turn_id
        )

      Repo.delete_all(from m in Ixway.Observe.Message, where: m.id in ^anchored)

      assert [{:note, count} | details] = Extract.memo_findings(nil, detail: true)
      assert count =~ "describe content no live turn or call carries"
      assert Enum.any?(details, fn {:note, text} -> text =~ Ecto.UUID.cast!(insight.id) end)

      # Without the flag the class is one line, which is the whole point.
      assert [{:note, ^count}] = Extract.memo_findings(nil)
    end
  end

  # ADR-0077. The `all` policy answers entirely on the call's own clock, so
  # the session pass has nothing to do and must not be scheduled.
  describe "the call tier under the `all` policy (the default)" do
    setup do
      TreeCorpus.seed_and_derive(store_content: true)
      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)
      :ok
    end

    test "every completed call is scheduled when its result half lands" do
      # Under `sampled` this is 0 — the corpus has no errored or listed call,
      # and the ranking is the session's to take.
      assert Extract.schedule_calls(result_message_ids()) == 5
    end

    test "no session ranking pass is scheduled, because there is none to take" do
      assert Extract.schedule_session_calls(Ecto.UUID.generate()) == 0
    end

    test "an unconfigured backend still schedules nothing" do
      Application.put_env(:ixway, Extract, backend: nil)

      assert Extract.schedule_calls(result_message_ids()) == 0
      assert Extract.schedule_session_calls(Ecto.UUID.generate()) == 0
    end
  end

  describe "backfill_calls/1" do
    test "enqueues one job per threshold-crossing call and returns the count" do
      TreeCorpus.seed_and_derive()
      Application.put_env(:ixway, Extract, call_policy: "sampled")

      assert Extract.backfill_calls() == 3
      assert Extract.selected_call_count() == 3

      for call <- CallSelection.selected_calls() do
        assert_enqueued(worker: Worker, args: %{"tool_call_id" => call.id})
      end
    end

    test "respects a limit, deterministically" do
      TreeCorpus.seed_and_derive()

      assert Extract.backfill_calls(2) == 2
      assert Extract.backfill_calls(2) == 2

      jobs = all_enqueued(worker: Worker)
      assert jobs |> Enum.map(& &1.args) |> Enum.uniq() |> length() == 2
    end

    test "an empty plane enqueues nothing" do
      assert Extract.backfill_calls() == 0
      assert all_enqueued(worker: Worker) == []
    end
  end
end
