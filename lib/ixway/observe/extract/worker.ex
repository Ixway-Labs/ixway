defmodule Ixway.Observe.Extract.Worker do
  @moduledoc """
  The Oban labeling worker: one job per turn — and
  one per threshold-crossing tool call — on its own single-slot `:extract`
  queue, never on settlement's path (ADR-0030).

  The loop discipline, in order:

  * **Memo first.** The digest is rebuilt from accreted rows and hashed; a
    `turn_insights` row already carrying that hash costs zero backend calls.
    The turn anchors to that label here, by content identity, which is what
    makes "reingest twice, zero re-labels" true end to end. Anchoring is
    additive (ADR-0033): a label describes every turn whose content hashes
    to it, so this turn gains an anchor and no other turn loses one.
  * **Backoff, never loss.** A rate-limited or unreachable backend snoozes
    the job; anything else errors into Oban's retry schedule. The turn stays
    queued either way, and nothing in this module raises on purpose — a
    worker that throws out of its loop loses the turn silently.
  * **Cancel what cannot ever succeed.** A deleted turn or a no-capture
    deployment's content-free turn are terminal states, not retries. Note
    what is *not* on that list: an unconfigured backend snoozes, because it
    describes the node that picked the job up rather than the job.

  Pacing is the queue itself: `extract: 1` in config — one in-flight
  labeling call, which is the right offered load for the local engines the
  default configuration points at.

  Manual maintenance children retain their initiating identity and source
  session through fan-out and retries. They reload current maintenance authority
  before every new backend call. Automatic deployment jobs retain the explicit
  backend/session opt-ins. Settlement of a call already dispatched completes.
  """

  use Oban.Worker,
    queue: :extract,
    max_attempts: 5,
    unique: [period: :infinity, states: :incomplete]

  import Ecto.Query

  alias Ixway.{Access, Commands}

  alias Ixway.Observe.Extract
  alias Ixway.Observe.{Session, Sessions}

  alias Ixway.Observe.Extract.{
    CallInsight,
    CallSelection,
    Decisions,
    Detectors,
    Digest,
    Eligibility,
    LabeledCall,
    LabeledSession,
    LabeledTurn,
    Labeler,
    SessionDigest,
    SessionInsight,
    TurnInsight,
    WorkProduct
  }

  alias Ixway.Observe.Outputs.Link
  alias Ixway.Repo

  @unreachable_snooze_seconds 60

  # Extraction being off is a fact about *this node*, not about the job, so it
  # must never be terminal. Any `mix` task that boots the app is a second Oban
  # node whose shell rarely carries the `IXWAY_EXTRACT_*` the server started
  # with, so it grabs jobs and finds extraction off; cancelling there destroys
  # work the configured server was about to do, leaving a queue that reads
  # "drained". Snoozing hands the job back instead.
  #
  # A deployment with extraction genuinely off never accumulates these:
  # `mix ixway.extract` refuses to enqueue without a backend, so these jobs
  # exist only because some node was configured when they were made.
  @unconfigured_snooze_seconds 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job),
    do: with_authority(args, fn -> perform_authorized(job) end)

  defp perform_authorized(%Oban.Job{args: %{"turn_id" => turn_id} = args}) do
    case Extract.configured_backend() do
      :off ->
        {:snooze, @unconfigured_snooze_seconds}

      {:ok, backend} ->
        cond do
          excluded_auxiliary_turn?(turn_id) -> {:cancel, :class_excluded}
          Eligibility.private_turn?(turn_id) -> {:cancel, :private}
          true -> label(backend, turn_id, args)
        end
    end
  end

  defp perform_authorized(%Oban.Job{args: %{"tool_call_id" => tool_call_id} = args}) do
    case Extract.configured_backend() do
      :off ->
        {:snooze, @unconfigured_snooze_seconds}

      {:ok, backend} ->
        turn_id =
          Repo.one(
            from t in Ixway.Observe.ToolCall,
              join: m in Ixway.Observe.Message,
              on: m.id == t.use_message_id,
              where: t.id == ^tool_call_id,
              select: m.turn_id
          )

        cond do
          excluded_auxiliary_turn?(turn_id) -> {:cancel, :class_excluded}
          Eligibility.private_turn?(turn_id) -> {:cancel, :private}
          true -> label_call(backend, tool_call_id, args)
        end
    end
  end

  # The call tier's ranking pass (ADR-0070). Not a labeling job — it selects
  # the settled session's top N by attributed tokens and enqueues *those*,
  # which is the one criterion that cannot be answered when a call itself
  # settles. Gated on the backend alone: the call tier is enabled by a
  # configured backend exactly as the turn tier is, and must not inherit the
  # session tier's separate opt-in.
  defp perform_authorized(%Oban.Job{args: %{"session_calls_id" => session_id} = args}) do
    case Extract.configured_backend() do
      :off -> {:snooze, @unconfigured_snooze_seconds}
      {:ok, _backend} -> select_session_calls(session_id, args)
    end
  end

  # The session tier (ADR-0034). Its own switch on top of the backend, on by
  # default (ADR-0279): sending turn summaries and opening lines somewhere is
  # a second consent decision an operator can withdraw by name (ADR-0031).
  # Both switches read the same node-local environment, so both snooze for the
  # same reason the turn tier does — `session_tier_off` cancelled 33 jobs in
  # the very same six-second burst that took the 649 turn and call jobs.
  defp perform_authorized(%Oban.Job{args: %{"session_id" => session_id} = args}) do
    case {Extract.session_tier?(), Extract.configured_backend()} do
      {false, _backend} ->
        {:snooze, @unconfigured_snooze_seconds}

      {true, :off} ->
        {:snooze, @unconfigured_snooze_seconds}

      {true, {:ok, backend}} ->
        if Eligibility.private_session?(session_id),
          do: {:cancel, :private},
          else: label_session(backend, session_id, args)
    end
  end

  defp excluded_auxiliary_turn?(nil), do: false

  defp excluded_auxiliary_turn?(turn_id) do
    class =
      Repo.one(
        from m in Ixway.Observe.Message,
          join: r in Ixway.Observe.RequestRecord,
          on: r.id == m.first_request_id,
          where: m.id == ^turn_id,
          select: r.request_class
      )

    class in ["utility", "compaction"] and not Eligibility.auxiliary_enabled?(class)
  end

  defp with_authority(args, fun) do
    case authorize(args) do
      :ok -> fun.()
      {:error, :authority_revoked} -> {:cancel, :authority_revoked}
    end
  end

  defp authorize(args) do
    case Map.fetch(args, "authority") do
      :error ->
        {:error, :authority_revoked}

      {:ok, %{"authority_actor_type" => "system"}} ->
        :ok

      {:ok, authority} ->
        if Access.allowed?(Commands.actor_scope(authority), :maintenance_run),
          do: :ok,
          else: {:error, :authority_revoked}
    end
  end

  defp label(backend, turn_id, args) do
    case Digest.load_turn(turn_id) do
      {:error, :not_found} ->
        {:cancel, :turn_missing}

      {:error, :content_unavailable} ->
        {:cancel, :content_unavailable}

      {:ok, messages} ->
        candidates = messages |> Detectors.detect() |> Detectors.attach_tool_call_ids(turn_id)
        digest = Digest.build(messages, candidates)

        plan = Decisions.plan("turn", turn_id, digest)

        case memoized(Decisions.memo_hash(digest, plan)) do
          %TurnInsight{} = insight ->
            anchor(insight, turn_id)

          nil ->
            dispatch_turn(backend, turn_id, digest, candidates, args, plan)
        end
    end
  end

  defp dispatch_turn(backend, turn_id, digest, candidates, args, plan) do
    with_authority(args, fn ->
      backend
      |> Labeler.label_turn(%{
        digest: digest,
        turn_id: turn_id,
        decision_plan: plan,
        candidates: candidates,
        authorize: fn -> authorize(args) end
      })
      |> settle_turn(turn_id)
    end)
  end

  # The call tier: same loop discipline, smaller row. Selection
  # happened at enqueue time (`Extract.backfill_calls/1`), the way turn
  # eligibility did — the worker labels whatever job it was handed.
  defp label_call(backend, tool_call_id, args) do
    case Digest.load_call(tool_call_id) do
      {:error, :not_found} ->
        {:cancel, :call_missing}

      {:error, :content_unavailable} ->
        {:cancel, :content_unavailable}

      {:ok, call} ->
        digest = Digest.build_call(call)

        case Repo.get_by(CallInsight, digest_hash: Digest.hash(digest)) do
          %CallInsight{} = insight ->
            anchor_call(insight, tool_call_id)

          nil ->
            dispatch_call(backend, tool_call_id, digest, args)
        end
    end
  end

  defp dispatch_call(backend, tool_call_id, digest, args) do
    with_authority(args, fn ->
      backend
      |> Labeler.label_call(%{digest: digest, authorize: fn -> authorize(args) end})
      |> settle_call(tool_call_id)
    end)
  end

  defp select_session_calls(session_id, args) do
    case Repo.get(Session, session_id) do
      nil ->
        {:cancel, :session_missing}

      session ->
        case Sessions.settled_at(session) do
          # The ranking is final exactly when the session is, so this reads
          # it once rather than re-ranking on every call.
          %DateTime{} ->
            session_id
            |> CallSelection.selected_calls()
            |> Enum.map(& &1.id)
            |> Extract.enqueue_calls(args["authority"])

            :ok

          nil ->
            {:snooze, settle_snooze_seconds(session)}
        end
    end
  end

  defp label_session(backend, session_id, args) do
    case Repo.get(Session, session_id) do
      nil ->
        {:cancel, :session_missing}

      session ->
        # Never label a moving target: a session still producing turns has no
        # settled answer to "what was this for".
        #
        # Snoozed rather than returned, because arriving early is ordinary.
        # The debounce is set from the last **accreted** request while this
        # gate measures `last_seen_at`, which *every* request touches — so a
        # session whose tail is un-accreted traffic (a Claude Code turn ending
        # on `count_tokens` probes) settles after its own timer fires.
        # Returning `:ok` there loses the summary permanently, because the
        # event that would re-enqueue it is the one not coming.
        case Sessions.settled_at(session) do
          %DateTime{} -> settled_session(backend, session_id, args)
          nil -> {:snooze, settle_snooze_seconds(session)}
        end
    end
  end

  # Oban raises `max_attempts` alongside `attempt` on a snooze, so a session
  # that stays live cannot exhaust its retries waiting — it is handed back
  # until it goes quiet, and a later `schedule_session/1` still replaces the
  # `scheduled_at` of the job while it waits.
  defp settle_snooze_seconds(%Session{last_seen_at: %DateTime{} = seen}) do
    remaining = Sessions.settle_after_seconds() - DateTime.diff(DateTime.utc_now(), seen)

    max(remaining, 0) + Extract.settle_margin_seconds()
  end

  defp settled_session(backend, session_id, args) do
    case SessionDigest.load_session(session_id) do
      {:error, :not_found} ->
        {:cancel, :session_missing}

      {:error, :not_labelable} ->
        # No turn of this session carries a label, so there is nothing to
        # summarize but the shape. A purpose inferred from that is invention.
        {:cancel, :no_labeled_turns}

      {:ok, loaded} ->
        digest = SessionDigest.build(loaded)

        plan = Decisions.plan("session", session_id, digest)

        case Repo.get_by(SessionInsight, session_key_hash: Decisions.memo_hash(digest, plan)) do
          %SessionInsight{} = insight ->
            anchor_session(insight, session_id)

          nil ->
            dispatch_session(backend, session_id, digest, loaded, args, plan)
        end
    end
  end

  defp dispatch_session(backend, session_id, digest, loaded, args, plan) do
    with_authority(args, fn ->
      backend
      |> Labeler.label_session(%{
        digest: digest,
        counts: session_counts(loaded),
        session_id: session_id,
        decision_plan: plan,
        decision_state: SessionDigest.decision_state(loaded),
        authorize: fn -> authorize(args) end
      })
      |> settle_session(session_id)
    end)
  end

  # What the model was shown, recorded beside what it said. A purpose drawn
  # from 50 of 1,418 turns is a different claim from one drawn from all six,
  # and `hard_products` is the evidence the `delivered` gate checks against.
  defp session_counts(loaded) do
    %{
      turns_seen: SessionDigest.turns_seen(loaded.turns),
      turns_total: loaded.coverage.turns,
      turns_labeled: loaded.coverage.labeled,
      truncated: SessionDigest.truncated?(loaded.turns),
      hard_products: loaded.hard_products
    }
  end

  defp settle_session({:ok, %SessionInsight{} = insight}, session_id),
    do: anchor_session(insight, session_id)

  defp settle_session(other, _session_id), do: settle(other)

  # Additive, as at turn grain: this session gains an anchor and no other
  # session loses one (ADR-0033, ADR-0034).
  defp anchor_session(%SessionInsight{} = insight, session_id) do
    Repo.insert!(
      LabeledSession.changeset(%LabeledSession{}, %{
        session_id: session_id,
        session_insight_id: insight.id
      }),
      on_conflict: [set: [session_insight_id: insight.id]],
      conflict_target: :session_id
    )

    :ok
  end

  defp memoized(digest_hash), do: Repo.get_by(TurnInsight, digest_hash: digest_hash)

  # Content identity says this turn carries this label — because it was just
  # labeled, or because a byte-identical turn was labeled earlier, or because
  # reingest re-minted the row ids. One rule covers all three: give *this*
  # turn an anchor. Zero backend calls, and no other turn's anchor moves,
  # which is the whole of ADR-0033.
  @spec anchor(insight :: TurnInsight.t(), turn_id :: Ecto.UUID.t()) :: :ok
  defp anchor(%TurnInsight{} = insight, turn_id) do
    previous =
      Repo.one(from lt in LabeledTurn, where: lt.turn_id == ^turn_id, select: lt.turn_insight_id)

    Repo.insert!(
      LabeledTurn.changeset(%LabeledTurn{}, %{turn_id: turn_id, turn_insight_id: insight.id}),
      on_conflict: [set: [turn_insight_id: insight.id, provisional: false]],
      conflict_target: :turn_id
    )

    {repaired, _rows} = repair_products(insight, turn_id)
    # A memo hit can follow an output backfill or re-anchor a reset product.
    # Linking reads the product's current turn; it never moves another copy.
    # It writes `output_id` and output titles, neither of which the session
    # digest reads, so it is not a reason to re-label the session.
    Link.link_turn(turn_id)

    # The session digest renders this turn's label and products. Only an
    # actual change re-labels the session: a backfill that memo-hits every
    # turn onto the anchor it already has schedules nothing.
    if previous != insight.id or repaired > 0,
      do: Extract.schedule_sessions_for_turns([turn_id])

    :ok
  end

  # The one repair that survives: a work product whose anchor reingest
  # nilified gets re-pointed at a live turn. A product already anchored is
  # left alone — its `turn_id` names where the detector first saw it, which
  # stays true when a second turn exhibits the same content, and moving it
  # would double-count nothing but confuse the ledger's drill-down.
  defp repair_products(%TurnInsight{} = insight, turn_id) do
    Repo.update_all(
      from(wp in WorkProduct,
        where: wp.turn_insight_id == ^insight.id and is_nil(wp.turn_id)
      ),
      set: [turn_id: turn_id]
    )
  end

  # Content identity says this call carries this label — because it was just
  # labeled, or because a byte-identical sibling call was labeled earlier, or
  # because reingest re-minted the row ids. One rule covers all three, exactly
  # as at turn grain: give *this* call an anchor and move no other (ADR-0037).
  # The predecessor moved the label's single `tool_call_id` instead, so of two
  # calls sharing a digest only the last one labeled read as labeled.
  @spec anchor_call(insight :: CallInsight.t(), tool_call_id :: Ecto.UUID.t()) :: :ok
  defp anchor_call(%CallInsight{} = insight, tool_call_id) do
    Repo.insert!(
      LabeledCall.changeset(%LabeledCall{}, %{
        tool_call_id: tool_call_id,
        call_insight_id: insight.id
      }),
      on_conflict: [set: [call_insight_id: insight.id]],
      conflict_target: :tool_call_id
    )

    :ok
  end

  # A freshly minted call label anchors by the same path a memo hit takes —
  # one place decides what "labeled" means, at every grain.
  defp settle_call({:ok, %CallInsight{} = insight}, tool_call_id),
    do: anchor_call(insight, tool_call_id)

  defp settle_call(other, _tool_call_id), do: settle(other)

  # A freshly minted label anchors to the turn that produced it by the same
  # path a memo hit takes — one place decides what "labeled" means.
  defp settle_turn({:ok, %TurnInsight{} = insight}, turn_id), do: anchor(insight, turn_id)
  defp settle_turn(other, _turn_id), do: settle(other)

  # Failures only. Every tier now routes its own success through an anchoring
  # clause first — the call tier was the last one that did not (ADR-0037).
  defp settle({:error, :authority_revoked}), do: {:cancel, :authority_revoked}
  defp settle({:error, {:rate_limited, seconds}}), do: {:snooze, seconds}
  defp settle({:error, %Req.TransportError{}}), do: {:snooze, @unreachable_snooze_seconds}
  # 529 is transient overload with a Retry-After by contract — on the `self`
  # path it is this gateway's own backpressure (shed valve, cooled backends).
  # Backoff, never a burned retry: the turn is still there when it clears.
  defp settle({:error, {:status, 529}}), do: {:snooze, @unreachable_snooze_seconds}
  defp settle({:error, reason}), do: {:error, reason}
end
