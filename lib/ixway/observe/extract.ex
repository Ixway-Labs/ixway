defmodule Ixway.Observe.Extract do
  @moduledoc """
  The extraction context: resolves the operator's labeling backend,
  gates it on reachability, and enqueues the backfill.

  Configuration is the `extract.*` operator settings, each resolved
  environment > store > default and read through `Backend.HTTP.config/0`.
  Their bottom layer is `config :ixway, Ixway.Observe.Extract`, which
  `priv/runtime.exs` writes only when `IXWAY_EXTRACT_BACKEND` is set at boot.
  Resolution is deliberately quiet: unconfigured, half-configured, or
  explicitly `:off` all resolve `:off` — extraction spends tokens, so absence
  of a complete opt-in means it does not run (ADR-0030's consent posture;
  ADR-0028's task-first one).

  The probe is the "local-first, probe-gated" half: `probe/0` answering with
  a transport error means the engine is not there — extraction stays
  silently off rather than filling the `:extract` queue with jobs that can
  only snooze. Any HTTP answer gates open; a 404 from a base path is still an
  engine. The one default endpoint is boot-time only: when the environment
  names the `openai` shape (as the backend or the ladder's escalation) with
  no `IXWAY_EXTRACT_BASE_URL`, `priv/runtime.exs` points it at a local Ollama
  (`http://localhost:11434/v1`). A backend saved in the settings store on a
  node booted without `IXWAY_EXTRACT_BACKEND` has no default base URL and
  resolves `:off` until one is saved.
  """

  import Ecto.Query

  alias Ixway.Gateway.Keys
  alias Ixway.Intelligence.Connections
  alias Ixway.Operator.Settings

  alias Ixway.Observe.Extract.{
    Backend,
    CallInsight,
    CallSelection,
    Decisions,
    Detectors,
    Digest,
    Eligibility,
    LabeledCall,
    LabeledRequest,
    LabeledRequestCall,
    LabeledSession,
    LabeledTurn,
    SessionDigest,
    SessionInsight,
    Taxonomy,
    TurnInsight,
    Worker
  }

  alias Ixway.Observe.{
    Agent,
    Message,
    RequestRecord,
    Session,
    Sessions
  }

  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Repo

  @doc """
  The configured labeling backend: a module implementing
  `Ixway.Observe.Extract.Backend`, or `:off`.

  `:openai`/`:anthropic` need a `:model` and a `:base_url` (only the boot
  environment's `openai` shape defaults one; see the moduledoc); same-node
  `:self` needs an active `role: extraction` key in ETS,
  while another gateway (`extract.gateway_url`) needs its plaintext key. A bare
  module is taken as the backend itself — the test seam, and the escape
  hatch for a hand-rolled client.
  """
  @spec configured_backend() :: {:ok, module()} | :off
  def configured_backend do
    config = HTTP.config()

    case Keyword.get(config, :backend) do
      nil -> :off
      :off -> :off
      :openai -> require_keys(Backend.OpenAI, config, [:base_url, :model])
      :anthropic -> require_keys(Backend.Anthropic, config, [:base_url, :model])
      :self -> self_backend(config, Backend.Self, "extraction", :gateway_key)
      :ladder -> ladder_backend()
      module when is_atom(module) -> {:ok, module}
    end
  end

  @doc """
  Whether a labeling backend is named at all, from the environment, the
  settings store or configuration, complete or not.

  This decides whether a node runs its `extract` queue
  (`Ixway.Operator.ConfiguredOban`, `Ixway.Operator.RuntimeSettings`). It is
  deliberately not `configured_backend/0`: a `self` backend's key can be
  minted after boot without any setting changing, so the queue follows the
  operator's statement and the worker snoozes until the rest resolves.
  """
  @spec backend_named?() :: boolean()
  def backend_named?, do: HTTP.config(:backend) not in [nil, :off]

  # The classification ladder needs both halves before it is a backend at all: a
  # configured local embedder (the rung that answers) and a resolvable
  # escalation (the rung that answers when it cannot). Half a ladder resolves
  # :off, exactly as half of any other backend does.
  defp ladder_backend do
    if Ixway.Intel.configured?() and escalation_backend() != :off do
      {:ok, Ixway.Intel.Ladder}
    else
      :off
    end
  end

  @doc """
  The ladder's escalation rung: resolved from the same config
  block under `:escalation`, with the same completeness rules as the
  top-level backends. `:self` escalations present the `role: classification`
  key (`SelfClassification`) so their ledger rows are distinguishable from
  the labeler's own — ADR-0030's role mechanism, second value.
  """
  @spec escalation_backend() :: :off | {:ok, module()}
  def escalation_backend do
    config = HTTP.config()

    case Keyword.get(config, :escalation) do
      nil ->
        :off

      :off ->
        :off

      :openai ->
        require_keys(Backend.OpenAI, config, [:base_url, :model])

      :anthropic ->
        require_keys(Backend.Anthropic, config, [:base_url, :model])

      :self ->
        self_backend(config, Backend.SelfClassification, "classification", :classification_key)

      module when is_atom(module) ->
        {:ok, module}
    end
  end

  @doc """
  Whether the session tier is on (ADR-0034).

  On unless an operator turns it off (ADR-0279). It still does nothing until
  a labeling backend is configured, which is itself the explicit decision to
  send digests somewhere. Turning it off is the privacy opt-out: the session
  tier sends turn summaries and each session's opening line, and an operator
  may hold that those distillations are content (ADR-0031).
  """
  @spec session_tier?() :: boolean()
  def session_tier?, do: HTTP.config() |> Keyword.get(:session_tier, true) == true

  @doc """
  Whether the ephemeral tier is on (ADR-0031, ADR-0072).

  On unless an operator turns it off (ADR-0279), whatever capture says.
  Turning capture off is a storage or retention decision; labeling from the
  bytes in memory keeps only the label. An operator who also considers a
  written-down summary of the traffic to be content turns this off by name,
  and the review dialog says what that costs.
  """
  @spec ephemeral_tier?() :: boolean()
  def ephemeral_tier?, do: HTTP.config() |> Keyword.get(:ephemeral, true) == true

  @doc "Whether labeling can use this node's role assertion for an Intelligence connection."
  @spec private_connection_compatible?() :: boolean()
  def private_connection_compatible?, do: private_connection_compatible?(HTTP.config())

  defp private_connection_compatible?(config) do
    Enum.all?(
      [:remote_gateway_url, :gateway_key, :classification_key],
      &(config[&1] in [nil, ""])
    ) and
      Enum.all?(
        ~w(extract.gateway_key_secret extract.classification_key_secret),
        &(Settings.value!(&1) in [nil, ""])
      )
  end

  defp require_keys(module, config, keys) do
    if not Connections.private?(config[:model]) and Enum.all?(keys, &Keyword.get(config, &1)) do
      {:ok, module}
    else
      :off
    end
  end

  # Another gateway (`extract.gateway_url`) refuses this node's per-boot
  # assertion, so there only its own key will do (ADR-0274).
  defp self_backend(config, module, role, external_key) do
    if Connections.private?(config[:model]),
      do: private_backend(config, module, role),
      else: gateway_backend(config, module, role, external_key)
  end

  defp private_backend(config, module, role) do
    with true <- private_connection_compatible?(config),
         {:ok, _} <- Connections.target(config[:model], role),
         {:ok, _} <- Keys.key_for_role(role) do
      {:ok, module}
    else
      _ -> :off
    end
  end

  defp gateway_backend(config, module, role, external_key) do
    cond do
      Keyword.get(config, :model) in [nil, ""] ->
        :off

      Keyword.get(config, external_key) ->
        {:ok, module}

      HTTP.remote_gateway_url() ->
        :off

      match?({:ok, _key}, Keys.key_for_role(role)) ->
        {:ok, module}

      true ->
        :off
    end
  end

  @doc """
  Whether the configured backend's endpoint is actually there.

  Only the HTTP clients probe — `self` is this node, and a module backend
  answers in-process. Any HTTP response is an engine; only a transport
  error is absence.
  """
  @spec probe() :: :ok | {:error, term()}
  def probe do
    case Keyword.get(HTTP.config(), :backend) do
      kind when kind in [:openai, :anthropic] -> probe_http(HTTP.config(:base_url))
      _self_module_or_off -> :ok
    end
  end

  defp probe_http(base_url) do
    options =
      Keyword.merge(
        Ixway.Outbound.status_options() ++ [url: base_url, retry: false],
        Keyword.get(HTTP.config(), :req_options, [])
      )

    case Req.get(options) do
      {:ok, %Req.Response{}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Enqueues one labeling job per eligible turn, oldest ids first for a
  deterministic `limit`, and returns how many were enqueued.

  Duplicate enqueues are harmless by design — the worker's digest-hash memo
  skip makes a repeat job a no-op — so this batches through `insert_all`
  like the derive queue does, rather than paying a per-row unique check.
  """
  @spec backfill(pos_integer() | nil, map() | nil) :: non_neg_integer()
  def backfill(limit \\ nil, authority \\ nil) do
    ids = Eligibility.eligible_turn_ids() |> Enum.sort()
    ids = if limit, do: Enum.take(ids, limit), else: ids

    enqueue_all(Enum.map(ids, &%{"turn_id" => &1}), authority)
  end

  # Postgres caps a statement at 65,535 parameters and an Oban job binds 9, so
  # one unchunked `insert_all` fails outright past ~7,200 jobs — the same
  # defect `Tree.store/2` and `Blocks.Store` already chunk around. It bit here
  # raising the call tier's sampling knob to full coverage: 10,702 selected
  # calls asked for 96,318 parameters and the backfill crashed having enqueued
  # nothing, so the ceiling was on *coverage*, not on the queue. 4,000 rows
  # binds 36,000 — comfortably clear even if Oban gains a column.
  @enqueue_chunk 4_000

  @doc false
  # A seam, so the chunking is testable without seeding a plane large enough
  # to reach the limit through any of the three public backfills.
  @spec enqueue_all([map()], map() | nil) :: non_neg_integer()
  def enqueue_all(args, authority \\ nil) do
    args
    |> Enum.map(&bind_authority(&1, authority))
    |> Enum.map(&Worker.new/1)
    |> Enum.chunk_every(@enqueue_chunk)
    |> Enum.each(&Oban.insert_all/1)

    length(args)
  end

  # Automatic deployment work binds explicit system authority and remains
  # gated by the deployment's extraction opt-ins. Manual maintenance binds the
  # initiating human/session or automation, including an explicit system caller.
  defp bind_authority(args, nil), do: automatic_args(args)

  defp bind_authority(args, authority),
    do: Map.put(args, "authority", authority)

  @doc "Bind explicitly trusted automatic work to this deployment's extraction opt-ins."
  @spec automatic_args(args :: map()) :: %{required(String.t()) => term()}
  def automatic_args(args), do: Map.put(args, "authority", %{"authority_actor_type" => "system"})

  @doc "How many eligible turns exist right now — the task's dry-run answer."
  @spec eligible_count() :: non_neg_integer()
  def eligible_count, do: length(Eligibility.eligible_turn_ids())

  # How long a turn must be quiet before it is labeled (ADR-0039).
  #
  # Not zero, and this is the whole design rather than a tuning choice. A turn
  # is not finished when its boundary is minted: `Digest.load_turn/1` reads
  # every message carrying that `turn_id`, and the assistant reply, the tool
  # calls and their results all arrive on *later* requests. Labeling on birth
  # would describe a turn consisting of one user message, and each subsequent
  # request would change the digest and buy another label — one superseded row
  # per request in the turn (ADR-0035 is what makes that cost legible).
  @default_turn_idle_ms 120_000

  @doc """
  Schedules labeling for turns that just took content (ADR-0039).

  Called by accretion, so labeling follows traffic instead of waiting for
  someone to run `mix ixway.extract`. Each call **reschedules** the turn's job
  to `now + turn_idle_ms`: the worker's `unique` already collapses duplicates
  while a job is incomplete, and `replace` pushes the pending job's scheduled
  time out rather than inserting a second one. A turn spanning twenty requests
  therefore costs one label, taken once it goes quiet.

  Silent when extraction is unconfigured — the rule `mix ixway.extract`
  already follows, because a node that cannot label must not fill the queue
  with jobs that can only snooze.

  Returns the number of turns scheduled.
  """
  @spec schedule_turns(turn_ids :: [Ecto.UUID.t()]) :: non_neg_integer()
  def schedule_turns([]), do: 0

  def schedule_turns(turn_ids) do
    case configured_backend() do
      :off ->
        0

      {:ok, _backend} ->
        turn_ids = Enum.uniq(turn_ids)
        Enum.each(turn_ids, &insert_scheduled/1)

        length(turn_ids)
    end
  end

  # One at a time rather than `insert_all`: uniqueness and `replace` are
  # per-conflict semantics that `Oban.insert_all/1` does not apply. The count
  # here is turns touched by one request, not a backfill's population.
  # `:replace` belongs on `Worker.new/2`, not on `Oban.insert!/2`. It is a
  # virtual field of the job changeset; passed as an insert option it is
  # silently ignored, and the debounce this whole mechanism is named for
  # never happens — the unique conflict finds the existing job and leaves its
  # `scheduled_at` where the *first* request in the turn put it, so the label
  # is taken mid-turn instead of once quiet (ADR-0039). Found while building
  # the classification ladder, which copied the same call and got a test that
  # could see it.
  defp insert_scheduled(turn_id) do
    %{"turn_id" => turn_id}
    |> automatic_args()
    |> Worker.new(schedule_in: div(turn_idle_ms(), 1000), replace: [scheduled: [:scheduled_at]])
    |> Oban.insert!()
  end

  @doc "How long a turn must be quiet before its label is taken (ADR-0039)."
  @spec turn_idle_ms() :: pos_integer()
  def turn_idle_ms, do: HTTP.config() |> Keyword.get(:turn_idle_ms) || @default_turn_idle_ms

  @settle_margin_seconds 5

  @doc """
  How far past a settle boundary to aim, in seconds.

  `Sessions.settled?/2` is a strict `>`, so a job aimed exactly at the
  boundary arrives one tick short of it. Both ends of the debounce clear the
  boundary with this rather than touch it: `schedule_session/1` when it sets
  the timer, and the worker when it snoozes a session that has not settled
  yet.
  """
  @spec settle_margin_seconds() :: pos_integer()
  def settle_margin_seconds, do: @settle_margin_seconds

  @doc """
  Schedules a session's label for the moment it settles (ADR-0041).

  The same debounce as `schedule_turns/1`, one grain up and on ADR-0040's
  window: every request in a conversation pushes the job out, so the last one
  leaves it scheduled for exactly when quiet becomes settled. A session
  becoming labelable is caused by the *absence* of events, which fires no
  callback — this is what notices the crossing without a sweep.

  Gated on the session tier's own switch as well as the backend: sending turn
  summaries and a session's opening line is a second consent decision
  (ADR-0031), not one a configured backend implies.

  Returns 1 when scheduled, 0 when the tier is off.
  """
  @spec schedule_session(session_id :: Ecto.UUID.t() | nil) :: non_neg_integer()
  def schedule_session(nil), do: 0

  def schedule_session(session_id) do
    if session_tier?() and configured_backend() != :off do
      %{"session_id" => session_id}
      |> automatic_args()
      |> Worker.new(
        schedule_in: Sessions.settle_after_seconds() + @settle_margin_seconds,
        replace: [scheduled: [:scheduled_at]]
      )
      |> Oban.insert!()

      1
    else
      0
    end
  end

  @doc """
  Re-schedules the sessions holding these turns after a turn-tier write
  changed what their session digest reads, and returns how many sessions it
  scheduled.

  The session digest renders each turn's label (`activity`, `domain`,
  summary, keywords, work context) and the session's work products. Those
  change without traffic: a turn labeled after its session settled, a turn
  re-anchored to a different label, a label re-written in place, or a work
  product re-pointed at a turn. Accretion only schedules a session when it
  grows, so before this a quiet session in that position kept a stale
  anchor until an operator ran `mix ixway.extract --sessions` — eight such
  sessions on an early deployment audited after a full backfill.

  The same path accretion takes (`schedule_session/1`): its gates, system
  authority, and the worker's `unique` with a replaced `scheduled_at`, so a
  burst of turn writes in one session coalesces into one job, taken a settle
  window after the last write. A job whose digest is unchanged memo-hits at
  zero backend calls. Session labeling writes no turn rows, so it cannot
  trigger itself.
  """
  @spec schedule_sessions_for_turns(turn_ids :: [Ecto.UUID.t()]) :: non_neg_integer()
  def schedule_sessions_for_turns([]), do: 0

  def schedule_sessions_for_turns(turn_ids) do
    if session_tier?() and configured_backend() != :off do
      Repo.all(
        from m in Message,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: m.id in ^Enum.uniq(turn_ids) and not is_nil(a.session_id),
          distinct: true,
          select: type(a.session_id, Ecto.UUID)
      )
      |> Enum.map(&schedule_session/1)
      |> Enum.sum()
    else
      0
    end
  end

  @doc """
  Schedules the calls an accretion just completed, for the criteria that are
  final with the call (ADR-0070).

  Errored and operator-listed are facts about one call: the result block has
  landed, `is_error` is set, and no later request revises either. So these go
  in with no debounce at all — unlike a turn, which is still gathering
  content when its boundary is minted, a completed call is finished.

  The ranking criterion is deliberately not here. It is a session-scoped
  order that keeps moving while the session produces calls, and
  `schedule_session_calls/1` takes it once, when the session settles.

  Silent when extraction is unconfigured, the same rule the other two
  scheduling paths follow. Returns the number of calls scheduled.
  """
  @spec schedule_calls(message_ids :: [Ecto.UUID.t()]) :: non_neg_integer()
  def schedule_calls([]), do: 0

  def schedule_calls(message_ids) do
    case configured_backend() do
      :off -> 0
      {:ok, _backend} -> message_ids |> CallSelection.settled_crossings() |> enqueue_calls()
    end
  end

  @doc """
  Schedules the *ranking* pass for a session, on the same settle window
  `schedule_session/1` uses (ADR-0070).

  A separate job from the session summary's, and gated on the backend alone,
  because the two tiers carry different consent: sending turn summaries and
  an opening line somewhere is the session tier's own opt-in (ADR-0031), and
  the call tier is enabled by a configured backend exactly as the turn tier
  is. Folding this into the summary's job would have made every call label
  wait on `IXWAY_EXTRACT_SESSIONS`.

  Returns 1 when scheduled, 0 when extraction is off.
  """
  @spec schedule_session_calls(session_id :: Ecto.UUID.t() | nil) :: non_neg_integer()
  def schedule_session_calls(nil), do: 0

  def schedule_session_calls(session_id) do
    # Under the `all` policy (ADR-0077) there is no ranking to take: every
    # criterion is a fact about one call, and `schedule_calls/1` answered it
    # when the call's result half landed. Scheduling anyway would wake a
    # session-wide scan, once per settled session, to select nothing.
    case {configured_backend(), CallSelection.ranking_policy?()} do
      {:off, _ranking} ->
        0

      {{:ok, _backend}, false} ->
        0

      {{:ok, _backend}, true} ->
        %{"session_calls_id" => session_id}
        |> automatic_args()
        |> Worker.new(
          schedule_in: Sessions.settle_after_seconds() + @settle_margin_seconds,
          replace: [scheduled: [:scheduled_at]]
        )
        |> Oban.insert!()

        1
    end
  end

  @doc """
  Enqueues one labeling job per threshold-crossing tool call (the
  sampled tier) — the same dup-safe `insert_all` shape as `backfill/1`, with
  the same deterministic oldest-ids-first `limit`.
  """
  @spec backfill_calls(pos_integer() | nil, map() | nil) :: non_neg_integer()
  def backfill_calls(limit \\ nil, authority \\ nil) do
    ids = CallSelection.selected_calls() |> Enum.map(& &1.id)
    ids = if limit, do: Enum.take(ids, limit), else: ids

    enqueue_calls(ids, authority)
  end

  @doc false
  # Every call-tier scheduler speaks in call ids — the two in this module and
  # the settled-session pass in the worker — so the job arg shape is stated
  # once.
  @spec enqueue_calls([Ecto.UUID.t()], map() | nil) :: non_neg_integer()
  def enqueue_calls(call_ids, authority \\ nil),
    do: enqueue_all(Enum.map(call_ids, &%{"tool_call_id" => &1}), authority)

  @doc "How many calls cross the sampling thresholds right now."
  @spec selected_call_count() :: non_neg_integer()
  def selected_call_count, do: length(CallSelection.selected_calls())

  @doc """
  Enqueues one labeling job per **settled** conversational session
  (ADR-0034).

  Live sessions are held back rather than skipped quietly: a session still
  producing turns has no settled answer to "what was this for", and the
  worker re-checks the gate at perform time anyway, so a session that settles
  between enqueue and execution labels rather than being lost.
  """
  @spec backfill_sessions(pos_integer() | nil, map() | nil) :: non_neg_integer()
  def backfill_sessions(limit \\ nil, authority \\ nil) do
    ids = settled_session_ids() |> Enum.sort()
    ids = if limit, do: Enum.take(ids, limit), else: ids

    enqueue_all(Enum.map(ids, &%{"session_id" => &1}), authority)
  end

  @rekey_batch 100

  @doc "How many sessions one re-key sweep enqueues at most."
  @spec rekey_batch() :: pos_integer()
  def rekey_batch, do: @rekey_batch

  @doc """
  Re-keys anchored sessions whose label was taken under an older digest
  format, at most `limit` per call, and returns how many it enqueued.

  The session digest's rendered bytes carry `SessionDigest.version/0` and
  both taxonomy versions, so bumping any of them changes every session's
  memo key at once. Nothing else notices: the session tier labels on settle
  (`schedule_session/1`), and a session that settled before the bump never
  settles again. Without this every such anchor stays stale until an
  operator runs `mix ixway.extract --sessions` — on an early deployment to take
  the v1→v2 change that was 310 sessions, reported stale for days.

  The format is read off the stamped `session_insights` columns, so finding
  the population is one join, not a digest rebuild per session. Each job
  costs one backend call unless its new digest memo-hits, which is the
  expected price of a format change.

  The gates are `schedule_session/1`'s: the session tier's own opt-in and a
  configured backend, with automatic (system) authority, so the worker
  re-checks consent, privacy and the settle gate at perform time.

  Duplicates across nodes: Oban's cron fires on the leader only, and each
  job goes through `Oban.insert/1` under the worker's `unique`, so a
  concurrent manual backfill or a second sweep cannot double a session's
  job. Sessions already carrying an extract job in any state but
  `completed` are skipped: an incomplete one is on its way, and a cancelled
  or discarded one (private, no labeled turns, revoked, retries exhausted)
  would otherwise be re-enqueued every hour to no effect. Those become
  eligible again once Oban's pruner removes the old row.
  """
  @spec rekey_stale_formats(limit :: pos_integer()) :: non_neg_integer()
  def rekey_stale_formats(limit \\ @rekey_batch) do
    if session_tier?() and configured_backend() != :off do
      attempted = session_ids_with_open_or_failed_jobs()

      stale_format_session_ids()
      |> Enum.reject(&MapSet.member?(attempted, &1))
      |> Enum.take(limit)
      |> Enum.count(&insert_unique_session/1)
    else
      0
    end
  end

  @doc """
  Anchored sessions whose label carries a digest or taxonomy version other
  than the current one, in session id order.
  """
  @spec stale_format_session_ids() :: [Ecto.UUID.t()]
  def stale_format_session_ids do
    digest = SessionDigest.version()
    taxonomy = Taxonomy.version()
    session_taxonomy = Taxonomy.session_version()

    Repo.all(
      from ls in LabeledSession,
        join: si in SessionInsight,
        on: si.id == ls.session_insight_id,
        where:
          si.digest_version != ^digest or si.taxonomy_version != ^taxonomy or
            si.session_taxonomy_version != ^session_taxonomy,
        order_by: [asc: ls.session_id],
        select: type(ls.session_id, Ecto.UUID)
    )
  end

  defp insert_unique_session(session_id) do
    %{"session_id" => session_id}
    |> automatic_args()
    |> Worker.new()
    |> Oban.insert()
    |> case do
      {:ok, %Oban.Job{conflict?: false}} -> true
      _conflict_or_error -> false
    end
  end

  defp session_ids_with_open_or_failed_jobs do
    Repo.all(
      from j in "oban_jobs",
        where: j.queue == "extract" and j.state != "completed",
        select: fragment("? ->> 'session_id'", j.args)
    )
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  @doc "How many settled conversational sessions exist right now."
  @spec settled_session_count() :: non_neg_integer()
  def settled_session_count, do: length(settled_session_ids())

  @doc """
  How many distinct session digests among the settled sessions carry no label
  yet — the calls a run would actually make.

  The gap between this and `settled_session_count/0` is the memo's whole
  argument, and the dry run prints both: on an early deployment 235
  settled sessions held 156 distinct digests, so a third of them cost nothing.

  Building every digest is real work (a few seconds for a whole deployment), which is
  why this is the dry run's number and not something a page calls.
  """
  @spec unlabeled_session_digest_count() :: non_neg_integer()
  def unlabeled_session_digest_count do
    settled_session_ids()
    |> Enum.flat_map(fn session_id ->
      case SessionDigest.load_session(session_id) do
        {:ok, loaded} ->
          digest = SessionDigest.build(loaded)
          plan = Decisions.plan("session", session_id, digest)
          [Decisions.memo_hash(digest, plan)]

        {:error, _reason} ->
          []
      end
    end)
    |> Enum.uniq()
    |> Enum.reject(&Repo.get_by(SessionInsight, session_key_hash: &1))
    |> length()
  end

  @doc """
  Settled conversational sessions: those carrying at least one
  labelable-class request, past the idle boundary.

  The class filter is why this is not a bare `Session` query — a deployment
  labeling through the `self` backend opens one session per call, and on an
  early deployment that was 3,354 of 3,798 rows.
  """
  @spec settled_session_ids() :: [Ecto.UUID.t()]
  def settled_session_ids do
    now = DateTime.utc_now()

    Repo.all(
      from s in Session,
        where:
          s.id in subquery(
            from a in Agent,
              join: m in Message,
              on: m.agent_id == a.id,
              join: r in RequestRecord,
              on: r.id == m.first_request_id,
              where: r.request_class not in ^Eligibility.excluded_classes(),
              distinct: true,
              select: a.session_id
          )
    )
    |> Enum.filter(&Sessions.settled?(&1, now))
    |> Enum.map(& &1.id)
  end

  ## Audit invariants (ADR-0015)

  @doc """
  The loop rule, checked against live data: extraction traffic must never be
  in a thread. The suite proves each structural layer in isolation; this
  proves the deployment still honors them — a defect if either fires, since
  flagged traffic that accretes is one query away from labeling itself.
  """
  @spec loop_findings(since :: DateTime.t() | nil) :: [String.t()]
  def loop_findings(since) do
    # Both classes of ixway-originated traffic, extraction and
    # classification escalations, terminate the same loop, so both are held
    # to the same invariant.
    classes = Eligibility.self_traffic_classes()

    in_thread =
      Repo.aggregate(
        from(r in request_scope(since),
          where: r.request_class in ^classes and r.in_thread
        ),
        :count
      )

    accreted =
      Repo.one(
        from m in Message,
          join: r in "gateway_requests",
          on: r.id == m.first_request_id,
          where: r.request_class in ^classes,
          where: ^since_filter(since),
          select: count(m.id, :distinct)
      )

    List.flatten([
      if(in_thread > 0,
        do: [
          "#{in_thread} self-traffic request(s) marked in_thread — the accretion gate broke"
        ],
        else: []
      ),
      if(accreted > 0,
        do: [
          "#{accreted} message(s) accreted from self-traffic request(s) — " <>
            "flagged traffic reached a thread; `mix ixway.reingest --reset-accretion` repairs"
        ],
        else: []
      )
    ])
  end

  @doc """
  Session anchor health (ADR-0034): **every settled session whose digest has
  a label has an anchor row.**

  This is the check ADR-0033 wished it had had. That defect — a label moving
  its single anchor on every memo hit, leaving byte-identical siblings
  reading as unlabeled — shipped green because every invariant was asserted
  against a hand-seeded corpus, where duplicate digests across live turns do
  not arise (ADR-0015). It cost a 43% undercount for a week. The session tier
  has exactly the same shape and 79 of 235 sessions sharing a key, so the
  same check is written here *before* the first live run rather than
  after it.

  Three findings, each a different fact:

  * **Unanchored** — the session's content is labeled but the session does
    not point at the label, *and no job is queued to fix it*. This is the
    ADR-0033 defect at session grain and it should be zero; a labeling pass
    repairs it at no backend cost. The queued-job exclusion is not a
    softening: a backfill in flight has this shape by construction — the
    memo-hit population is precisely "labeled content, not yet anchored" —
    and an audit that flags normal operation gets ignored, which is worse
    than one that says less. Running it during the first real run is what
    surfaced that; a fixture has no queue.
  * **Orphaned** — a label no session anchors. Expected and benign after a
    re-label or a deleted session: content history is allowed to exist.
  * **Stale** — an anchored session whose *current* digest no longer matches
    the label it points at, *and no due job is queued to fix it*: the digest
    format or a taxonomy changed, turns were re-labeled, or the session grew
    after settling. A finding, because only a labeling pass clears it and a
    real backlog of them is a session tier that has stopped describing its
    plane. Turn-label and work-product changes schedule their session
    (`schedule_sessions_for_turns/1`) a settle window out, so one is stale
    here only until that job comes due; the hourly `RekeyWorker` sweep takes
    the format changes (`rekey_stale_formats/1`); `mix ixway.extract
    --sessions` re-keys every kind now.
  * **Never labeled** — a settled session whose digest is labelable (some
    turn carries a label) but whose content has no session label, no anchor
    and no due job. A finding while the session tier is on and a backend is
    configured, because then something should have labeled it. A note
    otherwise: with the tier off or no backend, unlabeled is the honest state
    the operator chose, and flagging it would teach them to skip the line.

  Verifying "unanchored" and "never labeled" means rebuilding every settled
  session's digest — one pass serves both — which is seconds of work over a
  plane; this is an audit path, invoked, not something a page calls.
  """
  @spec session_anchor_findings(since :: DateTime.t() | nil) ::
          [String.t() | {:note, String.t()}]
  def session_anchor_findings(since) do
    anchored = anchored_session_ids()

    queued = queued_session_ids()

    # One digest rebuild per settled session serves every classification.
    %{unanchored: unanchored, stale: stale, never_labeled: never_labeled} =
      settled_session_ids()
      |> Enum.reject(&MapSet.member?(queued, &1))
      |> Enum.reduce(
        %{fresh: 0, private: 0, unanchored: 0, stale: 0, never_labeled: 0},
        fn session_id, counts ->
          case session_digest_bytes(session_id) do
            nil ->
              counts

            digest ->
              kind = classify_session_anchor(session_id, digest, anchored)
              Map.update!(counts, kind, &(&1 + 1))
          end
        end
      )

    orphaned =
      Repo.one(
        from si in scoped(SessionInsight, since),
          left_join: ls in LabeledSession,
          on: ls.session_insight_id == si.id,
          where: is_nil(ls.id),
          select: count(si.id)
      )

    List.flatten([
      if(unanchored > 0,
        do: [
          "#{unanchored} settled session(s) whose content is labeled carry no anchor — " <>
            "the ADR-0033 defect at session grain; `mix ixway.extract --sessions` " <>
            "re-anchors them at zero backend calls"
        ],
        else: []
      ),
      if(stale > 0,
        do: [
          "#{stale} anchored session(s) no longer match the label they point at, with no " <>
            "job due to fix them — while the session tier is on, a turn label or work " <>
            "product change schedules its session a settle window later and the hourly " <>
            "re-key sweep takes digest-format changes; `mix ixway.extract --sessions` " <>
            "re-keys all of them now"
        ],
        else: []
      ),
      never_labeled_finding(never_labeled),
      # A note rather than a flag (ADR-0035): a session label whose session
      # was re-derived or deleted is history, and there is no work anyone
      # could do about it. It stays counted so a number that moves without a
      # re-derive is still visible.
      if(orphaned > 0,
        do: [
          {:note,
           "#{orphaned} session insight row(s) anchor no session — superseded by a re-label " <>
             "or their session was deleted; history is allowed to exist"}
        ],
        else: []
      )
    ])
  end

  defp never_labeled_finding(0), do: []

  defp never_labeled_finding(count) do
    message =
      "#{count} settled session(s) have never been labeled; " <>
        "`mix ixway.extract --sessions` labels them"

    if session_tier?() and configured_backend() != :off,
      do: [message],
      else: [{:note, message <> " once the session tier is on and a backend is configured"}]
  end

  @spec classify_session_anchor(Ecto.UUID.t(), String.t(), %{Ecto.UUID.t() => binary()}) ::
          :fresh | :private | :unanchored | :stale | :never_labeled
  defp classify_session_anchor(session_id, digest, anchored) do
    hash = SessionDigest.hash(digest)

    case Map.fetch(anchored, session_id) do
      :error -> classify_unanchored(session_id, digest)
      {:ok, ^hash} -> :fresh
      {:ok, _other_hash} -> :stale
    end
  end

  # Labeled content with no anchor pointing at it is the ADR-0033 defect;
  # no label at all is a session the tier never reached. Private traffic is
  # never labeled by design, so it is neither.
  defp classify_unanchored(session_id, digest) do
    plan = Decisions.plan("session", session_id, digest)
    memo = Decisions.memo_hash(digest, plan)

    cond do
      Repo.exists?(from si in SessionInsight, where: si.session_key_hash == ^memo) ->
        :unanchored

      Eligibility.private_session?(session_id) ->
        :private

      true ->
        :never_labeled
    end
  end

  # Sessions a run is already going to reach: their anchors are pending, not
  # missing.
  #
  # **Due**, not merely queued (ADR-0041). Accretion parks a job in
  # `scheduled` for the whole settle window, so every recently active session
  # carries one, and counting those would silently disable this check for
  # exactly the sessions where it matters. A job scheduled in the future is a
  # debounce timer; only a due one is evidence something is on its way.
  defp queued_session_ids do
    now = DateTime.utc_now()

    Repo.all(
      from j in "oban_jobs",
        where:
          j.queue == "extract" and
            j.state in ["available", "scheduled", "executing", "retryable"] and
            j.scheduled_at <= ^now,
        select: fragment("? ->> 'session_id'", j.args)
    )
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp anchored_session_ids do
    Repo.all(
      from ls in LabeledSession,
        join: si in SessionInsight,
        on: si.id == ls.session_insight_id,
        select:
          {type(ls.session_id, Ecto.UUID), coalesce(si.source_digest_hash, si.session_key_hash)}
    )
    |> Map.new()
  end

  defp session_digest_bytes(session_id) do
    case SessionDigest.load_session(session_id) do
      {:ok, loaded} -> SessionDigest.build(loaded)
      {:error, _reason} -> nil
    end
  end

  @doc """
  Call anchor health (ADR-0037): **every selected call whose digest has a
  label has an anchor row.**

  The check the call tier did not have, and the absence is why its defect
  survived a full stage. Coverage settled at 10,488 of 10,924 calls and the
  remainder never closed however many times the backfill ran, which reads
  exactly like ordinary sampling sparseness. It was not: 214 of those calls
  shared a digest with a call that had already been labeled, and the label's
  single `tool_call_id` could only name one of them. Nothing in the audit
  could tell the two apart, so nobody looked.

  One finding: **unanchored** — the call's content is labeled but the call
  does not point at the label, *and no job is queued to fix it*. This is the
  ADR-0033 defect at call grain and it should be zero; a labeling pass repairs
  it at no backend cost. The queued-job exclusion is the same one the session
  check makes, for the same reason: a backfill in flight has this shape by
  construction, and an audit that flags normal operation gets ignored.

  Deliberately only that one. `memo_findings/1` already rebuilds every
  anchored call's digest to classify staleness, and already counts the labels
  that anchor nothing — so reporting either here would say the same thing
  twice, which is the failure mode ADR-0035 exists to correct. The session
  check reports its own orphans because nothing else does; this one does not
  because something else already does.

  Verifying "unanchored" means rebuilding the digest of every selected call
  that carries no anchor. On a healthy plane that population is near empty;
  before a first backfill it is every selected call, which is the same work
  that backfill was about to do anyway. Either way this is an audit path,
  invoked, not something a page calls.
  """
  @spec call_anchor_findings(since :: DateTime.t() | nil) :: [String.t()]
  def call_anchor_findings(_since) do
    anchored = anchored_call_ids()
    queued = queued_call_ids()

    unanchored =
      CallSelection.selected_calls()
      |> Enum.map(& &1.id)
      |> Enum.reject(&(MapSet.member?(anchored, &1) or MapSet.member?(queued, &1)))
      |> Enum.count(&labeled_content?/1)

    if unanchored > 0 do
      [
        "#{unanchored} selected call(s) whose content is labeled carry no anchor — " <>
          "the ADR-0033 defect at call grain; `mix ixway.extract` " <>
          "re-anchors them at zero backend calls"
      ]
    else
      []
    end
  end

  # Whether a label already exists for this call's content — the question that
  # separates "labeled, anchor lost" (the defect) from "genuinely not labeled
  # yet" (a backfill's ordinary remainder).
  defp labeled_content?(tool_call_id) do
    case Digest.load_call(tool_call_id) do
      {:ok, call} ->
        hash = call |> Digest.build_call() |> Digest.hash()
        Repo.exists?(from ci in CallInsight, where: ci.digest_hash == ^hash)

      {:error, _reason} ->
        false
    end
  end

  defp anchored_call_ids do
    Repo.all(from lc in LabeledCall, select: type(lc.tool_call_id, Ecto.UUID))
    |> MapSet.new()
  end

  # Calls a run is already going to reach. Their anchors are pending, not
  # missing.
  defp queued_call_ids do
    Repo.all(
      from j in "oban_jobs",
        where:
          j.queue == "extract" and
            j.state in ["available", "scheduled", "executing", "retryable"],
        select: fragment("? ->> 'tool_call_id'", j.args)
    )
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  @doc """
  Memo health: every attached insight row should match its turn's (or
  call's) *current* digest. A mismatch is a superseded label — stale,
  queryable, and reported rather than failed, because history is allowed to
  exist (relabeling replaced it in place under the new hash). Content that is
  no longer retained cannot be verified either way and is counted as such.

  Rows that anchor nothing are split into the two states ADR-0035 says must
  not read alike: **pending re-attachment**, whose digest still matches live
  content and which the next pass re-anchors for free — a flag, because a
  backfill owes work — and **permanently superseded**, which nothing will
  ever anchor again. The second is a note, not a flag. `detail: true` lists
  its members.

  With the ephemeral tier on (ADR-0031, ADR-0072) the second class is also
  where that tier's *ordinary* output lands: it persists a label and no
  anchor by design, because a deployment retaining nothing has no turn row to
  anchor to. The sentence says so rather than calling normal operation
  superseded history — the same reasoning as the queued-job exclusions above.
  That tier's own label coverage is a live counter
  (`ixway_extract_ephemeral_turns_total`) rather than a Postgres fact, for
  precisely the reason the tier exists: nothing was stored to count.
  """
  @spec memo_findings(since :: DateTime.t() | nil, opts :: keyword()) ::
          [String.t() | {:note, String.t()}]
  def memo_findings(since, opts \\ []) do
    turn_memo_findings(since, opts) ++ call_memo_findings(since, opts)
  end

  # One row per *anchor*, not per label (ADR-0033): a label describing several
  # byte-identical turns must be verified against each of them, and a label
  # with no anchor at all is the unattached case. The left join is what makes
  # both true in one pass.
  defp turn_memo_findings(since, opts) do
    rows =
      Repo.all(
        from ti in scoped(TurnInsight, since),
          left_join: lt in LabeledTurn,
          on: lt.turn_insight_id == ti.id,
          select: %{
            turn_id: type(lt.turn_id, Ecto.UUID),
            digest_hash: coalesce(ti.source_digest_hash, ti.digest_hash),
            memo_hash: ti.digest_hash,
            insight_id: type(ti.id, Ecto.UUID)
          }
      )

    {attached, unanchored} = Enum.split_with(rows, & &1.turn_id)

    # A label the ephemeral tier wrote may carry no `labeled_turns` row and is
    # not unattached: its anchor is on the request that closed the turn
    # (ADR-0073). It cannot be *verified* either, because the content it
    # describes was never stored. ADR-0282: that is the tier working, not
    # memo health degrading, so it is its own verdict and a note rather than
    # `:unverifiable`, which keeps meaning content that was stored and expired.
    memory = request_anchored_insights()
    {ephemeral, unattached} = Enum.split_with(unanchored, &MapSet.member?(memory, &1.insight_id))

    memo_report(
      "turn insight",
      Enum.map(attached, &memory_verdict(turn_verdict(&1), &1, memory)) ++
        Enum.map(ephemeral, fn _row -> :memory end),
      classify_unattached(
        Enum.map(unattached, &%{&1 | digest_hash: &1.memo_hash}),
        &live_turn_digests/0
      ),
      opts
    )
  end

  # Memoized per audit run: `turn_memo_findings/2` asks once per unanchored
  # row, and on a no-capture plane that is every label.
  defp request_anchored_insights do
    case Process.get(:ixway_request_anchored_insights) do
      nil ->
        ids =
          Repo.all(from lr in LabeledRequest, select: type(lr.turn_insight_id, Ecto.UUID))
          |> MapSet.new()

        Process.put(:ixway_request_anchored_insights, ids)
        ids

      ids ->
        ids
    end
  end

  # The call insights the ephemeral tier paired with a request (ADR-0279).
  defp request_paired_call_insights do
    Repo.all(from p in LabeledRequestCall, select: type(p.call_insight_id, Ecto.UUID))
    |> MapSet.new()
  end

  # A label made from bytes in memory has no stored content to check by
  # design (ADR-0282), so its `:unverifiable` is `:memory`. Any other verdict
  # stands: a memory label later re-checked against stored content is
  # current or stale like any other.
  defp memory_verdict(:unverifiable, row, memory),
    do: if(MapSet.member?(memory, row.insight_id), do: :memory, else: :unverifiable)

  defp memory_verdict(verdict, _row, _memory), do: verdict

  defp turn_verdict(row) do
    case Digest.load_turn(row.turn_id) do
      {:error, :content_unavailable} ->
        :unverifiable

      {:error, :not_found} ->
        :stale

      {:ok, messages} ->
        candidates =
          messages |> Detectors.detect() |> Detectors.attach_tool_call_ids(row.turn_id)

        current = Digest.hash(Digest.build(messages, candidates))
        if current == row.digest_hash, do: :current, else: :stale
    end
  end

  # One row per *anchor*, not per label, for the same reason as at turn grain
  # (ADR-0037): a label describing several byte-identical calls must be
  # verified against each of them.
  defp call_memo_findings(since, opts) do
    rows =
      Repo.all(
        from ci in scoped(CallInsight, since),
          left_join: lc in LabeledCall,
          on: lc.call_insight_id == ci.id,
          select: %{
            call_id: type(lc.tool_call_id, Ecto.UUID),
            digest_hash: ci.digest_hash,
            insight_id: type(ci.id, Ecto.UUID)
          }
      )

    {attached, unanchored} = Enum.split_with(rows, & &1.call_id)
    memory = request_paired_call_insights()

    # As at turn grain: a memory label with no stored call to pin to is
    # anchored on its request, not unattached.
    {ephemeral, unattached} = Enum.split_with(unanchored, &MapSet.member?(memory, &1.insight_id))

    memo_report(
      "call insight",
      Enum.map(attached, &memory_verdict(call_verdict(&1), &1, memory)) ++
        Enum.map(ephemeral, fn _row -> :memory end),
      classify_unattached(unattached, &live_call_digests/0),
      opts
    )
  end

  defp call_verdict(row) do
    case Digest.load_call(row.call_id) do
      {:error, :content_unavailable} ->
        :unverifiable

      {:error, :not_found} ->
        :stale

      {:ok, call} ->
        if Digest.hash(Digest.build_call(call)) == row.digest_hash,
          do: :current,
          else: :stale
    end
  end

  # Splits the labels that anchor nothing into the two states ADR-0035 says
  # must not be reported identically: **pending**, where the digest still
  # matches live content and the next pass re-anchors it for free, and
  # **permanently superseded**, where no live turn hashes to it any more.
  # Reporting the second as a flag is what trains a reader to ignore the
  # number.
  #
  # The live digest set is built lazily: rebuilding every eligible turn's
  # digest is real work, and on a healthy plane this population is empty.
  defp classify_unattached([], _live), do: %{pending: [], permanent: []}

  defp classify_unattached(rows, live_digests) do
    live = live_digests.()
    {pending, permanent} = Enum.split_with(rows, &MapSet.member?(live, &1.digest_hash))

    %{pending: pending, permanent: permanent}
  end

  defp live_turn_digests do
    Eligibility.eligible_turn_ids()
    |> Enum.flat_map(fn turn_id ->
      case Digest.load_turn(turn_id) do
        {:ok, messages} ->
          candidates = messages |> Detectors.detect() |> Detectors.attach_tool_call_ids(turn_id)
          digest = Digest.build(messages, candidates)
          [Decisions.memo_hash(digest, Decisions.plan("turn", turn_id, digest))]

        {:error, _reason} ->
          []
      end
    end)
    |> MapSet.new()
  end

  defp live_call_digests do
    CallSelection.selected_calls()
    |> Enum.flat_map(fn call ->
      case Digest.load_call(call.id) do
        {:ok, loaded} -> [Digest.hash(Digest.build_call(loaded))]
        {:error, _reason} -> []
      end
    end)
    |> MapSet.new()
  end

  defp memo_report(label, verdicts, unattached, opts) do
    counts = Enum.frequencies(verdicts)

    List.flatten([
      case counts[:stale] do
        nil ->
          []

        stale ->
          [
            "#{stale} #{label} row(s) match no current digest — stale, not deleted; " <>
              "`mix ixway.extract` re-labels the current digests and history stays queryable"
          ]
      end,
      case counts[:unverifiable] do
        nil -> []
        n -> ["#{n} #{label} row(s) reference content no longer retained — memo health partial"]
      end,
      case counts[:memory] do
        nil ->
          []

        n ->
          {:note,
           "#{n} #{label} row(s) were labeled from bytes in memory — the content was never " <>
             "stored, so there is nothing to re-verify (ADR-0282)"}
      end,
      pending_report(label, unattached.pending),
      superseded_report(label, unattached.permanent, opts)
    ])
  end

  defp pending_report(_label, []), do: []

  defp pending_report(label, pending) do
    [
      "#{length(pending)} #{label} row(s) anchor nothing while their digest still matches " <>
        "live content — `mix ixway.extract` re-anchors them at zero backend calls"
    ]
  end

  defp superseded_report(_label, [], _opts), do: []

  defp superseded_report(label, permanent, opts) do
    note =
      {:note,
       "#{length(permanent)} #{label} row(s) describe content no live turn or call carries " <>
         "any more — superseded by a re-derive or a re-label, permanent, and queryable until " <>
         "retention collects them"}

    if opts[:detail] do
      [note | Enum.map(permanent, &{:note, "  #{label} #{&1.insight_id}"})]
    else
      [note]
    end
  end

  defp request_scope(nil), do: from(r in "gateway_requests")
  defp request_scope(since), do: from(r in "gateway_requests", where: r.inserted_at >= ^since)

  defp since_filter(nil), do: true
  defp since_filter(since), do: dynamic([_rm, r], r.inserted_at >= ^since)

  defp scoped(queryable, nil), do: queryable
  defp scoped(queryable, since), do: from(row in queryable, where: row.inserted_at >= ^since)
end
