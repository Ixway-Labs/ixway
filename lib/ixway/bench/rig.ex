defmodule Ixway.Bench.Rig do
  @moduledoc """
  Shared plumbing for `mix bench.*`: a stub provider and the bench gateway
  wired to it, with the observe pipeline swapped for a no-op handler so a
  hot-path lane never measures Postgres writes on its behalf.

  ## Lanes, and what each one's ceiling actually claims

  Every lane below is a *configuration*, and its ceiling is a property of that
  configuration over one fixture — never of the feature in general. Read the
  lanes against each other rather than against one another's numbers.

  | Lane | Measures | Against |
  |---|---|---|
  | passthrough | the proxy with nothing armed | the stub provider |
  | `shaped_*` | a body **mutation** — the warm path after one cold fold | the same gateway, unshaped |
  | `routed_*` | a **decision** made in this VM by `Routing.Stage` | the same body through an explicit model |
  | `routed_external_*` | a decision made over a **socket** by `Routing.External` | `Ixway.Bench.Switchyard`, a 2ms stub |
  | `stored_*` | a Responses continuation: the stored-state ownership **lookup and write** | the stub provider |
  | `classified_*` | a decision made by a **model** through `Routing.Classifier` | a deterministic judge on the stub provider |

  Three rules hold across all of them, and getting any one wrong produces a
  full table of numbers for something else entirely:

  **The dispatched target is the discriminator, never `reason: :strategy`.**
  The router records `:strategy` on every enforced decision, including one
  ranked back onto declared order (ADR-0081 decision 4). So each lane declares
  its tiers in the order that makes an enforced ranking *move* the head — the
  capable tier first where the fixture verdicts `:efficient` (routed,
  classified), the efficient tier first where the stub always selects frontier
  (routed_external). Declared the other way round, a lane whose strategy
  silently stopped running would dispatch the same target as one that ran.

  **Enforce, not shadow.** Shadow computes the ranking and dispatches declared
  order, so it cannot tell a strategy that ran from one that returned
  `:fallback`.

  **Nothing may memoize the thing being measured.** The routed lane sets
  `pin: false`, or the session pin would move the first-chosen target to the
  head of every later request. The classified lane sends a *distinct session
  id per request*, or ADR-0089 decision 4's once-per-session cache would make
  every request after the first a memory read.

  ## Arming is done through the environment, on purpose

  `IXWAY_SHAPING*` and `IXWAY_ROUTING_CLASSIFIER_ON_PATH` are set by
  `start!/2` in this VM alone and restored by `stop!/2`. The environment layer
  is the only one that can arm an unproven lossy family — the store layer is
  quality-gated (`Ixway.Shape.Quality.cleared?/1`) — and a bench run must
  never write the operator's own settings store.

  ## What the stub latencies are and are not

  `@switchyard_latency_ms` and `@judge_latency_ms` are both 2ms on purpose, so
  `external_routing_p50` and `classifier_routing_p50` are directly comparable:
  two routing decisions that leave ixway, each charged an identical constant
  for the part that is not ixway, so the difference between them *is* ixway.
  Neither is a claim about what a real Switchyard or a real judge costs — an
  operator's own measurement is the only number for that, and ADR-0089 puts an
  independent read of an escalation judge near 700ms per turn. A run prints
  both constants beside its numbers so no one reads a ceiling as a price.
  """

  alias Ixway.Bench.{Profile, Regression, Server, StoredLane, StubProvider, Switchyard}
  alias Ixway.Dialect.Json
  alias Ixway.Gateway.{Key, KeyCache, Keys, Registry, Router}
  alias Ixway.Gateway.Routing.{Classifier, External}
  alias Ixway.Gateway.Routing.Classifier.Client.Loopback, as: JudgeLoopback
  alias Ixway.Gateway.Routing.External.{Client, TargetKey}
  alias Ixway.Gateway.Routing.Stage
  alias Ixway.Observe.Pipeline.Producer
  alias Ixway.Shape
  alias Ixway.Shape.{Cache, Originals, Sessions}

  @model "claude-bench-overhead"

  # Benchmark-only credentials live in local ETS with no Postgres row. The
  # ten-second keepalive renews their local authority before the sixty-second
  # lease expires, so a multi-minute ramp retains its synthetic credentials
  # without writing throwaway keys into the operator's database. The normal
  # fifteen-second reconciliation preserves these separately managed entries.
  @keepalive_interval_ms 10_000

  # The policy names the lane's arm so `Regression`'s `:shape_stall` seed can
  # target it; `IXWAY_SHAPING` is what actually arms shaping. The session id is
  # asserted because a generated-id session is always passthrough, and one
  # fixed id keeps the whole run inside a single sticky arm.
  #
  # The fold is paid cold once per run (~11ms against a 20ms deadline, so a
  # loaded box kills it and the run says so) and the memo serves the rest —
  # `shaped_*` gates the warm path, not the fold. See "Lanes" above.
  @shaped_policy_id :bench_shaped
  @shaped_policy Atom.to_string(@shaped_policy_id)
  @shaped_session "bench-shaped-session"

  # A real redacted Claude Code turn, not a synthetic body: 26 messages, 71
  # tool definitions, six tool_result blocks of 2,399 / 3,798 / 5,499 /
  # 349 / 7,198 / 8,999 bytes. All six classify `:text`, so no *lossless*
  # family is applicable however the allowlist is set; the five past
  # `extractive_text`'s 1,024-byte floor are what this lane folds. The
  # heaviest tool_result-carrying request in the fixture corpus
  # (`test/support/fixtures/sessions/README.md`).
  @shaped_fixture "test/support/fixtures/sessions/cc-2.1.332-content-bridge/015.request.json"

  # The switch, the lossy family the lane folds with, and the retrieval channel
  # without which no lossy family is offered at all (`Shape.decision/3`).
  @shaped_env [
    {"IXWAY_SHAPING", "true"},
    {"IXWAY_SHAPING_FAMILIES", "extractive_text"},
    {"IXWAY_SHAPING_RETRIEVAL", "true"}
  ]

  # A judge call on the request path is the operator's decision (ADR-0089
  # decision 5): with this false, an intent declaring `call: :blocking` is
  # refused at intent load and `rank/3` stands aside per request.
  @classified_env [{"IXWAY_ROUTING_CLASSIFIER_ON_PATH", "true"}]

  # The routed lane (ADR-0081 decision 7). Tier order, `pin: false` and
  # `mode: :enforce` are explained under "Lanes" above. Both arms also carry a
  # `shape: false` policy: the rig arms shaping process-wide and this fixture's
  # `metadata.user_id` names a session, so without the opt-out `routed_*` would
  # be gating a fold it does not name.
  @routed_intent "ixway/bench-auto"
  @routed_capable_backend "bench-frontier"
  @routed_capable_model "claude-bench-frontier"
  @routed_efficient_backend "bench-standard"
  @routed_efficient_model "claude-bench-standard"
  @routed_strategy_opts [capable: :frontier, efficient: :standard, confidence_threshold: 0.5]

  @routed_policy_id :bench_routed
  @routed_policy Atom.to_string(@routed_policy_id)
  @routed_session "bench-routed-session"
  @unrouted_session "bench-unrouted-session"

  # Every capability the plug can infer from a body, on both tiers: the filter
  # is fail-closed, so a tier dropped for a capability this fixture carries
  # would collapse the pool and leave the strategy nothing to rank.
  @routed_capabilities [:completion, :tools, :vision, :thinking, :audio]

  # The routed_external lane (ADR-0082 decision 7): `call: :inline` only —
  # `:advisory`, the default, is one ETS read and has no lane.
  #
  # `client: Client.HTTP` is load-bearing. `Client.Stub` would make the lane
  # cheap and meaningless: the finding *is* what the encode, the redaction pass
  # over a 400KB body, the round trip, the decode and the target-key join cost,
  # and the stub client skips four of those five.
  @routed_external_intent "ixway/bench-external"
  @routed_external_route_id "switchyard/bench"
  @routed_external_session "bench-routed-external-session"

  @routed_external_strategy_opts [
    client: Client.HTTP,
    capable: :frontier,
    efficient: :standard,
    call: :inline,
    route_id: @routed_external_route_id
  ]

  # The classified lane (ADR-0089 decision 5): `call: :blocking` only, which
  # puts a judge call inside `rank/3` on a session's first request.
  # `requested_tier: :hint` (legal only under `:enforce`) keeps a
  # requested-class floor from becoming a second ranking rule the ceiling
  # cannot see. Tier order and the per-request session id are under "Lanes".
  #
  # The strategy uses the shipped `Classifier.Client.Loopback`, so CI exercises
  # the production encode, auth, gateway, dispatch and decode path over a real
  # socket against a deterministic judge on the local StubProvider.
  @classified_intent "ixway/bench-classified"
  @classified_judge_model "claude-bench-judge"
  @classified_session_prefix "bench-classified-session-"
  @classified_p_solve 0.9
  @classified_prompt_file "priv/routing/classifier/prompt.md"
  @classified_card_file "priv/routing/classifier/card.md"

  # Deliberately the same constant the stub Switchyard's hop uses; see "What
  # the stub latencies are and are not" above.
  @judge_latency_ms 2

  # The `:classifier_stall` seed, at the 50ms every other stall seed uses:
  # unambiguous against a single-digit ceiling, and far under
  # `timeout_ms(:blocking)`, so a red run measures a slow judge rather than a
  # client timeout's fallback path.
  @judge_stall_ms 50

  @classified_judge_calls_key {__MODULE__, :classified_judge_calls}

  @type t :: %{
          stub_url: String.t(),
          switchyard_url: String.t(),
          switchyard_latency_ms: pos_integer(),
          judge_latency_ms: pos_integer(),
          gateway_url: String.t(),
          token: String.t(),
          key_id: String.t(),
          keepalive: pid(),
          routing_key_id: String.t()
        }

  @doc "The model name every bench request is minted for and every bench backend registers."
  @spec model() :: String.t()
  def model, do: @model

  @doc """
  The gateway configuration `start!/2` installs, as a keyword list.

  Public so `Ixway.Bench.RigTest` can install exactly what a run installs and
  assert on the intent the routed lane addresses — a lane whose intent had
  quietly lost a tier, its enforce mode or its unpinned session would still
  produce numbers, and they would be numbers for something else.

  `regression` reaches only the routed intent's strategy: `:router_stall`
  swaps `Ixway.Gateway.Routing.Stage` for the harness strategy that stalls in
  front of it (`Ixway.Bench.Regression.routed_strategy/2`). Every other seed
  is applied by `Ixway.Bench.Server` instead and leaves this untouched —
  including `:external_stall`, which lives in the stub Switchyard's own sleep,
  and `:classifier_stall`, which lives in StubProvider's deterministic judge
  response. Neither changes the intent configuration.

  **Raises unless `IXWAY_ROUTING_CLASSIFIER_ON_PATH` is armed.** The
  classified intent declares `call: :blocking`, and
  `Ixway.Gateway.Routing.Classifier` refuses that at intent load while
  `routing.classifier.on_path` is false (ADR-0089 decision 5) — so an
  unconsented lane fails to arm here, loudly, naming the setting, rather than
  loading a declined strategy and filling the table with declared-order
  numbers. `start!/2` sets it before it reloads the registry;
  `Ixway.Bench.RigTest` covers both directions.
  """
  @spec gateway_config(stub_url :: String.t(), Regression.seed() | nil) :: keyword()
  def gateway_config(stub_url, regression) do
    [
      backends: [
        %{
          id: "bench",
          dialect: :anthropic,
          engine: :ollama,
          base_url: stub_url,
          auth: :none,
          models: [@model, @classified_judge_model],
          priority: 10
        },
        %{
          id: @routed_efficient_backend,
          dialect: :anthropic,
          engine: :ollama,
          base_url: stub_url,
          auth: :none,
          models: [@routed_efficient_model],
          priority: 20
        },
        %{
          id: @routed_capable_backend,
          dialect: :anthropic,
          engine: :ollama,
          base_url: stub_url,
          auth: :none,
          models: [@routed_capable_model],
          priority: 30
        },
        StoredLane.backend(stub_url)
      ],
      aliases: [],
      intents: [
        %{
          name: @routed_intent,
          capability: :standard,
          targets: [
            # Capable first — see the comment on the routed constants: the
            # fixture's verdict is `:efficient`, so this order is what makes
            # an enforced ranking observably different from declared order.
            %{backend: @routed_capable_backend, model: @routed_capable_model},
            %{backend: @routed_efficient_backend, model: @routed_efficient_model}
          ],
          strategy: Regression.routed_strategy(regression, {Stage, @routed_strategy_opts}),
          mode: :enforce,
          pin: false
        },
        %{
          name: @routed_external_intent,
          capability: :standard,
          targets: [
            # Efficient first — the mirror image of the routed intent above,
            # because the stub always selects the frontier target. See the
            # comment on the routed_external constants.
            %{backend: @routed_efficient_backend, model: @routed_efficient_model},
            %{backend: @routed_capable_backend, model: @routed_capable_model}
          ],
          strategy: {External, @routed_external_strategy_opts},
          mode: :enforce,
          pin: false
        },
        %{
          name: @classified_intent,
          capability: :standard,
          targets: [
            # Capable first — the routed lane's order, not the external
            # lane's, because the deterministic judge's 0.9 forecast verdicts
            # `:efficient`. See the comment on the classified constants.
            %{backend: @routed_capable_backend, model: @routed_capable_model},
            %{backend: @routed_efficient_backend, model: @routed_efficient_model}
          ],
          strategy: {Classifier, classified_strategy_opts()},
          mode: :enforce,
          requested_tier: :hint,
          pin: false
        }
      ],
      declared_capabilities: [
        %{
          backend: @routed_efficient_backend,
          model: @routed_efficient_model,
          class: :standard,
          capabilities: @routed_capabilities
        },
        %{
          backend: @routed_capable_backend,
          model: @routed_capable_model,
          class: :frontier,
          capabilities: @routed_capabilities
        }
      ],
      baseline: nil,
      raw_capture: false,
      policies: [
        %{id: @shaped_policy_id, source: :oss_default, shape: true},
        %{id: @routed_policy_id, source: :oss_default, shape: false}
      ]
    ]
  end

  @doc """
  Detaches the observe pipeline, starts a stub provider and a stub
  Switchyard, brings up the bench gateway server against them, and mints an
  ETS-only virtual key. Refuses to proceed if the observe pipeline's handler
  isn't attached to begin with — a bench that can't prove it
  isolated the hot path is worse than no bench.

  The stub Switchyard is pointed at through `config :ixway,
  Ixway.Gateway.Routing.External, base_url:` — this VM's own application env,
  saved and restored by `stop!/2` the way the shaping environment is, so a
  bench run inside a longer-lived VM never leaves an operator's `External`
  client aimed at a socket that has gone away. The Loopback client's local
  gateway URL is configured and restored the same way.

  **The classifier consent is armed before the registry reloads**, not after,
  and the ordering is not stylistic: the classified intent declares
  `call: :blocking`, which `Ixway.Gateway.Routing.Classifier` refuses at
  intent load while `routing.classifier.on_path` is false. Armed
  after the reload, every run would abort. Never armed at all, the lane could
  not exist — which is the correct failure, and the one
  `Ixway.Bench.RigTest` pins.
  """
  @spec start!(Regression.seed() | nil, Profile.t() | nil) :: t()
  def start!(regression, stub_profile) do
    detach_observe_handler!()
    :telemetry.attach("bench-noop", Ixway.Observe.event(), &__MODULE__.noop_handler/4, nil)

    judge_latency_ms = Regression.classifier_sleep_ms(regression)
    :persistent_term.put({__MODULE__, :classifier_config}, arm_judge!(judge_latency_ms))

    {:ok, stub_pid} =
      Bandit.start_link(
        plug:
          {StubProvider,
           always: "bench-stream",
           profile: stub_profile,
           judge_model: @classified_judge_model,
           judge_delay_ms: judge_latency_ms,
           judge_counter: :persistent_term.get(@classified_judge_calls_key)},
        scheme: :http,
        ip: :loopback,
        port: 0
      )

    {:ok, {_addr, stub_port}} = ThousandIsland.listener_info(stub_pid)
    stub_url = "http://127.0.0.1:#{stub_port}"

    switchyard_latency_ms = Regression.switchyard_latency_ms(regression)
    {_switchyard_pid, switchyard_url} = start_switchyard!(switchyard_latency_ms)

    # Before the reload, not after: `call: :blocking` is refused at intent
    # load without it (ADR-0089 decision 5).
    put_env!(@classified_env)

    put_gateway_config(gateway_config(stub_url, regression))
    put_external_config(switchyard_url)

    Registry.reload()

    put_env!(@shaped_env)

    # The bench key exists only in ETS — no database involved.
    token = "ixk_bench_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    # Operator-flagged: the bench's arms switch policy with `x-ixway-policy`,
    # which an ordinary key's header may only narrow.
    key = %Key{
      id: Ecto.UUID.generate(),
      name: "bench",
      key_hash: Keys.hash_token(token),
      status: "active",
      raw_capture: false,
      policy_override: true
    }

    Keys.cache_put(key)
    StoredLane.arm(key)

    routing_key = %Key{
      id: Ecto.UUID.generate(),
      name: "bench-routing",
      key_hash: :crypto.strong_rand_bytes(32),
      status: "active",
      raw_capture: false,
      role: "routing"
    }

    put_routing_key(routing_key)
    gateway_url = Server.start(regression: regression)
    put_classifier_config(gateway_url)

    %{
      stub_url: stub_url,
      switchyard_url: switchyard_url,
      switchyard_latency_ms: switchyard_latency_ms,
      judge_latency_ms: judge_latency_ms,
      gateway_url: gateway_url,
      token: token,
      key_id: key.id,
      routing_key_id: routing_key.id,
      keepalive: start_keepalive([key, routing_key])
    }
  end

  @doc """
  Undoes `start!/2`'s handler surgery — drops the no-op subscriber and
  re-attaches the pipeline's handler exactly as its producer does at init, so
  a bench run inside a longer-lived VM (iex, a test) leaves observation
  working — stops the key keepalive, and disarms whatever `--regression`
  seed was armed.

  The shaping environment, the classifier consent, the Loopback client's
  configuration and the `External` client's `base_url` all go back to
  whatever they were, and the four node-
  global tables the lanes wrote are cleared: the session arms
  (`Ixway.Shape.Sessions`), the verdict memo (`Ixway.Shape.Cache`), the
  originals the lossy folds stored (`Ixway.Shape.Originals`) and the judge
  forecasts the classified lane cached
  (`Ixway.Gateway.Routing.Classifier.Cache` — one row per request, since
  every request in that lane is a session of its own). A bench run inside a
  longer-lived VM must not leave the next caller a memo keyed on the bench's
  family list, originals owned by a key that no longer exists, or a forecast
  the deterministic judge made up.

  A prior routing credential is invalidated and revalidated off-path. Cleanup
  never renews a saved credential snapshot or requires database availability.
  Handler/configuration restoration runs even if stopping the keepalive or
  invalidating that credential fails.
  """
  @spec stop!(Regression.seed() | nil, pid()) :: :ok
  def stop!(regression, keepalive) do
    stop_keepalive(keepalive)
    restore_routing_key()
  after
    restore_benchmark_state(regression)
  end

  defp restore_benchmark_state(regression) do
    :telemetry.detach("bench-noop")

    :telemetry.attach(
      Producer.telemetry_handler_id(),
      Ixway.Observe.event(),
      &Ixway.Observe.handle_event/4,
      nil
    )

    try do
      Regression.disarm(regression)
      restore_env!(@shaped_env)
      restore_env!(@classified_env)
      restore_external_config()
      disarm_judge!(:persistent_term.get({__MODULE__, :classifier_config}, nil))
      restore_gateway_config()
    after
      Sessions.reset()
      Cache.reset()
      Originals.reset()
      Classifier.Cache.reset()
    end

    :ok
  end

  defp put_env!(vars) do
    Enum.each(vars, fn {name, value} ->
      :persistent_term.put({__MODULE__, :env, name}, System.get_env(name))
      System.put_env(name, value)
    end)
  end

  defp restore_env!(vars) do
    Enum.each(vars, fn {name, _value} ->
      case :persistent_term.get({__MODULE__, :env, name}, nil) do
        nil -> System.delete_env(name)
        prior -> System.put_env(name, prior)
      end
    end)
  end

  defp put_gateway_config(config) do
    :persistent_term.put(
      {__MODULE__, :gateway_config},
      Application.get_env(:ixway, Ixway.Gateway)
    )

    Application.put_env(:ixway, Ixway.Gateway, config)
  end

  defp restore_gateway_config do
    case :persistent_term.get({__MODULE__, :gateway_config}, nil) do
      nil -> Application.delete_env(:ixway, Ixway.Gateway)
      prior -> Application.put_env(:ixway, Ixway.Gateway, prior)
    end

    Registry.reload()
  end

  defp put_classifier_config(gateway_url) do
    prior = :persistent_term.get({__MODULE__, :classifier_config}, nil)

    Application.put_env(
      :ixway,
      Classifier,
      Keyword.put(prior || [], :gateway_url, gateway_url)
    )
  end

  defp put_routing_key(key) do
    prior_id =
      case Keys.key_for_role("routing") do
        {:ok, existing} -> existing.id
        _ -> nil
      end

    :persistent_term.put({__MODULE__, :prior_routing_id}, prior_id)
    Keys.cache_put(key)
  end

  defp restore_routing_key do
    # Consume the saved ID once. A second teardown must not fence a newer
    # authority snapshot or launch another refresh after the owner exits.
    prior_id = :persistent_term.get({__MODULE__, :prior_routing_id}, nil)

    if :persistent_term.erase({__MODULE__, :prior_routing_id}) && prior_id do
      KeyCache.invalidate_key(prior_id)
      KeyCache.reconcile()
    else
      :ok
    end
  end

  # The one piece of the lane's configuration that is not `Ixway.Gateway`'s:
  # `Client.HTTP` reads its own application env, and an unset `base_url`
  # fails closed with `{:error, :not_configured}` — which the strategy turns
  # into a perfectly well-formed declared-order fallback. That is why the
  # lane counts the stub's hits rather than trusting that a green table means
  # a hop happened.
  defp put_external_config(switchyard_url) do
    prior = Application.get_env(:ixway, External)
    :persistent_term.put({__MODULE__, :external_config}, prior)

    Application.put_env(:ixway, External, Keyword.put(prior || [], :base_url, switchyard_url))
  end

  defp restore_external_config do
    case :persistent_term.get({__MODULE__, :external_config}, nil) do
      nil -> Application.delete_env(:ixway, External)
      prior -> Application.put_env(:ixway, External, prior)
    end
  end

  @doc false
  @spec start_keepalive(Key.t() | [Key.t()]) :: pid()
  def start_keepalive(keys) do
    keys = if is_list(keys), do: keys, else: [keys]
    spawn(fn -> keepalive_loop(keys) end)
  end

  @doc false
  @spec stop_keepalive(pid()) :: :ok
  def stop_keepalive(pid) do
    ref = make_ref()
    monitor = Process.monitor(pid)
    send(pid, {:stop, self(), ref})

    receive do
      {:stopped, ^ref} -> :ok
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      5_000 -> :ok
    end

    Process.demonitor(monitor, [:flush])
    :ok
  end

  defp keepalive_loop(keys) do
    receive do
      {:stop, from, ref} ->
        Enum.each(keys, &drop_bench_key/1)
        send(from, {:stopped, ref})
    after
      @keepalive_interval_ms ->
        Enum.each(keys, &Keys.cache_put/1)
        keepalive_loop(keys)
    end
  end

  defp drop_bench_key(key) do
    KeyCache.invalidate_key(key.id)
    :ets.delete(Keys.table(), key.key_hash)
    :ets.match_delete(Keys.role_table(), {:_, key.id, :_})
  end

  @doc "Builds the benchmark request headers for the gateway's temporary key."
  @spec gateway_headers(String.t()) :: [{String.t(), String.t()}]
  def gateway_headers(token) do
    [
      {"content-type", "application/json"},
      {"x-api-key", token},
      {"x-ixway-application", "ixway-bench"},
      {"traceparent", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"}
    ]
  end

  @doc "Returns the JSON request headers for the direct upstream comparison."
  @spec stub_headers() :: [{String.t(), String.t()}]
  def stub_headers, do: [{"content-type", "application/json"}]

  @doc "The policy id the shaped arm requests; `Regression`'s `:shape_stall` seed keys on it."
  @spec shaped_policy() :: String.t()
  def shaped_policy, do: @shaped_policy

  @doc """
  Gateway headers for the shaped arm: the passthrough headers plus the
  shaping policy and an asserted session id.
  """
  @spec shaped_headers(String.t()) :: [{String.t(), String.t()}]
  def shaped_headers(token) do
    gateway_headers(token) ++
      [{"x-ixway-policy", @shaped_policy}, {"x-ixway-session-id", @shaped_session}]
  end

  @doc """
  The shaped lane's request body: the heavy fixture turn with only its
  top-level `model` spliced to the bench model, every other byte as the
  client sent it — the same one-key splice the gateway itself performs for
  an alias rewrite, so the body reaches the plug wire-shaped rather than
  re-encoded.
  """
  @spec shaped_body!() :: %{
          bytes: binary(),
          fixture: Path.t(),
          tool_result_blocks: non_neg_integer()
        }
  def shaped_body! do
    raw = File.read!(@shaped_fixture)
    {:ok, bytes} = Json.replace_top_level_string(raw, "model", @model)

    %{bytes: bytes, fixture: @shaped_fixture, tool_result_blocks: count_tool_results(bytes)}
  end

  # Off the measured path: counted once at lane start so the report can say
  # what the body carried.
  defp count_tool_results(bytes) do
    bytes
    |> Jason.decode!()
    |> Map.get("messages", [])
    |> Enum.flat_map(fn
      %{"content" => blocks} when is_list(blocks) -> blocks
      _message -> []
    end)
    |> Enum.count(&match?(%{"type" => "tool_result"}, &1))
  end

  @doc """
  The session and policy the shaped arm shapes under — the same pair the
  plug resolves for a request carrying `shaped_headers/1`.
  """
  @spec shaped_session() :: %{id: String.t(), source: String.t()}
  def shaped_session, do: %{id: @shaped_session, source: "client_header"}

  @doc "The policy the shaped arm names, as `Ixway.Gateway.Registry` holds it."
  @spec shaped_policy_map() :: map()
  def shaped_policy_map, do: %{id: @shaped_policy_id, source: :oss_default, shape: true}

  @doc """
  What the lane's fold actually does to the fixture body, run **once**
  outside the measured path so the report can say what it measured.

  This is the cold fold: the five blocks past `extractive_text`'s floor are
  scored and folded here, and every request in the lane behind it is served
  from the verdict memo. That is deliberate — the shipped hot path pays the
  cold fold once per distinct block too, and a lane that re-folded per
  request would be measuring something no session ever does.

  `owner` is the bench key's id: a lossy fold is applied only once every
  original it names is stored for the requesting key, so a probe with no
  owner would report `:unchanged` and say nothing true about the lane.
  """
  @spec shaped_fold!(owner :: String.t()) :: %{
          outcome: atom(),
          families: [String.t()],
          folded_blocks: non_neg_integer(),
          candidates: non_neg_integer(),
          bytes_before: non_neg_integer(),
          bytes_after: non_neg_integer(),
          elapsed_ms: float()
        }
  def shaped_fold!(owner) when is_binary(owner) do
    %{bytes: bytes} = shaped_body!()

    result =
      Shape.apply(bytes, :chat, :anthropic, shaped_session(), shaped_policy_map(), owner: owner)

    %{
      outcome: result.outcome,
      families: result.blocks |> Enum.map(&to_string(&1.family)) |> Enum.uniq(),
      folded_blocks: length(result.blocks),
      candidates: result.candidates,
      bytes_before: Enum.sum(Enum.map(result.blocks, & &1.bytes_before)),
      bytes_after: Enum.sum(Enum.map(result.blocks, & &1.bytes_after)),
      elapsed_ms: Float.round(result.elapsed_us / 1000, 3)
    }
  end

  @doc "The intent name the routed arm addresses as its model."
  @spec routed_intent() :: String.t()
  def routed_intent, do: @routed_intent

  @doc "The policy both routed arms name — `shape: false`, so the ceiling gates routing and not a fold."
  @spec routed_policy() :: String.t()
  def routed_policy, do: @routed_policy

  @doc "The policy both routed arms name, as `Ixway.Gateway.Registry` holds it."
  @spec routed_policy_map() :: map()
  def routed_policy_map, do: %{id: @routed_policy_id, source: :oss_default, shape: false}

  @doc """
  The routed lane's request body: the same heavy fixture turn the shaped lane
  sends, with its top-level `model` spliced to the **intent** name instead of
  a model — one key changed, every other byte as the client sent it, so
  `Ixway.Gateway.Routing.Stage.Signals` walks the tool-result history a real
  harness produced rather than a synthesised one.
  """
  @spec routed_body!() :: %{
          bytes: binary(),
          fixture: Path.t(),
          tool_result_blocks: non_neg_integer()
        }
  def routed_body! do
    raw = File.read!(@shaped_fixture)
    {:ok, bytes} = Json.replace_top_level_string(raw, "model", @routed_intent)

    %{bytes: bytes, fixture: @shaped_fixture, tool_result_blocks: count_tool_results(bytes)}
  end

  @doc """
  Gateway headers for the routed arm: the passthrough headers plus the
  `shape: false` policy and an asserted session id.

  The session id is asserted for the same reason the shaped arm asserts one,
  inverted: this fixture's `metadata.user_id` names a session, so the arm
  would otherwise be decided from the body and shared with the unrouted
  control. Two ids keep the two arms' shaping arms — both passthrough — from
  ever being the same `Ixway.Shape.Sessions` entry.
  """
  @spec routed_headers(String.t()) :: [{String.t(), String.t()}]
  def routed_headers(token) do
    gateway_headers(token) ++
      [{"x-ixway-policy", @routed_policy}, {"x-ixway-session-id", @routed_session}]
  end

  @doc """
  Gateway headers for the routed lane's **control** arm: the same policy and
  a session of its own, so `routing_p50` is the same body through the same
  gateway with an explicit model in place of the intent.
  """
  @spec unrouted_headers(String.t()) :: [{String.t(), String.t()}]
  def unrouted_headers(token) do
    gateway_headers(token) ++
      [{"x-ixway-policy", @routed_policy}, {"x-ixway-session-id", @unrouted_session}]
  end

  @doc """
  What the lane's strategy actually decides, run **once** outside the
  measured path so the report can say what it measured.

  The counterpart of `shaped_fold!/1`, and it exists for the same reason: for
  a while the shaped lane's name promised a fold it was not performing, and
  a routed lane whose intent had lost a tier, whose strategy had fallen back,
  or whose ranking agreed with declared order by construction would produce
  numbers just as confidently. So the run prints the verdict, where it came
  from, the confidence behind it, both tier counts and the target the
  enforced ranking actually put at the head.

  Calls `Ixway.Gateway.Router.route/2` directly rather than reading a
  response header, because the headers disclose the *outcome*
  (`x-ixway-resolved-model`) and not the *reasoning* — and the reasoning is
  what says the strategy ran.
  """
  @spec routed_decision!() :: %{
          intent: String.t(),
          strategy: String.t() | nil,
          version: term(),
          verdict: term(),
          decision_source: term(),
          confidence: number() | nil,
          score: number() | nil,
          threshold: number() | nil,
          tool_results_seen: non_neg_integer() | nil,
          capable_candidates: non_neg_integer() | nil,
          efficient_candidates: non_neg_integer() | nil,
          mode: atom(),
          reason: atom(),
          selected: String.t(),
          agrees: boolean(),
          fallback: term()
        }
  def routed_decision! do
    %{bytes: bytes} = routed_body!()
    parsed = Jason.decode!(bytes)
    {:ok, intent} = Registry.intent(@routed_intent)

    {:ok, decision} =
      Router.route(@routed_intent,
        intent: intent,
        session_id: @routed_session,
        dialect: :anthropic,
        parsed_body: parsed
      )

    strategy = decision.strategy || %{module: nil, mode: nil, replay: %{}, agrees: false}
    replay = strategy.replay || %{}
    features = Map.get(replay, :feature_values, %{})

    %{
      intent: @routed_intent,
      strategy: Map.get(replay, :strategy),
      version: Map.get(replay, :version),
      verdict: Map.get(replay, :verdict),
      decision_source: Map.get(replay, :decision_source),
      confidence: Map.get(features, :confidence),
      score: Map.get(features, :score),
      threshold: Map.get(features, :threshold),
      tool_results_seen: Map.get(features, :tool_results_seen),
      capable_candidates: Map.get(features, :capable_candidates),
      efficient_candidates: Map.get(features, :efficient_candidates),
      mode: strategy.mode,
      reason: decision.reason,
      selected: "#{decision.selected.backend}/#{decision.selected.model}",
      agrees: strategy.agrees,
      fallback: Map.get(replay, :fallback)
    }
  end

  @doc """
  Starts the stub Switchyard the routed_external lane decides against, and
  returns `{pid, base_url}`.

  Public, and the only place the stub's selected/fallback pair is named, so
  `Ixway.Bench.RigTest` starts *the same* router a run starts rather than a
  hand-written double whose target keys could drift out of agreement with
  the intent's candidates — which is precisely the drift that would turn
  every gated number into a measurement of the fallback path.
  """
  @spec start_switchyard!(latency_ms :: pos_integer()) :: {pid(), String.t()}
  def start_switchyard!(latency_ms) when is_integer(latency_ms) and latency_ms > 0 do
    Switchyard.start!(
      latency_ms: latency_ms,
      selected: {@routed_capable_backend, @routed_capable_model},
      fallback: {@routed_efficient_backend, @routed_efficient_model}
    )
  end

  @doc "The intent name the routed_external arm addresses as its model."
  @spec routed_external_intent() :: String.t()
  def routed_external_intent, do: @routed_external_intent

  @doc "The Switchyard route id the lane's intent is addressed as, Switchyard-side."
  @spec routed_external_route_id() :: String.t()
  def routed_external_route_id, do: @routed_external_route_id

  @doc """
  The routed_external lane's request body: the same heavy fixture turn, with
  its top-level `model` spliced to the **External** intent's name.

  One key changed and nothing re-encoded, like the other two heavy bodies —
  which matters more here than anywhere else in the rig, because inline mode
  redacts and re-encodes the parsed body on its way to Switchyard, and the
  cost of that is part of what the ceiling gates.
  """
  @spec routed_external_body!() :: %{
          bytes: binary(),
          fixture: Path.t(),
          tool_result_blocks: non_neg_integer()
        }
  def routed_external_body! do
    raw = File.read!(@shaped_fixture)
    {:ok, bytes} = Json.replace_top_level_string(raw, "model", @routed_external_intent)

    %{bytes: bytes, fixture: @shaped_fixture, tool_result_blocks: count_tool_results(bytes)}
  end

  @doc """
  Gateway headers for the routed_external arm: the passthrough headers plus
  the `shape: false` policy and a session of its own.

  The session is distinct from the routed lane's for the same reason the
  routed lane's is distinct from the unrouted control's — one
  `Ixway.Shape.Sessions` entry per arm, so no arm can inherit another's
  shaping decision.
  """
  @spec routed_external_headers(String.t()) :: [{String.t(), String.t()}]
  def routed_external_headers(token) do
    gateway_headers(token) ++
      [{"x-ixway-policy", @routed_policy}, {"x-ixway-session-id", @routed_external_session}]
  end

  @doc "The target key the stub Switchyard selects — the intent's frontier candidate."
  @spec routed_external_selected_key() :: String.t()
  def routed_external_selected_key,
    do: TargetKey.slug(@routed_capable_backend, @routed_capable_model)

  @doc "How many decisions the stub Switchyard has answered this run."
  @spec switchyard_hits() :: non_neg_integer()
  def switchyard_hits, do: Switchyard.hits()

  @doc """
  What the lane's External strategy actually decides, run **once** outside
  the measured path so the report can say what it measured.

  The counterpart of `routed_decision!/0`, with one field that has no
  analogue there: `switchyard_hits`, the number of decisions the stub
  answered during this very call. Inline mode is the only part of ixway that
  makes an outbound call from `rank/3`, and every way it can fail to make one
  — an unset `base_url`, a refused connection, a body the codec rejects, a
  target key that matches no candidate — comes back as a well-formed
  declared-order fallback with a full table of numbers behind it. So the
  question "did the hop happen" is answered by counting, not by inference.

  Calls `Ixway.Gateway.Router.route/2` directly for the same reason
  `routed_decision!/0` does: the response headers disclose the outcome and
  not the reasoning.
  """
  @spec routed_external_decision!() :: %{
          intent: String.t(),
          route_id: String.t(),
          strategy: String.t() | nil,
          version: term(),
          verdict: term(),
          call: term(),
          mode: atom(),
          reason: atom(),
          selected: String.t(),
          selected_key: String.t(),
          agrees: boolean(),
          fallback: term(),
          switchyard_hits: non_neg_integer()
        }
  def routed_external_decision! do
    %{bytes: bytes} = routed_external_body!()
    parsed = Jason.decode!(bytes)
    {:ok, intent} = Registry.intent(@routed_external_intent)

    before = Switchyard.hits()

    {:ok, decision} =
      Router.route(@routed_external_intent,
        intent: intent,
        session_id: @routed_external_session,
        dialect: :anthropic,
        parsed_body: parsed
      )

    strategy = decision.strategy || %{module: nil, mode: nil, replay: %{}, agrees: false}
    replay = strategy.replay || %{}
    features = Map.get(replay, :feature_values, %{})

    %{
      intent: @routed_external_intent,
      route_id: @routed_external_route_id,
      strategy: Map.get(replay, :strategy),
      version: Map.get(replay, :version),
      verdict: Map.get(replay, :verdict),
      call: Map.get(features, :call),
      mode: strategy.mode,
      reason: decision.reason,
      selected: "#{decision.selected.backend}/#{decision.selected.model}",
      selected_key: routed_external_selected_key(),
      agrees: strategy.agrees,
      fallback: Map.get(replay, :fallback),
      switchyard_hits: Switchyard.hits() - before
    }
  end

  # --- the classified lane (ADR-0089 decision 5) -----------------------------

  @doc "The intent name the classified arm addresses as its model."
  @spec classified_intent() :: String.t()
  def classified_intent, do: @classified_intent

  @doc "The deterministic judge response's latency on a clean run, in milliseconds."
  @spec judge_latency_ms() :: pos_integer()
  def judge_latency_ms, do: @judge_latency_ms

  @doc "The `:classifier_stall` seed's judge latency, in milliseconds."
  @spec judge_stall_ms() :: pos_integer()
  def judge_stall_ms, do: @judge_stall_ms

  @doc "The forecast the deterministic judge answers for every request."
  @spec classified_p_solve() :: float()
  def classified_p_solve, do: @classified_p_solve

  @doc """
  The classified intent's strategy options, as `gateway_config/2` declares
  them.

  Public so `Ixway.Bench.RigTest` can assert on the declaration a run
  installs rather than on a hand-written copy of it — the drift that would
  turn a gated number into a measurement of `:deferred`'s ETS read, or of a
  strategy that declined.
  """
  @spec classified_strategy_opts() :: keyword()
  def classified_strategy_opts do
    [
      client: JudgeLoopback,
      # The judge's model, named explicitly and never through an intent — a
      # judge routed through a routed intent is how a classifier ends up
      # classifying itself. The loopback request uses the ETS-only routing
      # role key, so the classifier stands aside structurally.
      model: @classified_judge_model,
      prompt_file: @classified_prompt_file,
      card_file: @classified_card_file,
      call: :blocking,
      capable: :frontier,
      efficient: :standard,
      threshold: 0.5
    ]
  end

  @doc """
  The classified lane's request body: the same heavy fixture turn, with its
  top-level `model` spliced to the classified intent's name.

  One key changed and nothing re-encoded, like the other three heavy bodies.
  It matters here for a reason none of them share: what the blocking judge
  path costs is dominated by `Ixway.Gateway.Routing.Classifier.Ask.from_body/1`,
  which redacts this fixture's 26,201-character opening user message before
  truncating it to 4,000 — so the body's real text, at its real size, is
  most of what the ceiling gates.
  """
  @spec classified_body!() :: %{
          bytes: binary(),
          fixture: Path.t(),
          tool_result_blocks: non_neg_integer()
        }
  def classified_body! do
    raw = File.read!(@shaped_fixture)
    {:ok, bytes} = Json.replace_top_level_string(raw, "model", @classified_intent)

    %{bytes: bytes, fixture: @shaped_fixture, tool_result_blocks: count_tool_results(bytes)}
  end

  @doc """
  Gateway headers for the classified arm: the passthrough headers, the
  `shape: false` policy, and **a session id nothing else will ever use**.

  Every other arm in this rig asserts one fixed session id. This one must
  not, and the difference is the whole lane. ADR-0089 decision 4 classifies a
  session once: the first request pays the judge, the verdict goes into
  `Ixway.Gateway.Routing.Classifier.Cache`, and every later turn of that
  session is the same memory read `call: :deferred` does. A fixed id would
  make `classified_ttft_added_p50_ms` a ceiling over one judge call and a few
  hundred ETS lookups — a number, for something no gate here claims to
  measure. A fresh id per request is what makes every measured request a
  *first* request, which is the cost decision 5 asks to be priced.

  The counter is process-global and monotonic rather than random: the ids
  have to be distinct, not unpredictable, and a `System.unique_integer/1` is
  cheaper than a UUID on a path the lane is timing.
  """
  @spec classified_headers(String.t()) :: [{String.t(), String.t()}]
  def classified_headers(token) do
    session = @classified_session_prefix <> Integer.to_string(System.unique_integer([:positive]))

    gateway_headers(token) ++
      [{"x-ixway-policy", @routed_policy}, {"x-ixway-session-id", session}]
  end

  @doc """
  How many requests for the explicit judge model reached StubProvider this
  run. The provider increments the counter before answering, so the count is
  complete when the loopback call returns.
  """
  @spec judge_calls() :: non_neg_integer()
  def judge_calls do
    case :persistent_term.get(@classified_judge_calls_key, nil) do
      nil -> 0
      counter -> :counters.get(counter, 1)
    end
  end

  @doc """
  What the lane's Classifier actually decides, run **once** outside the
  measured path so the report can say what it measured.

  The counterpart of `routed_external_decision!/0`, with `judge_calls` in
  place of `switchyard_hits` and for the same argument: every way a blocking
  classification can fail to reach its judge — a withdrawn consent, a body
  with no user text in it, a document that never loaded, an ixway role key,
  a client error — comes back as a well-formed declared-order fallback with a
  full table of numbers behind it. So the question "did a judge call happen"
  is answered by counting.

  `decision_source` is the field with no analogue anywhere else in this rig,
  and it is what separates this lane from the one it would silently become:
  `:blocking_forecast` is a judge call inside `rank/3`; `:cached_forecast` is
  the memory read every turn after a session's first. A run whose lane had
  lost its per-request session id would report the second, on a full table.

  Uses a session id from `classified_headers/1`'s own generator, so the probe
  is a first request exactly as every measured request is.
  """
  @spec classified_decision!() :: %{
          intent: String.t(),
          strategy: String.t() | nil,
          version: term(),
          verdict: term(),
          decision_source: term(),
          call: term(),
          model: term(),
          p_solve: number() | nil,
          threshold: number() | nil,
          prompt_revision: term(),
          card_revision: term(),
          capable_candidates: non_neg_integer() | nil,
          efficient_candidates: non_neg_integer() | nil,
          mode: atom(),
          reason: atom(),
          selected: String.t(),
          agrees: boolean(),
          fallback: term(),
          judge_calls: non_neg_integer()
        }
  def classified_decision! do
    %{bytes: bytes} = classified_body!()
    parsed = Jason.decode!(bytes)
    {:ok, intent} = Registry.intent(@classified_intent)

    session = @classified_session_prefix <> Integer.to_string(System.unique_integer([:positive]))
    before = judge_calls()

    {:ok, decision} =
      Router.route(@classified_intent,
        intent: intent,
        session_id: session,
        dialect: :anthropic,
        parsed_body: parsed
      )

    strategy = decision.strategy || %{module: nil, mode: nil, replay: %{}, agrees: false}
    replay = strategy.replay || %{}
    features = Map.get(replay, :feature_values, %{})

    %{
      intent: @classified_intent,
      strategy: Map.get(replay, :strategy),
      version: Map.get(replay, :version),
      verdict: Map.get(replay, :verdict),
      decision_source: Map.get(replay, :decision_source),
      call: Map.get(features, :call),
      model: Map.get(features, :model),
      p_solve: Map.get(features, :p_solve),
      threshold: Map.get(features, :threshold),
      prompt_revision: Map.get(features, :prompt_revision),
      card_revision: Map.get(features, :card_revision),
      capable_candidates: Map.get(features, :capable_candidates),
      efficient_candidates: Map.get(features, :efficient_candidates),
      mode: strategy.mode,
      reason: decision.reason,
      selected: "#{decision.selected.backend}/#{decision.selected.model}",
      agrees: strategy.agrees,
      fallback: Map.get(replay, :fallback),
      judge_calls: judge_calls() - before
    }
  end

  @doc """
  Arms the deterministic judge counter and returns the prior Loopback client
  configuration for `disarm_judge!/1`.

  StubProvider increments the shared counter in the request process before it
  returns the forecast. Reading it after the loopback response therefore has
  no mailbox race and does not copy the judge's prompt into a counter process.
  """
  @spec arm_judge!(sleep_ms :: non_neg_integer()) :: keyword() | nil
  def arm_judge!(sleep_ms) when is_integer(sleep_ms) and sleep_ms >= 0 do
    prior = Application.get_env(:ixway, Classifier)

    counter = :counters.new(1, [:write_concurrency])
    :persistent_term.put(@classified_judge_calls_key, counter)

    prior
  end

  @doc "Stops the judge counter and puts `arm_judge!/1`'s prior configuration back."
  @spec disarm_judge!(prior :: keyword() | nil) :: :ok
  def disarm_judge!(prior) do
    case prior do
      nil -> Application.delete_env(:ixway, Classifier)
      config -> Application.put_env(:ixway, Classifier, config)
    end

    :persistent_term.erase(@classified_judge_calls_key)
    :ok
  end

  @doc "Parses `--regression`, raising via `Mix.raise/1` on an unknown seed."
  @spec parse_regression!(String.t() | nil) :: Regression.seed() | nil
  def parse_regression!(value) do
    case Regression.parse(value) do
      {:ok, seed} ->
        if seed, do: Mix.shell().info("!! seeded regression armed: #{seed}")
        seed

      :error ->
        Mix.raise(
          "unknown --regression #{inspect(value)}; one of " <>
            Enum.map_join(Regression.seeds(), ", ", &to_string/1)
        )
    end
  end

  @doc """
  Parses `--stub-profile`, raising via `Mix.raise/1` on an unknown name.

  Matches by converting each known preset *to* a string
  (`Ixway.Bench.Regression.parse/1`'s shape), not by converting the input
  string to an atom: `String.to_existing_atom/1` only succeeds once
  something has already forced `Ixway.Bench.Profile` to load and intern its
  preset atoms, which nothing guarantees on a fresh VM before this runs — a
  cold `mix bench.capacity --stub-profile healthy` raised "unknown
  --stub-profile" for a name the same error message listed as valid.
  """
  @spec parse_stub_profile!(String.t() | nil) :: Profile.t() | nil
  def parse_stub_profile!(nil), do: nil

  def parse_stub_profile!(name) do
    case Enum.find(Profile.preset_names(), &(to_string(&1) == name)) do
      nil -> unknown_profile!(name)
      preset -> Profile.preset(preset)
    end
  end

  @doc false
  @spec noop_handler(
          event :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: term()
        ) :: :ok
  def noop_handler(_event, _measurements, _metadata, _config), do: :ok

  # Spec'd `no_return` because it is: every path ends in `Mix.raise/1`.
  # Without it Dialyzer reports "has no local return" as a finding, which
  # makes a deliberately-raising helper look like a defect and leaves a
  # standing warning that hides the next real one.
  @spec unknown_profile!(String.t()) :: no_return()
  defp unknown_profile!(name) do
    Mix.raise(
      "unknown --stub-profile #{inspect(name)}; one of " <>
        Enum.map_join(Profile.preset_names(), ", ", &to_string/1)
    )
  end

  defp detach_observe_handler! do
    case :telemetry.detach(Producer.telemetry_handler_id()) do
      :ok ->
        :ok

      {:error, :not_found} ->
        Mix.raise(
          "observe pipeline handler #{inspect(Producer.telemetry_handler_id())} is not " <>
            "attached, so the bench cannot prove the observation plane is out of the " <>
            "measurement. Refusing to report numbers for the wrong thing — " <>
            "is the pipeline running, or did its handler id change?"
        )
    end
  end
end
