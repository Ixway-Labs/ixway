defmodule Ixway.Gateway.Routing.Strategy do
  @moduledoc """
  The build-time swap for intent candidate ordering.

  `Ixway.Gateway.Router` assembles the surviving, already-filtered candidate
  list and an on-path feature bundle, then asks one strategy — selected per
  intent as `strategy: {Module, opts}` — to reorder it. The default is
  `Ixway.Gateway.Routing.Declared`, which is today's behaviour: the operator's
  declared order, unchanged.

  ## What a strategy may do

  **Reorder, and nothing else.** The returned list must be a permutation of
  the `candidates` it was given. It can never add a candidate a hard filter
  excluded — hard constraints filter, scores only order (ADR-0053) — and it
  can never drop one, because dropping is a filter wearing a ranking's coat.
  A return that is not a permutation is a fallback, recorded as one.

  It must also **never surface a single session quality score** (ADR-0034).
  A strategy's replay may carry per-target scores for the ordering it made;
  it may not publish a scalar verdict on how well a session is going.

  ## What a strategy may read

  Everything in `t:context/0` is on-path: ETS reads the router already makes,
  or bytes the client just sent. Nothing in it came from Postgres and nothing
  in it came from an `Nx.Serving` — a strategy lives under `Ixway.Gateway.*`
  and both iron rules (`.reach.exs`, `IntelIronRuleTest`) apply to it
  unchanged. `parsed_body` is the decoded request body, for strategies that
  walk tool-result history; it is never recorded.

  `key_role` is the authenticating key's ixway role, or `nil` for an ordinary
  client key. A strategy that reaches a model through ixway's own front door
  reads it to refuse to rank that call: the loopback request is a proxied
  request like any other, and a strategy that ranked its own judge would
  recurse (ADR-0089).

  `task_signals` is what the plug states about the request's task, bounded
  and content-free: the `x-ixway-task` header's parsed label (never its raw
  value) and whether an agent other than the main one sent it
  (`Ixway.Gateway.Routing.TaskIntent.signals/4`). Advisory: it reorders
  eligible candidates and grants nothing. It also says whether the key is
  private, and carries the key and request id a blocking judge call is
  budgeted and ledgered against; a replay never records either.

  `preview` is true when the decision is a preview or quote, which must
  resolve without paid work: a strategy that can call a judge while the
  client waits does not call one then. `project_id` is the key's project.

  `prices` is a **zero-arity function, not a map**: call it only if you rank
  on price, because it resolves every candidate's two rates. A strategy that
  ranks on signals or fleet state — which is every strategy shipped so far —
  leaves it unforced and the request pays nothing for it.

  ## What it returns

  `{:ranked, candidates, replay}` or `:fallback`. The replay map is recorded
  on the decision and must be JSON-safe — it is what
  `mix ixway.routing.eval` will replay a strategy against offline, so a term
  that does not survive `Jason.encode/1` is a lost experiment:

      %{
        strategy: "declared",             # short name or "Elixir.Module"
        version: 1,                       # whatever identifies this ranking's rules
        feature_values: %{},              # what the strategy actually read
        scores: [%{target: target, score: 1.0}],
        verdict: :declared_order,
        fallback: nil                     # or the reason it declined
      }

  A replay that decided may also name a `pin_scope`: a bounded label
  (`Ixway.Gateway.Routing.TaskIntent`'s task) that partitions the session
  pin. Under `mode: :enforce` the router then keys the pin on
  `{session, intent, pin_scope}` instead of `{session, intent}`, so a
  session holds one pin per scope. Absent, nil, a fallback replay, or shadow
  mode: the ordinary pin, unchanged.

  ## It is a boundary

  The router wraps the call: a strategy that raises, exits, throws, returns a
  non-permutation, or returns anything else leaves declared order in force and
  records the reason. A strategy bug is never a 500 on a proxied request.
  """

  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.RoutingDecision

  @typedoc "Per-mega-token rates for one candidate, or nil where the pair is unpriced."
  @type price :: %{input_per_mtok: Decimal.t(), output_per_mtok: Decimal.t()}

  @typedoc "The request's shape, as the plug measured it before dispatch."
  @type request :: %{
          optional(:priority) => :critical | :interactive | :batch,
          input_tokens: non_neg_integer(),
          max_output_tokens: non_neg_integer(),
          tool_count: non_neg_integer(),
          message_count: non_neg_integer(),
          input_bytes: non_neg_integer()
        }

  @type context :: %{
          requested_model: String.t(),
          intent: Intent.t(),
          constraints: map(),
          dialect: atom() | nil,
          session_id: String.t() | nil,
          key_role: String.t() | nil,
          virtual_key_id: String.t() | nil,
          request: request(),
          parsed_body: map() | nil,
          candidate_states: [map()],
          task_signals: map() | nil,
          preview: boolean(),
          project_id: String.t() | nil,
          prices: (-> %{RoutingDecision.target() => price() | nil})
        }

  @type replay :: %{
          strategy: String.t(),
          version: term(),
          feature_values: map(),
          scores: [%{target: RoutingDecision.target(), score: number()}],
          verdict: term(),
          fallback: nil | term()
        }

  @callback rank(
              context :: context(),
              candidates :: [RoutingDecision.target()],
              opts :: keyword()
            ) ::
              {:ranked, [RoutingDecision.target()], replay :: map()} | :fallback

  @doc """
  Checks the opts an intent declared for this strategy, at intent load.

  Optional. A strategy that exports it is asked once, when
  `Ixway.Gateway.Intent.from_config!/1` builds the intent, and an `{:error,
  message}` raises there — fail-closed at boot like every other routing
  constraint, because opts that cannot configure a ranking are a
  misconfiguration rather than something to discover on a request. The
  request-time fallback exists for a strategy that ranks *badly*, not for one
  that was never configured.
  """
  @callback validate_opts(opts :: keyword()) :: :ok | {:error, String.t()}

  @doc """
  Checks the opts against the intent's primary targets (its targets less any
  reserve fallback), at intent load, after `validate_opts/1` passed.

  Optional. For a strategy whose opts name targets of their own, which must
  be the profile's: a target outside the pool could never be a candidate,
  and naming one is a misconfiguration refused at boot.
  """
  @callback validate_targets(targets :: [RoutingDecision.target()], opts :: keyword()) ::
              :ok | {:error, String.t()}

  @doc """
  Re-derives a ranking from the replay map this strategy recorded on an
  earlier decision (ADR-0085 decision 1).

  Optional. `mix ixway.routing.eval` replays recorded decisions offline, and
  the context it can reconstruct from a settled request is incomplete on
  purpose — `parsed_body` is never recorded, so it is `nil` there. A strategy
  that ranks on the body exports this and re-runs its scorer from the
  feature values it wrote down; one that does not is called through
  `rank/3` with the reconstructed context. `recorded` is exactly the map the
  strategy returned from `rank/3` on the decision under evaluation, JSON
  round-tripped (string keys, no atoms), and `opts` are whatever the
  evaluator was asked to try — a threshold sweep passes a different
  `confidence_threshold` on every run.

  The contract that makes the evaluator honest: **`replay/4` over your own
  `rank/3` replay, under the same opts, reproduces the same verdict.** A
  strategy whose ranking came from something not on the record — an
  external service, a table since rebuilt — answers `:fallback` and the
  report counts it rather than hides it.
  """
  @callback replay(
              recorded :: map(),
              context :: context(),
              candidates :: [RoutingDecision.target()],
              opts :: keyword()
            ) ::
              {:ranked, [RoutingDecision.target()], replay :: map()} | :fallback

  @typedoc """
  One option as an editor draws it (ADR-0249 consequences).

  `default` is the value as the topology document spells it (a string for
  an enum or class, a number for a bound), or `nil` for a required option
  with no default. `type` is the control: `:class` (Light, Standard,
  Frontier), `{:enum, [{label, value}]}`, `{:number, min, max}`,
  `{:integer, min, max}`, `:text`, `:judge` (a System One judge
  connection's name), or `:tasks` (`Ixway.Gateway.Routing.TaskIntent`'s
  list of task lanes, edited as JSON until it has a control of its own).
  """
  @type option :: %{
          required(:key) => atom(),
          required(:label) => String.t(),
          required(:type) =>
            :class
            | :text
            | :judge
            | :tasks
            | {:enum, [{String.t(), String.t()}]}
            | {:number, number(), number()}
            | {:integer, integer(), integer()},
          required(:default) => term(),
          optional(:required) => boolean(),
          optional(:choice_help) => %{String.t() => String.t()}
        }

  @doc """
  The options an operator sets for this strategy, for the profile editor's
  generated form.

  Optional; a strategy with no tunables exports nothing. It describes the
  same options `validate_opts/1` checks, never more, and
  `Ixway.Gateway.Routing.CatalogTest` holds the two together. A test seam
  such as `:client` is left out: the editor keeps whatever value the
  document already carries for an option it does not draw.
  """
  @callback options() :: [option()]

  @optional_callbacks validate_opts: 1, validate_targets: 2, replay: 4, options: 0
end
