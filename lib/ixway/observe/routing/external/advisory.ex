defmodule Ixway.Observe.Routing.External.Advisory do
  @moduledoc """
  Refreshes the `External` strategy's advisory verdict off-path, from the
  accreted thread rather than the request path (ADR-0082 decision 4).

  `Ixway.Observe.Accretion` calls `maybe_schedule/1` right beside
  `Ixway.Observe.Extract.schedule_session_calls/1`, at the same settle-time
  hook. Unlike extraction's idle-debounce, this enqueues once per eligible
  settled request that resolved through an intent configured
  `strategy: {Ixway.Gateway.Routing.External, opts}` with
  `call: :advisory` — a fast-moving agentic session needs a fresh verdict for
  its next turn, not its idle turn. Generated request-local session ids are
  excluded because no later request can read a verdict cached beneath one.
  Deliberately no `:replace` debounce here
  (AGENTS.md's documented `Worker.new/2` trap): `:replace` only ever fixes a
  *later* insert's timer, and this worker does not want one fixed — it wants
  every settled request to get its own job. The "don't hammer Switchyard
  every turn" policy lives in `perform/1`'s own rate-limit read instead,
  tunable via `routing.external.advisory_min_interval_ms` without a redeploy.

  ## Namespace: `Ixway.Observe`, not `Ixway.Gateway`

  This worker and `ThreadProjector` beside it touch Postgres and (through
  `Ixway.Security.Redact`) PII-scrubbing — both are background work off the
  request path, and `.reach.exs`'s iron rules forbid exactly that under
  `Ixway.Gateway.*`. Filing them under `Ixway.Observe.Routing.External.*`
  instead needs no policy exception: `Ixway.Observe` bare is in those rules'
  forbidden-caller lists, `Ixway.Observe.*` deliberately is not (see the
  comment above the Postgres rule in `.reach.exs`), and
  `Ixway.Observe.Routing` — the routing audit invariants module — already
  lives in this namespace for the identical reason.

  ## Injected modules

  `Cache` and `Client` are resolved from config/opts and called through
  `apply/3`, so a test can inject its own; real modules slot in without a
  rewrite.

  The target-key join is `Ixway.Gateway.Routing.External.TargetKey.slug/2`
  (ADR-0082 decision 2), called directly — it is a pure function with no
  request-path concern, so reaching it from here is fine under `.reach.exs`.
  """

  use Oban.Worker, queue: :route_advisory, max_attempts: 3

  alias Ixway.Gateway.Routing.External.TargetKey

  import Ecto.Query

  alias Ixway.Gateway.{Fallback, Registry}
  alias Ixway.Observe.Message
  alias Ixway.Observe.Routing.External.ThreadProjector
  alias Ixway.Observe.Routing.Handoff
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @strategy_module Ixway.Gateway.Routing.External
  @default_cache Ixway.Gateway.Routing.External.Cache
  @default_client Ixway.Gateway.Routing.External.Client.HTTP

  @min_interval_setting "routing.external.advisory_min_interval_ms"

  @doc """
  Enqueues one advisory-refresh job for `request`, or does nothing.

  Enqueues only when `request.routing_decision` names an intent that is
  currently configured (`Ixway.Gateway.Registry.intent/1` — the live
  config, not the decision's own recorded snapshot) with strategy
  `{Ixway.Gateway.Routing.External, opts}` and `Keyword.get(opts, :call,
  :advisory) == :advisory`, and only when this request actually accreted new
  content — a request that inherited its whole thread touched no turn and has
  nothing fresher to project. The session id must be client-asserted through
  a header or metadata; generated ids are request-local and cannot serve the
  next turn.

  Returns the number of jobs enqueued (0 or 1), matching the `schedule_*`
  functions beside it in `Ixway.Observe.Extract`.
  """
  @spec maybe_schedule(request :: map()) :: non_neg_integer()
  def maybe_schedule(request) do
    with true <- asserted_session?(request),
         {:ok, intent_name} <- resolved_intent(request),
         {:ok, intent} <- Registry.intent(intent_name),
         {@strategy_module, opts} <- intent.strategy,
         :advisory <- Keyword.get(opts, :call, :advisory),
         turn_id when not is_nil(turn_id) <- latest_touched_turn(request.id) do
      # The client-asserted key, not `derived_session_id`: it is what the
      # router's own `context.session_id` reads at lookup time
      # (`Policy.assignment_key/1`), and what `IntentSessions`' pin already
      # keys on for the identical reason (AGENTS.md: identity falls back to
      # the client's asserted key across a derivation break — compaction, a
      # subagent, a toolset change — where `derived_session_id` cannot
      # promise to reconstruct the same value). Keying this cache by the
      # reconstructed id instead left every advisory read a guaranteed miss.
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
      _no_advisory_intent -> 0
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"session_id" => session_id, "intent" => intent_name, "turn_id" => turn_id} = args
      }) do
    if fresh_enough?(session_id, intent_name) do
      :ok
    else
      refresh(session_id, intent_name, turn_id, args["request_id"])
    end
  end

  defp resolved_intent(%{routing_decision: %{"intent" => intent}}) when is_binary(intent),
    do: {:ok, intent}

  defp resolved_intent(_request), do: :error

  # A generated id exists for one request only, so no later request can read
  # a verdict cached beneath it. Header and metadata ids are client-asserted
  # session identities and survive the next-turn boundary.
  defp asserted_session?(%{session_source: source}),
    do: source in ["client_header", "metadata"]

  defp asserted_session?(request), do: raise(KeyError, key: :session_source, term: request)

  # The message with the highest `seq` this request itself accreted (`Message`
  # is content-addressed and shared, so `first_request_id` names the request
  # that *first* wrote a row, not every request whose thread contains it) —
  # its `turn_id` is the turn this settled request belongs to. A request that
  # inherited its whole thread from its prefix parent minted no new rows and
  # has nothing here.
  defp latest_touched_turn(request_id) do
    Repo.one(
      from m in Message,
        where: m.first_request_id == ^request_id,
        order_by: [desc: m.seq],
        limit: 1,
        select: m.turn_id
    )
  end

  defp fresh_enough?(session_id, intent_name) do
    # Cache is resolved from config (ADR-0082); see the moduledoc.
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    case apply(cache_module(), :lookup, [session_id, intent_name]) do
      {:ok, _target, written_at_ms, _source} ->
        System.monotonic_time(:millisecond) - written_at_ms <
          Settings.value!(@min_interval_setting)

      :none ->
        false
    end
  end

  defp refresh(session_id, intent_name, turn_id, request_id) do
    with {:ok, intent} <- Registry.intent(intent_name),
         {@strategy_module, opts} <- intent.strategy,
         {:ok, messages} <- thread(request_id, turn_id) do
      opts
      |> call_client(intent_name, messages)
      |> apply_decision(intent, session_id, intent_name)
    else
      _no_longer_advisory -> :ok
    end
  end

  # A transport/decision error is a real failure of this refresh, and Oban's
  # own retry/backoff on it is fine and expected. A mapping miss is a
  # different, normal advisory outcome, so it returns :ok rather than
  # propagating.
  defp apply_decision({:ok, decision}, intent, session_id, intent_name) do
    case best_match(decision, Fallback.primary_targets(intent)) do
      {:ok, matched} ->
        # See fresh_enough?/2.
        # credo:disable-for-next-line Credo.Check.Refactor.Apply
        apply(cache_module(), :put, [session_id, intent_name, matched, :advisory])

      :no_match ->
        :ok
    end
  end

  defp apply_decision({:error, reason}, _intent, _session_id, _intent_name), do: {:error, reason}

  # ADR-0283: the open turn settlement projected in memory, else the stored
  # thread. A job queued before request ids were recorded reads storage.
  defp thread(nil, turn_id), do: ThreadProjector.project(turn_id)

  defp thread(request_id, turn_id) do
    case Handoff.fetch(request_id, :thread) do
      {:ok, {:ok, messages}} -> {:ok, messages}
      {:ok, _unreadable} -> {:error, :content_unavailable}
      :miss -> ThreadProjector.project(turn_id)
    end
  end

  defp request_id(<<_::binary-16>> = raw), do: Ecto.UUID.load!(raw)
  defp request_id(id), do: id

  defp call_client(opts, intent_name, messages) do
    client = Keyword.get(opts, :client, @default_client)
    route_id = Keyword.get(opts, :route_id, intent_name)
    request_body = %{"model" => route_id, "messages" => messages}

    # `ThreadProjector` always builds Anthropic-content-block-shaped messages
    # regardless of the settled request's own ingress dialect (unlike inline
    # mode, which ships the live `parsed_body` verbatim and so needs the
    # `External` strategy's dialect → Switchyard `input_format` mapping,
    # ADR-0082 decisions 1/7) — so the format declared here is pinned to that
    # one shape rather than derived per request.
    # Client is resolved from config (ADR-0082); see the moduledoc.
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(client, :decide, [:anthropic_messages, request_body, opts])
  end

  defp best_match(%{selected: selected} = decision, targets) do
    fallbacks = decision |> Map.get(:fallbacks, []) |> List.wrap()

    Enum.find_value([selected | fallbacks], :no_match, fn candidate ->
      case match_target(target_key(candidate), targets) do
        {:ok, matched} -> {:ok, matched}
        :no_match -> nil
      end
    end)
  end

  defp best_match(_decision, _targets), do: :no_match

  defp target_key(%{target: target}), do: target
  defp target_key(_candidate), do: nil

  defp match_target(nil, _targets), do: :no_match

  defp match_target(target_key, targets) do
    case Enum.find(targets, fn t -> TargetKey.slug(t.backend, t.model) == target_key end) do
      nil -> :no_match
      matched -> {:ok, matched}
    end
  end

  defp cache_module do
    Application.get_env(:ixway, __MODULE__, [])[:cache] || @default_cache
  end
end
