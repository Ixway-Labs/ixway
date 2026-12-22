defmodule Ixway.Observe.Routing.Classifier.Advisory do
  @moduledoc """
  Runs the classifier's judge off the request path and caches its forecast
  (ADR-0089 decision 3 — "`:deferred` is ADR-0082's advisory mechanism
  unchanged").

  `Ixway.Observe.Accretion` calls `maybe_schedule/1` beside
  `Ixway.Observe.Routing.External.Advisory.maybe_schedule/1`, at the same
  settle-time hook, and this enqueues on the same `route_advisory` queue —
  one job per settled request that resolved through an intent configured
  `strategy: {Ixway.Gateway.Routing.Classifier, opts}` with `call: :deferred`.

  Keyed by the **client-asserted** `request.session_id`, never
  `derived_session_id`. That is what the strategy reads at lookup time —
  the plug passes it as the router's `session_id`, through
  `Ixway.Gateway.Policy`'s assignment key — and what
  `Ixway.Gateway.IntentSessions` pins by, for the reason AGENTS.md gives:
  across a derivation break — compaction, a subagent, a toolset change —
  identity falls back to the client's asserted key and the reconstructed id
  cannot promise the same value. ADR-0082's own evidence section records what
  keying an advisory cache by the derived id costs: every read a guaranteed
  miss, with every job completing green.

  ## One forecast per session, not one per turn

  `perform/1` no-ops when the cache already holds a successful forecast for
  this `(session_id, intent)`. This is the one place `:deferred` diverges from
  ADR-0082 decision 4's advisory, which refreshes every settled turn behind a
  rate limit: ADR-0089 decision 4 makes the classifier's verdict **a
  session's**, not a turn's, and pays for it once — that is what makes the
  mode affordable, and a per-turn refresh would spend a judge call on every
  turn to re-forecast a task that has not changed. A *failed* forecast is not
  a forecast, so the next settled turn retries it and a transient judge
  failure heals on its own.

  ## Namespace

  `Ixway.Observe`, not `Ixway.Gateway`, for the reason
  `Ixway.Observe.Routing.External.Advisory` states: this worker and
  `AskProjector` beside it read Postgres and scrub PII, and `.reach.exs`'s
  iron rules forbid exactly that under `Ixway.Gateway.*`. No policy exception
  is needed — `Ixway.Observe` bare is in those rules' forbidden-caller lists,
  `Ixway.Observe.*` deliberately is not.
  """

  use Oban.Worker, queue: :route_advisory, max_attempts: 3

  import Ecto.Query

  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Routing.Classifier
  alias Ixway.Observe.Message
  alias Ixway.Observe.Routing.Classifier.AskProjector
  alias Ixway.Observe.Routing.Handoff
  alias Ixway.Repo

  @strategy_module Ixway.Gateway.Routing.Classifier
  @default_cache Ixway.Gateway.Routing.Classifier.Cache

  @doc """
  Enqueues one deferred-forecast job for `request`, or does nothing.

  Enqueues only when `request.routing_decision` names an intent that is
  *currently* configured (`Ixway.Gateway.Registry.intent/1` — the live config,
  not the decision's own recorded snapshot) with the classifier strategy in
  `call: :deferred`, and only when this request actually accreted new content:
  a request that inherited its whole thread touched no turn and has nothing
  fresher to project.

  Returns the number of jobs enqueued (0 or 1), matching the `schedule_*`
  functions beside it in `Ixway.Observe.Extract`.
  """
  @spec maybe_schedule(request :: map()) :: non_neg_integer()
  def maybe_schedule(request) do
    with true <- asserted_session?(request),
         {:ok, intent_name} <- resolved_intent(request),
         {:ok, intent} <- Registry.intent(intent_name),
         {@strategy_module, opts} <- intent.strategy,
         :deferred <- Keyword.get(opts, :call, :deferred),
         turn_id when not is_nil(turn_id) <- latest_touched_turn(request.id) do
      %{
        "session_id" => request.session_id,
        "intent" => intent_name,
        "turn_id" => turn_id,
        "request_id" => request_id(request.id)
      }
      |> new()
      |> Oban.insert!()

      1
    else
      _no_deferred_classifier_intent -> 0
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"session_id" => session_id, "intent" => intent_name, "turn_id" => turn_id} = args
      }) do
    if already_forecast?(session_id, intent_name) do
      :ok
    else
      refresh(session_id, intent_name, turn_id, args["request_id"])
    end
  end

  defp resolved_intent(%{routing_decision: %{"intent" => intent}}) when is_binary(intent),
    do: {:ok, intent}

  defp resolved_intent(_request), do: :error

  # Generated ids exist for one request only. The strategy deliberately
  # refuses to treat them as session identity, so a job under one can never
  # become a verdict a later request reads. Metadata and header identities
  # are both client-asserted and survive that boundary.
  defp asserted_session?(%{session_source: source}),
    do: source in ["client_header", "metadata"]

  defp asserted_session?(request), do: raise(KeyError, key: :session_source, term: request)

  # The message with the highest `seq` this request itself accreted, and so
  # the turn it settled into. Same query, same reasoning, as the External
  # advisory's: `Message` is content-addressed and shared, so
  # `first_request_id` names the request that *first* wrote a row.
  defp latest_touched_turn(request_id) do
    Repo.one(
      from m in Message,
        where: m.first_request_id == ^request_id,
        order_by: [desc: m.seq],
        limit: 1,
        select: m.turn_id
    )
  end

  defp already_forecast?(session_id, intent_name) do
    match?({:ok, {:ok, _p_solve}, _written_at, _source}, cache().lookup(session_id, intent_name))
  end

  defp refresh(session_id, intent_name, turn_id, request_id) do
    with {:ok, intent} <- Registry.intent(intent_name),
         {@strategy_module, opts} <- intent.strategy,
         {:ok, documents} <- Classifier.documents(opts),
         {:ok, ask} <- ask(request_id, turn_id) do
      opts
      |> call_judge(ask, documents)
      |> write(session_id, intent_name)
    else
      # No longer a classifier intent, its prompt files are not loaded, or the
      # turn has nothing to project. None of those is this job failing; there
      # is simply nothing to forecast, and Oban retrying would not change it.
      _nothing_to_forecast -> :ok
    end
  end

  # ADR-0283: the ask settlement projected in memory, else the stored thread.
  # A job queued before request ids were recorded reads storage.
  defp ask(nil, turn_id), do: AskProjector.project(turn_id)

  defp ask(request_id, turn_id) do
    case Handoff.fetch(request_id, :ask) do
      {:ok, {:ok, ask}} -> {:ok, ask}
      {:ok, _unreadable} -> {:error, :content_unavailable}
      :miss -> AskProjector.project(turn_id)
    end
  end

  defp request_id(<<_::binary-16>> = raw), do: Ecto.UUID.load!(raw)
  defp request_id(id), do: id

  defp call_judge(opts, ask, documents) do
    client =
      case Keyword.get(opts, :client, Ixway.Gateway.Routing.Classifier.Client.Loopback) do
        Ixway.Gateway.Routing.Classifier.Client.Loopback ->
          Ixway.Observe.Routing.Classifier.Client

        custom ->
          custom
      end

    judge_opts =
      opts
      |> Keyword.put(:prompt, documents.prompt)
      |> Keyword.put(:card, documents.card)
      |> Keyword.put(:timeout_ms, Classifier.timeout_ms(:deferred))

    client.forecast(ask, judge_opts)
  end

  # A successful forecast is cached and the job succeeds. A failed one is
  # cached too — the strategy reads it back as the recorded fallback reason it
  # already had — and the job *also* reports the error, so Oban's own retry
  # and backoff apply and a transient judge failure gets another go rather
  # than freezing a session's verdict at "the judge was down once".
  defp write({:ok, %{p_solve: p_solve}}, session_id, intent_name) do
    cache().put(session_id, intent_name, {:ok, p_solve}, :deferred)
    :ok
  end

  defp write({:error, reason}, session_id, intent_name) do
    cache().put(session_id, intent_name, {:error, reason}, :deferred)
    {:error, reason}
  end

  defp cache, do: Application.get_env(:ixway, __MODULE__, [])[:cache] || @default_cache
end
