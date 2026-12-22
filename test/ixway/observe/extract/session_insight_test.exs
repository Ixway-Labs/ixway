defmodule Ixway.Observe.Extract.SessionInsightTest do
  @moduledoc """
  The session tier (ADR-0034): the settle gate, the content memo, the
  label/anchor split one grain up, and the evidence gate on `outcome`.

  The contract under test is the ADR's economics: a session is labeled once
  it stops moving, byte-identical sessions cost one backend call between
  them, and both keep their anchors. Plus the rule that keeps the tier
  honest — the model may say `delivered`, and only a detector-proven work
  product lets that stand.

  Async false: the tier resolves its backend and its own opt-in from
  application config.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Extract
  alias Ixway.Observe.{Identity, Session, Sessions}

  alias Ixway.Observe.Extract.{
    CallSelection,
    Decisions,
    Detectors,
    Digest,
    Eligibility,
    LabeledSession,
    LabeledTurn,
    Labeler,
    SessionDigest,
    SessionInsight,
    Taxonomy,
    TurnInsight,
    Worker
  }

  alias Ixway.TreeSnapshot

  setup_all do
    %{content_snapshot: TreeSnapshot.build(store_content: true)}
  end

  setup do
    original = Application.get_env(:ixway, Extract)

    Application.put_env(:ixway, Extract,
      backend: ExtractStubBackend,
      session_tier: true,
      # The ranking pass exists only under `sampled` (ADR-0077); under the
      # `all` default accretion has already enqueued every call and there is
      # nothing left to rank.
      call_policy: "sampled"
    )

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    :ok
  end

  defp label_turns do
    for turn_id <- Eligibility.eligible_turn_ids(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"turn_id" => turn_id})
            })
  end

  defp perform_session(session_id),
    do:
      Worker.perform(%Oban.Job{
        args: Extract.automatic_args(%{"session_id" => session_id})
      })

  # The corpus seeds historical timestamps, so its session is already past the
  # idle boundary. Both directions are set explicitly rather than relied on.
  defp settle(session_id) do
    past =
      DateTime.utc_now() |> DateTime.add(-(Identity.idle_boundary_seconds() + 60))

    touch(session_id, past)
  end

  defp make_live(session_id), do: touch(session_id, DateTime.utc_now())

  defp touch(session_id, at) do
    Repo.update_all(
      from(s in Session, where: s.id == type(^session_id, Ecto.UUID)),
      set: [last_seen_at: at, closed_at: nil]
    )

    session_id
  end

  describe "the settle gate" do
    # `closed_at` is populated on 0 of 3,798 rows on a real plane, because it
    # is only written lazily by a later request on the same key. Settled has
    # to be derived or the tier never runs at all.
    test "a session goes quiet without ever being closed, and still settles", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot) |> make_live()
      session = Repo.get!(Session, session_id)

      assert is_nil(session.closed_at)
      refute Sessions.settled?(session)

      settle(session_id)

      settled = Repo.get!(Session, session_id)
      assert is_nil(settled.closed_at)
      assert Sessions.settled?(settled)
      assert Sessions.settled_at(settled) == settled.last_seen_at
    end

    # ADR-0040. ADR-0034 read this boundary off `Identity`, which is 24 hours
    # because it answers a different question — whether a new request bridges
    # into this conversation. Gating summaries on it meant the unlabeled set
    # was always exactly the last day's work: a real session with 50 requests
    # and all 35 of its turns labeled carried no purpose, needing 1,440
    # minutes of quiet and having had 111.
    test "settles on its own clock, not identity's", %{content_snapshot: snapshot} do
      original = Application.get_env(:ixway, Sessions, [])
      on_exit(fn -> Application.put_env(:ixway, Sessions, original) end)

      session_id = TreeSnapshot.restore(snapshot)

      Repo.update_all(
        from(s in Session, where: s.id == type(^session_id, Ecto.UUID)),
        set: [last_seen_at: DateTime.add(DateTime.utc_now(), -3600, :second), closed_at: nil]
      )

      session = Repo.get!(Session, session_id)

      # An hour quiet: finished as far as describing it goes, nowhere near
      # identity's boundary — and under the old rule, invisible to the tier.
      assert Sessions.settle_after_seconds() < Identity.idle_boundary_seconds()
      assert Sessions.settled?(session)

      # And it is genuinely the tier's own knob, not a renamed constant.
      Application.put_env(:ixway, Sessions, settle_after_seconds: 7200)
      refute Sessions.settled?(session)
    end

    test "an explicitly closed session is settled whatever its last_seen_at", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      closed_at = DateTime.utc_now()

      Repo.update_all(
        from(s in Session, where: s.id == type(^session_id, Ecto.UUID)),
        set: [closed_at: closed_at]
      )

      assert Sessions.settled?(Repo.get!(Session, session_id))
    end

    # Labeling a moving target asserts a purpose a later turn silently
    # revises. The job is handed back rather than erroring — and rather than
    # succeeding, which is what it used to do.
    test "a live session is not labeled, and the job snoozes rather than erroring", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()
      make_live(session_id)
      calls_before = ExtractStubBackend.calls()

      assert {:snooze, seconds} = perform_session(session_id)
      assert seconds >= Sessions.settle_after_seconds()

      assert Repo.aggregate(SessionInsight, :count) == 0
      assert ExtractStubBackend.calls() == calls_before
    end

    # The regression. `schedule_session/1` sets the timer from the last
    # **accreted** request; this gate measures `last_seen_at`, which every
    # request touches. A session whose tail is un-accreted traffic — a Claude
    # Code turn ends on a run of `count_tokens` probes, none of them
    # accretable — therefore settles *after* its own job fires. Returning
    # `:ok` there completed the job on a session that settled 66 seconds
    # later and lost the summary permanently: nothing re-enqueues it, because
    # the event that would have is the one not coming.
    test "a job that fires before the session settles snoozes past the boundary", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      now = DateTime.utc_now()
      short_by = 60
      touch(session_id, DateTime.add(now, short_by - Sessions.settle_after_seconds()))

      refute Sessions.settled?(Repo.get!(Session, session_id))

      assert {:snooze, seconds} = perform_session(session_id)
      assert seconds >= short_by

      # And it snoozes to the far side of the boundary rather than to it:
      # `settled?/2` is a strict `>`, so a snooze landing exactly on the
      # boundary would arrive unsettled a second time.
      assert Sessions.settled?(Repo.get!(Session, session_id), DateTime.add(now, seconds))
    end
  end

  # ADR-0070. The ranking pass shares the settle clock with the summary and
  # nothing else: its own job, its own gate, and it enqueues rather than
  # labels.
  describe "the call tier's ranking pass" do
    defp perform_ranking(session_id),
      do:
        Worker.perform(%Oban.Job{
          args: Extract.automatic_args(%{"session_calls_id" => session_id})
        })

    defp call_job_count do
      Repo.aggregate(
        from(j in "oban_jobs", where: fragment("? \\? 'tool_call_id'", j.args)),
        :count
      )
    end

    test "a settled session enqueues exactly its threshold-crossing calls", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot) |> settle()

      assert :ok = perform_ranking(session_id)

      assert call_job_count() == length(CallSelection.selected_calls(session_id))
      assert call_job_count() == 3
    end

    # The same early-arrival shape the summary has: the timer is set from the
    # last accreted request and the gate reads `last_seen_at`.
    test "a session that has not settled is handed back, not dropped", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot) |> make_live()

      assert {:snooze, seconds} = perform_ranking(session_id)
      assert seconds >= Sessions.settle_after_seconds()
      assert call_job_count() == 0
    end

    # Calls are enabled by a configured backend, exactly as turns are. The
    # session tier's switch governs sending turn summaries somewhere
    # (ADR-0031) and has no business gating this.
    test "runs with the session tier off", %{content_snapshot: snapshot} do
      Application.put_env(:ixway, Extract,
        backend: ExtractStubBackend,
        session_tier: false,
        call_policy: "sampled"
      )

      session_id = TreeSnapshot.restore(snapshot) |> settle()

      assert :ok = perform_ranking(session_id)
      assert call_job_count() == 3
    end

    test "an unconfigured backend snoozes rather than cancelling", %{content_snapshot: snapshot} do
      Application.put_env(:ixway, Extract, backend: nil)
      session_id = TreeSnapshot.restore(snapshot) |> settle()

      assert {:snooze, _seconds} = perform_ranking(session_id)
      assert call_job_count() == 0
    end

    test "a deleted session is terminal" do
      assert {:cancel, :session_missing} = perform_ranking(Ecto.UUID.generate())
    end
  end

  describe "labeling a settled session" do
    setup %{content_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()
      settle(session_id)
      %{session_id: session_id}
    end

    test "writes the label and anchors the session to it", %{session_id: session_id} do
      assert :ok = perform_session(session_id)

      assert [insight] = Repo.all(SessionInsight)
      assert insight.purpose =~ "flaky login test"
      assert insight.primary_activity in Taxonomy.activity_names()
      assert insight.archetype in Taxonomy.archetype_names()
      assert insight.digest_version == SessionDigest.version()
      assert insight.session_taxonomy_version == Taxonomy.session_version()

      # What the model was shown, recorded beside what it said.
      assert insight.turns_total == 8
      assert insight.turns_labeled == 8
      assert insight.turns_seen == 8
      refute insight.truncated

      assert [anchor] = Repo.all(LabeledSession)
      assert anchor.session_id == session_id
      assert anchor.session_insight_id == insight.id
    end

    test "re-running costs zero backend calls", %{session_id: session_id} do
      assert :ok = perform_session(session_id)
      after_first = ExtractStubBackend.calls()

      assert :ok = perform_session(session_id)

      assert ExtractStubBackend.calls() == after_first
      assert Repo.aggregate(SessionInsight, :count) == 1
      assert Repo.aggregate(LabeledSession, :count) == 1
    end

    # Snoozes rather than cancels: the tier switch is node-local environment,
    # so a node without it must hand the job back for a node that has it,
    # never destroy it. What it must not do is *label* — that is the opt-out.
    test "on by default, the tier can still be turned off by name (ADR-0279)", %{
      session_id: session_id
    } do
      Application.put_env(:ixway, Extract, backend: ExtractStubBackend)
      assert Extract.session_tier?()

      Application.put_env(:ixway, Extract, backend: ExtractStubBackend, session_tier: false)

      assert {:snooze, seconds} = perform_session(session_id)
      assert seconds > 0
      assert Repo.aggregate(SessionInsight, :count) == 0
    end

    test "a session with no labeled turn cancels rather than inventing a purpose", %{
      session_id: session_id
    } do
      Repo.delete_all(LabeledTurn)

      assert {:cancel, :no_labeled_turns} = perform_session(session_id)
      assert Repo.aggregate(SessionInsight, :count) == 0
    end
  end

  describe "the evidence gate on outcome" do
    # ADR-0030's iron rule one grain up: the model may name a delivery, and
    # only a detector-proven work product lets the claim stand.
    test "delivered without a hard product degrades to partial, and keeps the row" do
      changeset =
        SessionInsight.changeset(%SessionInsight{}, %{
          session_key_hash: :crypto.hash(:sha256, "no evidence"),
          purpose: "ship the thing",
          primary_activity: "implement",
          primary_domain: "software",
          archetype: "build_out",
          outcome: "delivered",
          hard_products: 0,
          model_id: "m",
          backend_id: "b",
          digest_version: SessionDigest.version()
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :outcome) == "partial"
    end

    test "delivered stands when a detector proved something" do
      changeset =
        SessionInsight.changeset(%SessionInsight{}, %{
          session_key_hash: :crypto.hash(:sha256, "with evidence"),
          purpose: "ship the thing",
          primary_activity: "implement",
          primary_domain: "software",
          archetype: "build_out",
          outcome: "delivered",
          hard_products: 3,
          model_id: "m",
          backend_id: "b",
          digest_version: SessionDigest.version()
        })

      assert Ecto.Changeset.get_field(changeset, :outcome) == "delivered"
    end

    test "an unrecognized axis value degrades to unknown rather than rejecting" do
      changeset =
        SessionInsight.changeset(%SessionInsight{}, %{
          session_key_hash: :crypto.hash(:sha256, "odd axes"),
          purpose: "something",
          primary_activity: "vibing",
          primary_domain: nil,
          archetype: "freestyle",
          outcome: "great success",
          model_id: "m",
          backend_id: "b",
          digest_version: SessionDigest.version()
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :archetype) == "unknown"
      assert Ecto.Changeset.get_field(changeset, :outcome) == "unknown"
      assert Ecto.Changeset.get_field(changeset, :primary_activity) == "unknown"
    end

    test "prose is clamped rather than rejected" do
      long = String.duplicate("word ", 40)

      changeset =
        SessionInsight.changeset(%SessionInsight{}, %{
          session_key_hash: :crypto.hash(:sha256, "long prose"),
          purpose: long,
          primary_activity: "explore",
          primary_domain: "software",
          archetype: "exploration",
          outcome: "inconclusive",
          model_id: "m",
          backend_id: "b",
          digest_version: SessionDigest.version()
        })

      purpose = Ecto.Changeset.get_field(changeset, :purpose)
      assert changeset.valid?
      assert purpose |> String.split(" ") |> length() <= 21
      assert String.ends_with?(purpose, "…")
    end
  end

  describe "the session anchor invariant (mix ixway.audit)" do
    setup %{content_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()
      settle(session_id)
      %{session_id: session_id}
    end

    # The defect ADR-0033 fixed at turn grain, reproduced at session grain:
    # the label exists, keyed by content, and the session does not point at
    # it. ADR-0034 says this check is written *before* the first live run
    # rather than after — so it has to be able to fail, and this is the shape
    # of the failure it exists to catch.
    test "a session whose content is labeled but carries no anchor is flagged", %{
      session_id: session_id
    } do
      assert :ok = perform_session(session_id)
      assert Repo.aggregate(SessionInsight, :count) == 1
      assert Extract.session_anchor_findings(nil) == []

      Repo.delete_all(LabeledSession)

      findings = Extract.session_anchor_findings(nil)

      # Both are true at once and are reported separately, because they are
      # different facts about the same deletion: the session lost its label,
      # and the label lost its session. Only the first is a flag — an orphaned
      # label is history and nobody can act on it (ADR-0035).
      assert Enum.any?(
               findings,
               &(is_binary(&1) and &1 =~ "1 settled session(s)" and &1 =~ "carry no anchor")
             )

      assert Enum.any?(findings, &match?({:note, "1 session insight row(s)" <> _rest}, &1))

      # And it repairs at zero backend calls, because the label already exists.
      calls = ExtractStubBackend.calls()
      assert :ok = perform_session(session_id)
      assert ExtractStubBackend.calls() == calls
      assert Extract.session_anchor_findings(nil) == []
    end

    # Found by running the invariant during the first real backfill: the
    # memo-hit population is "labeled content, not yet anchored" by
    # construction, so an in-flight run made the check flag 40 healthy
    # sessions as the defect. A fixture has no queue; this is the ADR-0015
    # lesson landing on the audit itself.
    test "a session with a queued job is pending, not flagged as the defect", %{
      session_id: session_id
    } do
      assert :ok = perform_session(session_id)
      Repo.delete_all(LabeledSession)

      assert Enum.any?(
               Extract.session_anchor_findings(nil),
               &(is_binary(&1) and &1 =~ "carry no anchor")
             )

      # The same state, with a run already going to reach it.
      assert Extract.backfill_sessions() >= 1

      refute Enum.any?(
               Extract.session_anchor_findings(nil),
               &(is_binary(&1) and &1 =~ "carry no anchor")
             )
    end

    # ADR-0041. Live scheduling parks a session job in `scheduled` for the
    # whole settle window, so "a job exists" stopped meaning "a run is about
    # to reach this" — and every recently active session would have silently
    # disabled the check above, which is the one ADR-0034 wrote before the
    # first live run precisely to catch this defect at session grain.
    test "a debounce timer does not excuse a missing anchor", %{session_id: session_id} do
      assert :ok = perform_session(session_id)
      Repo.delete_all(LabeledSession)

      # A job scheduled for the future — what accretion leaves behind while a
      # conversation is still settling.
      Repo.delete_all(from j in "oban_jobs", where: j.queue == "extract")
      assert Extract.schedule_session(session_id) == 1

      assert Enum.any?(
               Extract.session_anchor_findings(nil),
               &(is_binary(&1) and &1 =~ "carry no anchor")
             )

      # Due, and it is a pending repair again.
      Repo.update_all(from(j in "oban_jobs", where: j.queue == "extract"),
        set: [scheduled_at: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

      refute Enum.any?(
               Extract.session_anchor_findings(nil),
               &(is_binary(&1) and &1 =~ "carry no anchor")
             )
    end

    test "a label no session anchors is reported as history, not as the defect", %{
      session_id: session_id
    } do
      assert :ok = perform_session(session_id)

      Repo.insert!(
        SessionInsight.changeset(%SessionInsight{}, %{
          session_key_hash: :crypto.hash(:sha256, "a session that no longer exists"),
          purpose: "something older",
          primary_activity: "explore",
          primary_domain: "software",
          archetype: "exploration",
          outcome: "inconclusive",
          model_id: "m",
          backend_id: "b",
          digest_version: SessionDigest.version()
        })
      )

      # A note, not a finding: nothing an operator could do about it, and
      # reporting it as a flag is what teaches them to skip the number
      # (ADR-0035).
      assert [{:note, note}] = Extract.session_anchor_findings(nil)
      assert note =~ "anchor no session"
      assert note =~ "history is allowed to exist"
    end

    test "an anchored session whose digest moved is stale, not unanchored", %{
      session_id: session_id
    } do
      assert :ok = perform_session(session_id)

      # Move the session's content out from under its label the way a turn
      # re-label would: the anchor still stands, it just names a stale one.
      Repo.update_all(
        from(si in SessionInsight),
        set: [session_key_hash: :crypto.hash(:sha256, "a different digest entirely")]
      )

      assert [finding] = Extract.session_anchor_findings(nil)
      assert finding =~ "no longer match the label"
      # It names what clears it rather than promising a pass that may never come.
      assert finding =~ "re-key sweep"
      assert finding =~ "`mix ixway.extract --sessions`"

      # A due job on its way is pending work, as for unanchored sessions.
      assert Extract.backfill_sessions() >= 1
      assert Extract.session_anchor_findings(nil) == []
    end

    # The production gap: 567 settled, labelable sessions carried no label at
    # all, and the check said nothing because "unanchored" needs the label to
    # exist.
    test "a settled, labelable session with no label is flagged as never labeled", %{
      session_id: session_id
    } do
      assert [finding] = Extract.session_anchor_findings(nil)
      assert finding =~ "1 settled session(s) have never been labeled"
      assert finding =~ "`mix ixway.extract --sessions` labels them"

      # Pending once a due job is on its way.
      assert Extract.backfill_sessions() >= 1
      assert Extract.session_anchor_findings(nil) == []

      Repo.delete_all(from j in "oban_jobs", where: j.queue == "extract")
      assert :ok = perform_session(session_id)
      assert Extract.session_anchor_findings(nil) == []
    end

    test "never-labeled is a note, not a finding, while the session tier is off" do
      Application.put_env(
        :ixway,
        Extract,
        Keyword.put(Application.get_env(:ixway, Extract), :session_tier, false)
      )

      assert [{:note, note}] = Extract.session_anchor_findings(nil)
      assert note =~ "1 settled session(s) have never been labeled"
      assert note =~ "once the session tier is on"
    end
  end

  describe "the digest-format re-key sweep" do
    setup %{content_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()
      settle(session_id)
      assert :ok = perform_session(session_id)
      # Labeling the turns scheduled the session; this sweep is about the
      # quiet session nobody has a job for.
      Repo.delete_all(from j in Oban.Job, where: j.queue == "extract")
      %{session_id: session_id}
    end

    # What a `SessionDigest.version/0` bump leaves behind: the anchor names a
    # label stamped with the old format, whose memo key the new digest can
    # never hit.
    defp age_labels_to_v1 do
      Repo.update_all(
        from(si in SessionInsight),
        set: [
          digest_version: "ixway.session-digest.v1",
          session_key_hash: :crypto.hash(:sha256, "the v1 rendering"),
          source_digest_hash: nil
        ]
      )
    end

    defp session_jobs(session_id) do
      Repo.all(
        from j in Oban.Job,
          where: j.queue == "extract" and fragment("? ->> 'session_id'", j.args) == ^session_id
      )
    end

    test "re-keys an older-format anchor once, and the job re-labels it", %{
      session_id: session_id
    } do
      assert Extract.rekey_stale_formats() == 0
      age_labels_to_v1()

      assert Extract.stale_format_session_ids() == [session_id]

      assert Extract.session_anchor_findings(nil)
             |> Enum.any?(&(is_binary(&1) and &1 =~ "no longer match"))

      assert Extract.rekey_stale_formats() == 1
      assert [job] = session_jobs(session_id)
      assert job.worker == inspect(Worker)
      assert job.args["authority"] == %{"authority_actor_type" => "system"}

      # Idempotent: a second sweep (another node, the next hour) adds nothing.
      assert Extract.rekey_stale_formats() == 0
      assert [_one] = session_jobs(session_id)

      calls = ExtractStubBackend.calls()
      assert :ok = Worker.perform(job)
      assert ExtractStubBackend.calls() == calls + 1

      anchor = Repo.get_by!(LabeledSession, session_id: session_id)
      insight = Repo.get!(SessionInsight, anchor.session_insight_id)
      assert insight.digest_version == SessionDigest.version()
      assert Extract.stale_format_session_ids() == []
    end

    test "a taxonomy bump is a format change too", %{session_id: session_id} do
      Repo.update_all(from(si in SessionInsight), set: [session_taxonomy_version: "older"])
      assert Extract.stale_format_session_ids() == [session_id]
    end

    test "does nothing without the session tier or a backend", %{session_id: session_id} do
      age_labels_to_v1()
      config = Application.get_env(:ixway, Extract)

      Application.put_env(:ixway, Extract, Keyword.put(config, :session_tier, false))
      assert Extract.rekey_stale_formats() == 0

      Application.put_env(:ixway, Extract, Keyword.delete(config, :backend))
      assert Extract.rekey_stale_formats() == 0

      assert session_jobs(session_id) == []
    end

    # A cancelled job (private, no labeled turns, revoked) leaves the old
    # anchor in place; re-enqueuing it every hour would be churn with no
    # possible effect. The pruner's deletion of the row re-admits it.
    test "skips a session whose last attempt failed terminally", %{session_id: session_id} do
      age_labels_to_v1()

      %{"session_id" => session_id}
      |> Extract.automatic_args()
      |> Worker.new()
      |> Oban.insert!()

      Repo.update_all(from(j in Oban.Job, where: j.queue == "extract"),
        set: [state: "cancelled", cancelled_at: DateTime.utc_now()]
      )

      assert Extract.rekey_stale_formats() == 0

      Repo.delete_all(from j in Oban.Job, where: j.queue == "extract")
      assert Extract.rekey_stale_formats() == 1
    end

    test "enqueues at most the batch limit per run", %{session_id: session_id} do
      %LabeledSession{session_insight_id: insight_id} =
        Repo.get_by!(LabeledSession, session_id: session_id)

      age_labels_to_v1()
      now = DateTime.utc_now()

      for _extra <- 1..2 do
        extra =
          Repo.insert!(%Session{
            id: Ecto.UUID.generate(),
            source: "client_header",
            started_at: now,
            last_seen_at: now
          })

        Repo.insert!(%LabeledSession{session_id: extra.id, session_insight_id: insight_id})
      end

      assert length(Extract.stale_format_session_ids()) == 3
      assert Extract.rekey_stale_formats(2) == 2
      assert Extract.rekey_stale_formats(2) == 1
      assert Extract.rekey_stale_formats(2) == 0
    end

    test "the hourly worker runs the sweep and is on the cron", %{session_id: session_id} do
      age_labels_to_v1()

      assert :ok = Extract.RekeyWorker.perform(%Oban.Job{args: %{}})
      assert [_job] = session_jobs(session_id)

      {Oban.Plugins.Cron, opts} =
        Enum.find(
          Application.fetch_env!(:ixway, Oban)[:plugins],
          &match?({Oban.Plugins.Cron, _}, &1)
        )

      assert Enum.any?(opts[:crontab], &match?({_expr, Extract.RekeyWorker}, &1))
    end
  end

  describe "re-labeling a quiet session whose turn labels changed" do
    # The production gap: settled sessions untouched for weeks went stale on
    # the current digest version because a turn's label or a work product
    # changed after the session was labeled, and nothing but accretion ever
    # scheduled a session job.
    setup %{content_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()
      settle(session_id)

      turn_ids = labeled_turn_ids(session_id)
      assert length(turn_ids) >= 2

      # Label the session as it stood before its last two turns were
      # labeled: the shape a late turn label leaves behind.
      late = Enum.take(turn_ids, -2)
      anchors = Repo.all(from lt in LabeledTurn, where: lt.turn_id in ^late)
      Repo.delete_all(from lt in LabeledTurn, where: lt.turn_id in ^late)
      assert :ok = perform_session(session_id)
      Repo.delete_all(from j in Oban.Job, where: j.queue == "extract")

      %{session_id: session_id, late: late, anchors: anchors}
    end

    defp labeled_turn_ids(session_id) do
      Repo.all(
        from lt in LabeledTurn,
          join: m in Ixway.Observe.Message,
          on: m.id == lt.turn_id,
          join: a in Ixway.Observe.Agent,
          on: a.id == m.agent_id,
          where: a.session_id == ^session_id,
          order_by: [asc: m.seq, asc: m.id],
          select: lt.turn_id
      )
    end

    defp label_turn(turn_id),
      do:
        :ok =
          Worker.perform(%Oban.Job{args: Extract.automatic_args(%{"turn_id" => turn_id})})

    defp restore_anchors(anchors) do
      for %LabeledTurn{turn_id: turn_id, turn_insight_id: insight_id} <- anchors,
          do: Repo.insert!(%LabeledTurn{turn_id: turn_id, turn_insight_id: insight_id})
    end

    defp extract_jobs, do: Repo.all(from j in Oban.Job, where: j.queue == "extract")

    defp stale?,
      do:
        Enum.any?(
          Extract.session_anchor_findings(nil),
          &(is_binary(&1) and &1 =~ "no longer match the label")
        )

    test "late turn labels coalesce into one session job that re-keys the anchor", %{
      session_id: session_id,
      late: late
    } do
      before = Repo.get_by!(LabeledSession, session_id: session_id).session_insight_id

      Enum.each(late, &label_turn/1)

      # Two turn changes, one session job: the worker's `unique` plus the
      # replaced `scheduled_at` coalesce them, on the settle debounce.
      assert [job] = extract_jobs()
      assert job.args["session_id"] == session_id
      assert job.args["authority"] == %{"authority_actor_type" => "system"}
      assert job.state == "scheduled"
      assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) == :gt

      # The anchor now names a label for content the session no longer has.
      assert stale?()

      calls = ExtractStubBackend.calls()
      assert :ok = Worker.perform(job)
      assert ExtractStubBackend.calls() == calls + 1

      after_relabel = Repo.get_by!(LabeledSession, session_id: session_id).session_insight_id
      refute after_relabel == before

      Repo.delete_all(from j in Oban.Job, where: j.queue == "extract")
      refute stale?()
      # The superseded label stays as history (a note); nothing is a finding.
      assert Extract.session_anchor_findings(nil) |> Enum.filter(&is_binary/1) == []
    end

    test "a turn re-anchored to a different label re-schedules its session", %{
      session_id: session_id,
      late: [turn_id | _],
      anchors: anchors
    } do
      anchors |> Enum.reject(&(&1.turn_id == turn_id)) |> restore_anchors()
      other = Enum.find(anchors, &(&1.turn_id == turn_id)).turn_insight_id

      # Anchored to some other label first, then re-labeled onto its own.
      [elsewhere | _] =
        Repo.all(from ti in TurnInsight, where: ti.id != ^other, select: ti.id)

      Repo.insert!(%LabeledTurn{turn_id: turn_id, turn_insight_id: elsewhere})
      assert :ok = perform_session(session_id)
      Repo.delete_all(from j in Oban.Job, where: j.queue == "extract")
      refute stale?()

      label_turn(turn_id)

      assert Repo.get_by!(LabeledTurn, turn_id: turn_id).turn_insight_id == other
      assert [%{args: %{"session_id" => ^session_id}}] = extract_jobs()
    end

    test "a label re-written in place re-schedules every session it describes", %{
      session_id: session_id,
      late: late,
      anchors: anchors
    } do
      restore_anchors(anchors)
      assert :ok = perform_session(session_id)
      Repo.delete_all(from j in Oban.Job, where: j.queue == "extract")

      # A second labeling of a digest that already has a label — a race
      # between tiers, or a forced re-label — rewrites it under its memo key.
      turn_id = hd(late)
      {:ok, messages} = Digest.load_turn(turn_id)
      candidates = messages |> Detectors.detect() |> Detectors.attach_tool_call_ids(turn_id)
      digest = Digest.build(messages, candidates)
      plan = Decisions.plan("turn", turn_id, digest)

      assert {:ok, %TurnInsight{}} =
               Labeler.label_turn(ExtractStubBackend, %{
                 digest: digest,
                 candidates: candidates,
                 decision_plan: plan
               })

      assert [%{args: %{"session_id" => ^session_id}}] = extract_jobs()
    end

    # What keeps the cost to real changes: `mix ixway.extract` re-running every
    # turn memo-hits onto the anchor each already has.
    test "re-labeling turns onto the anchors they already have schedules nothing", %{
      anchors: anchors
    } do
      restore_anchors(anchors)

      label_turns()

      assert extract_jobs() == []
    end

    test "nothing is scheduled while the session tier is off", %{late: late} do
      Application.put_env(
        :ixway,
        Extract,
        Keyword.put(Application.get_env(:ixway, Extract), :session_tier, false)
      )

      Enum.each(late, &label_turn/1)

      assert extract_jobs() == []
    end

    # Session labeling writes `session_insights` and `labeled_sessions` only;
    # if it ever wrote a turn row this would loop, one session job per run.
    test "labeling the session does not schedule it again", %{
      session_id: session_id,
      late: late
    } do
      Enum.each(late, &label_turn/1)
      assert [job] = extract_jobs()
      Repo.delete_all(from j in Oban.Job, where: j.queue == "extract")

      assert :ok = Worker.perform(job)
      assert extract_jobs() == []

      # And the memo hit a second run takes costs nothing and schedules nothing.
      calls = ExtractStubBackend.calls()
      assert :ok = perform_session(session_id)
      assert ExtractStubBackend.calls() == calls
      assert extract_jobs() == []
    end
  end

  describe "the digest" do
    test "is stable across rebuilds and carries both taxonomy versions", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      {:ok, loaded} = SessionDigest.load_session(session_id)
      first = SessionDigest.build(loaded)

      {:ok, reloaded} = SessionDigest.load_session(session_id)
      assert SessionDigest.build(reloaded) == first

      assert first =~ Taxonomy.version()
      assert first =~ Taxonomy.session_version()
      assert first =~ "## path"
      assert first =~ "## products"
    end

    # The opening is the one place this digest reads content rather than a
    # distillation, and a harness injection must not become the session's
    # stated opening — the same reminder rule the recurrence key applies.
    test "the opening skips harness-injected reminders", %{content_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      {:ok, loaded} = SessionDigest.load_session(session_id)

      assert is_binary(loaded.opening)
      refute SessionDigest.build(loaded) =~ "<system-reminder>"
    end
  end
end
