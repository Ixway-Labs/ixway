defmodule Ixway.Application do
  @moduledoc """
  The supervision tree, ordered so the proxy is never waiting on something it
  does not need. The order is the design; the grouping below only makes it
  readable.

  * `infrastructure/0` — metrics and the repo, then the installation binding
    guard before clustering and the caches every later layer resolves through.
    A miswired managed database must never join discovery or warm tenant data.
  * `request_path/0` — every ETS table the hot path reads. These are the
    readiness gate: auth, budget, pricing and routing all resolve here
    rather than from Postgres, so none of them may be cold when the endpoint
    opens.
  * `background/0` — the observation plane and the surfaces that read it,
    ending with `IxwayWeb.Endpoint`. Nothing here is on the request path, so
    the one-shot `Task` children are placed for ordering alone: a failure
    logs and leaves the proxy serving.
  * `Ixway.Drain` — directly after the endpoint, because children stop in
    reverse start order: it is stopped first among everything that serves,
    and its `terminate/2` holds the node in a drain (readiness 503, in-flight
    requests finished, observations flushed) while the endpoint still listens
    and the pipeline, writer and repo are all still running (ADR-0176).
    Nothing may be placed between the two, or it would stop while requests
    are still being served.
  * `Ixway.Intel.children/0` — deliberately after the endpoint. First boot
    fetches model weights, and a model problem must never become a gateway
    outage, so `Ixway.Intel.ServingKeeper` retries with backoff while every
    intel consumer snoozes. Empty unless this node is configured to serve.
    Being last, they also stop first, before the drain begins; nothing on the
    request path calls them (the iron rule), so no request waits on them.
  """

  use Application

  alias Ixway.Metrics.Access
  alias Ixway.SharedRuntime.{InferenceService, ReadService}
  alias IxwayWeb.Plugs.AdminAuth

  @impl true
  def start(_type, _args) do
    case Application.get_env(:ixway, Ixway.SharedRuntime, :isolated) do
      :isolated ->
        start_isolated()

      {:shared_reads, options} when is_list(options) ->
        ReadService.start_link(options)

      {:shared_inference, options} when is_list(options) ->
        InferenceService.start_link(options)

      :shared ->
        {:error, :shared_runtime_unavailable}

      _ ->
        {:error, :invalid_runtime_topology}
    end
  end

  defp start_isolated do
    Access.warn_if_exposed()
    AdminAuth.warn_if_weak_token()
    Ixway.PublicOrigin.warn_if_insecure()

    # ReqLLM is already started, but topology consumers have not booted yet.
    # Catalog presence alone does not register an executable provider (ADR-0241).
    # Parsing the packaged catalogue trades startup memory for first-request
    # latency. Only compositions sized for this cost opt into eager loading.
    if Application.get_env(:ixway, :preload_model_catalog, false) do
      LLMDB.Catalog.ensure_loaded!()
    end

    ReqLLM.Providers.register!(Ixway.Providers.Nvidia)
    ReqLLM.Providers.register!(Ixway.Providers.CloudflareWorkersAI)

    children =
      infrastructure() ++
        request_path() ++ background() ++ [Ixway.Drain] ++ Ixway.Intel.children()

    Supervisor.start_link(children, strategy: :one_for_one, name: Ixway.Supervisor)
  end

  defp infrastructure do
    [
      IxwayWeb.Telemetry,
      # Above the Repo: the counters must exist before the first request can
      # increment them, and they are what an operator watches while the rest
      # of the tree is still coming up.
      Ixway.Metrics,
      Ixway.Repo,
      # Refuse a miswired database before discovery, caches, jobs or HTTP can
      # observe another installation. Managed mode never initializes on boot.
      {Ixway.Installation.Guard, Ixway.Installation.configured()},
      Ixway.Accounts.OIDC.Provider,
      {Cluster.Supervisor,
       [Application.get_env(:libcluster, :topologies, []), [name: Ixway.ClusterSupervisor]]},
      # A memory-only credential for same-node self-extraction, before Oban so
      # a restored extraction job can use it at once.
      Ixway.Gateway.InternalAuth,
      {DNSCluster, query: Application.get_env(:ixway, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Ixway.PubSub},
      Ixway.ManagedAuthority,
      Ixway.ManagedAuthority.Requests,
      # ADR-0032's layered settings, warm before any consumer can resolve one.
      Ixway.Operator.SettingsCache,
      Ixway.PlatformAnalytics.Buffer,
      Ixway.Mailer.OperatorMailbox,
      # Provider credentials, decrypted from Postgres into protected ETS
      # before the gateway registry becomes reachable.
      Ixway.Operator.SecretsCache,
      Ixway.PlatformAnalytics.Exporter,
      # No `:provider_pool` or `:max_concurrent_streams` here, and no call to
      # `Lemieux.ProviderPool.ensure/1` before the mount. ixway already sizes
      # the Finch pool `:req_llm` shares (`config :req_llm`), because
      # `Ixway.Egress.ReqLLM` streams every translated proxy request through
      # it, and the helper's way of raising that number is to restart
      # `:req_llm` — not a thing to do underneath the request path. The
      # supervisor raises on those two options rather than ignoring them, so
      # this stays a decision instead of drifting back to a default.
      {Lemieux.Supervisor, name: Ixway.Agents.Supervisor},
      Ixway.Observe.DeriveInputReader,
      Ixway.Operator.ConfiguredOban,
      Ixway.Operator.RuntimeSettings,
      # The query surface's read-only pool (ADR-0068) — after the settings
      # cache, which owns its statement timeout. Not a readiness gate: nothing
      # on the request path reaches it.
      Ixway.QueryRepo,
      Ixway.Query.Executor,
      # HTTP/1-only pools on purpose: mixed ALPN pools fail on request bodies
      # over 64KB (finch#265), which LLM bodies routinely exceed. Concurrent
      # streams per origin = size × count, and a streamed generation holds a
      # connection for its whole duration (`config :ixway, :egress_pool`).
      Ixway.Egress.Finch,
      Ixway.Egress.ClaudeSubscriptionTransport
    ]
  end

  # Every ETS table the request path reads, plus the endpoint that may not
  # accept traffic until they are warm.
  defp request_path do
    [
      Ixway.Catalogue.Cache,
      Ixway.Gateway.Registry,
      # Passive engine observations are optional. The ETS reader is ready
      # before ingress; its HTTP poller lives in the background group.
      Ixway.Gateway.EngineCapacity,
      Ixway.Gateway.CodexAccounts,
      Ixway.Gateway.SubscriptionQuota,
      Ixway.Subscriptions.Projector,
      Ixway.Codex.Projector,
      {DynamicSupervisor,
       name: Ixway.Codex.LoginSupervisor, strategy: :one_for_one, max_children: 16},
      # One concrete target per asserted intent session, so policy flaps cannot
      # invalidate a provider's prefix cache mid-conversation.
      Ixway.Gateway.IntentSessions,
      # Which project created each stored Responses object. The first owns the
      # ETS table the request path reads; the second fills it from Postgres,
      # after the registry, whose backends say which replies count. A new table
      # is empty, so the loader restarts with its owner and reads it all again.
      %{
        id: Ixway.Gateway.StoredResponses,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [
             [Ixway.Gateway.StoredResponses, Ixway.Observe.StoredResponseLoader],
             [strategy: :rest_for_one]
           ]}
      },
      {Task.Supervisor, name: Ixway.LocalInference.Tasks},
      Ixway.Gateway.Qualification.Authority,
      # Strategy verdicts, each written off-path and read on-path as one ETS
      # lookup: External's advisory verdict (ADR-0082), the classifier judge's
      # (ADR-0089), and the escalation ladder's.
      Ixway.Gateway.Routing.External.Cache,
      Ixway.Gateway.Routing.Classifier.Cache,
      Ixway.Gateway.Routing.Escalation.Cache,
      Ixway.SystemOne.Admission,
      Ixway.Gateway.Routing.SystemOne.Cache,
      # ADR-0287: the blocking task judge's flights and local admission.
      Ixway.Gateway.Routing.TaskIntent.Judge,
      Ixway.Gateway.Routing.SystemOne.CampaignCache,
      Ixway.Gateway.Routing.CacheEvidence,
      Ixway.Gateway.RoutingScorer,
      Ixway.Gateway.Routing.PlanCache,
      # ADR-0084 and ADR-0086. Each owns its table and nothing else — neither
      # reads a database nor calls into `Ixway.Capabilities.*` or `Ixway.Org.*`
      # — which is what keeps the iron rule intact with no `.reach.exs`
      # exception. Empty until seeded, which is the OSS default.
      Ixway.Gateway.CapabilityScores,
      Ixway.Gateway.RoutingPolicy,
      # Fills `CapabilityScores` at boot and again whenever
      # `Ixway.Capabilities.RefreshWorker` signals, on every node.
      Ixway.Capabilities.Refresher,
      # Predictive displacement, a separate decision from the shed valve below.
      Ixway.Gateway.EconomicAdmission,
      Ixway.Gateway.InFlight,
      Ixway.Gateway.Dispatch,
      # The trainer owns Postgres; `Gateway.LatencyPredictor` owns only bounded
      # ETS inference, which is what preserves the iron rule.
      Ixway.Latency.Trainer,
      # Mirrors peer in-flight depths for the cluster leg of saturation. After
      # InFlight, whose local counters its ticks read.
      Ixway.Gateway.FleetDepth,
      # The overload shed valve: monitors chat-path processes so a killed
      # handler can never leak an in-flight slot.
      Ixway.Gateway.Admission,
      Ixway.Gateway.PolicyCache,
      Ixway.Gateway.BillingPolicy,
      Ixway.Pricing.Table,
      Ixway.Latency.Rolling,
      # Long-run speed from the hour buckets, beside the rolling window;
      # owns the ETS table `Gateway.SpeedEstimate` reads.
      Ixway.Latency.Baseline,
      Ixway.Routing.Planner,
      Ixway.Routing.Allocation,
      # An accelerator, not state: a cold table reproduces identical bytes
      # (`Ixway.Shape`), and it is capped by bytes as well as by entries.
      Ixway.Shape.Cache,
      # Which arm each live session is on — decided once, kept for its life.
      Ixway.Shape.Sessions,
      Ixway.PromptCache.Quality,
      Ixway.PromptCache.Sessions,
      # Exact-before-similarity cache; its quality gate defaults closed.
      Ixway.SemanticCache,
      # The originals lossy families replaced, for `ixway_retrieve` to hand
      # back. Per node, TTL-swept, refuses rather than evicts.
      Ixway.Shape.Originals
    ]
  end

  # The observation plane and the surfaces that read it. Ordered by what
  # consumes what, and ending with the endpoint.
  defp background do
    [
      {Task.Supervisor, name: Ixway.RuntimeLifecycle.Tasks},
      Ixway.RuntimeLifecycle,
      Ixway.OperationalEvents,
      Ixway.RuntimeMetrics,
      Ixway.Fleet.EnginePoller,
      Ixway.Pricing.ResourceWindow,
      Ixway.Billing.Projector,
      Ixway.Observe.DerivePressure,
      # Where the writer stores a batch's blocks and captures across
      # connections (ADR-0143); before the writer, which starts its tasks.
      {Task.Supervisor, name: Ixway.Observe.Writer.TaskSupervisor},
      # Owns the ledger chain, so it must be alive before the pipeline's
      # batcher calls it.
      Ixway.Observe.Writer,
      # The ephemeral labeling slot (ADR-0031, ADR-0072): a refusal rather
      # than a queue when taken, because a queue deep enough to hold a backlog
      # would be a queue holding prompt text.
      Ixway.Observe.Extract.Ephemeral,
      # What deferred routing judges read, held in memory between settlement
      # and the judge (ADR-0283). Before the pipeline, which fills it.
      Ixway.Observe.Routing.Handoff,
      Ixway.Observe.Pipeline,
      # External OTLP is untrusted and may burst independently of model
      # traffic, so it never shares admission or a connection checkout with
      # ledger settlement.
      Ixway.Execution.Ingest.Pipeline,
      # Both fold the pipeline's output once per node rather than once per
      # viewer, so a dashboard viewer's work scales with wall-clock time
      # rather than with request rate: Overview the figures, TailDigest the
      # rows.
      Ixway.Observe.Overview,
      Ixway.Org.WorkforceSnapshots,
      Ixway.Observe.TailDigest,
      Ixway.Fleet.Traffic,
      # Gives every virtual key and every observed application a principal, so
      # the org tree is complete on day one.
      Supervisor.child_spec({Task, &Ixway.Org.seed_default_principals/0},
        id: Ixway.Org.KeySeed,
        restart: :temporary
      ),
      # Fills `Ixway.Gateway.RoutingPolicy` from the org model and keeps it
      # coherent: boot-warm, org/key events, and a sixty-second sweep for the
      # effective-dated changes no event announces (ADR-0086). Its Postgres
      # read is off the request path by namespace, not by exception.
      Ixway.Org.RoutingPolicy.Projector,
      {Task.Supervisor, name: Ixway.Observe.Routing.Escalation.TaskSupervisor},
      Ixway.Observe.Routing.Escalation.State,
      {Task.Supervisor, name: Ixway.Routing.Intelligence.TaskSupervisor},
      Ixway.Routing.Intelligence.State,
      Ixway.Routing.Intelligence.Campaigns,
      # Pushes the same registry `/metrics` serves to an OTLP collector; idle
      # unless an endpoint is configured.
      Ixway.Metrics.OTLP
    ] ++
      [
        {Tayori,
         repo: Ixway.Repo,
         pubsub: Ixway.PubSub,
         locales: [{"en", "English"}],
         modules: [:changelog],
         features: [],
         oban: Oban,
         scheduler: Application.get_env(:ixway, Ixway.News, [])[:scheduler] != false}
      ] ++ Ixway.Extensions.children() ++ [IxwayWeb.Endpoint]
  end

  @impl true
  def stop(_state), do: :telemetry.detach(Ixway.Agents.Provider)

  @impl true
  def config_change(changed, _new, removed) do
    IxwayWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
