defmodule IxwayWeb.Router do
  @moduledoc "Routes application, browser and API requests through their authentication and disclosure pipelines."

  use IxwayWeb, :router

  import IxwayWeb.UserAuth
  import IxwayWeb.MCP.OAuth, only: [require_enabled: 2]

  alias Ixway.Security.ClaudeSubscriptionCredential
  alias IxwayWeb.Plugs.SensitiveRouterAction

  # Phoenix emits the action's exception before unwinding to the endpoint.
  # Install a redaction boundary inside dispatch for these requests, using
  # the same compiled route, pipeline and telemetry as ordinary requests.
  @spec call(conn :: Plug.Conn.t(), opts :: term()) :: Plug.Conn.t()
  def call(%Plug.Conn{private: %{ixway_claude_subscription_redacted: true}} = conn, _opts) do
    %{method: method, path_info: path_info, host: host} = conn = prepare(conn)
    decoded = Enum.map(path_info, &URI.decode/1)

    case __match_route__(method, decoded, host) do
      {metadata, prepare, route_plugs, action} ->
        Phoenix.Router.__call__(
          conn,
          metadata,
          prepare,
          guarded_pipeline(route_plugs),
          {SensitiveRouterAction, action}
        )

      :error ->
        raise Phoenix.Router.NoRouteError, conn: conn, router: __MODULE__
    end
  end

  def call(conn, opts), do: super(conn, opts)

  defp guarded_pipeline(route_plugs) do
    fn conn -> ClaudeSubscriptionCredential.guard(conn, fn -> route_plugs.(conn) end) end
  end

  # The baseline covers LiveView's websocket and Tailwind's injected styles.
  #
  # There is deliberately no `script-src`, so scripts fall back to
  # `default-src 'self'` — which means **inline `<script>` never runs**. That is
  # the intended posture, but the failure is completely silent: the browser
  # refuses the script and the server still sees a normal 200. It already cost
  # a dead theme toggle for the life of the repo (fixed by moving it to
  # `assets/js/theme.js`, which is same-origin and so satisfies `'self'`).
  # Colocated LiveView hooks are safe — they compile into app.js — but any
  # hand-written inline script will no-op.
  #
  # In dev, and only in dev, Tidewave's toolbar host is allowed. It was being
  # blocked by the same fallback, which is why the MCP browser tooling could
  # never attach. Resolved at COMPILE time, so a production build cannot carry
  # the exception even by misconfiguration.
  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :bind_passkey_browser
    plug :fetch_live_flash
    plug IxwayWeb.DeviceCookie
    plug :put_root_layout, html: {IxwayWeb.Layouts, :root}
    plug :protect_from_forgery
    # Keep the production floor literal so static security checks can inspect it.
    # `connect-src` stays last: the dev Tidewave exception appends to it.
    plug :put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'self'; base-uri 'self'; form-action 'self'; object-src 'none'; frame-ancestors 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; connect-src 'self' ws: wss:"
    }

    if Application.compile_env(:ixway, :dev_routes), do: plug(:allow_tidewave_browser)

    plug :fetch_current_scope_for_user
  end

  defp bind_passkey_browser(%{method: "GET", request_path: "/users/log-in/passkey"} = conn, _) do
    if get_session(conn, :passkey_browser),
      do: conn,
      else:
        put_session(
          conn,
          :passkey_browser,
          Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        )
  end

  defp bind_passkey_browser(conn, _), do: conn

  if Application.compile_env(:ixway, :dev_routes) do
    defp allow_tidewave_browser(conn, _opts) do
      [policy] = get_resp_header(conn, "content-security-policy")

      policy =
        String.replace(
          policy,
          "; connect-src",
          "; script-src 'self' https://tidewave.ai; connect-src"
        ) <> " https://tidewave.ai"

      put_resp_header(conn, "content-security-policy", policy)
    end
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :admin_api do
    plug :accepts, ["json"]
    plug IxwayWeb.Plugs.AdminAuth
    plug IxwayWeb.Plugs.Parsers, phase: :authenticated
  end

  # The control MCP (ADR-0281). No `:accepts`: MCP clients ask for
  # `application/json, text/event-stream`, and a legacy client probing for an
  # event stream with `Accept: text/event-stream` must get the transport's
  # 405, not a negotiation 406. `IxwayWeb.MachineApi` already fixed the error
  # format to JSON; Phantom answers a request as an event stream.
  pipeline :mcp_api do
    plug :put_format, "json"
  end

  pipeline :telemetry_api do
    plug :accepts, ["json"]
    plug IxwayWeb.Plugs.TelemetryAuth
    plug IxwayWeb.Plugs.Parsers, phase: :authenticated
  end

  # ADR-0085 decision 5: the gateway's own three credential headers, resolved
  # from the key ETS. What sits behind it is a control endpoint scoped to the
  # key that made the request, not a proxied model call.
  pipeline :gateway_key_api do
    plug :accepts, ["json"]
    plug IxwayWeb.Plugs.GatewayKeyAuth
    plug IxwayWeb.Plugs.Parsers, phase: :authenticated
  end

  # Version-matched, non-secret developer contracts. These routes deliberately
  # use no browser session and no JSON accept negotiation: health checkers and
  # harness bootstrap clients should not need cookies or a particular Accept
  # header before they can discover how to authenticate.
  scope "/", IxwayWeb do
    get "/.well-known/ixway", DeveloperContractController, :instance
    get "/openapi.json", DeveloperContractController, :openapi
    get "/conformance/v1", DeveloperContractController, :conformance
    get "/conformance/v1/client-contract.json", DeveloperContractController, :client_contract

    get "/conformance/v1/streaming-contract.json",
        DeveloperContractController,
        :streaming_contract

    get "/conformance/v1/economics-contract.json",
        DeveloperContractController,
        :economics_contract

    get "/conformance/v1/management-contract.json",
        DeveloperContractController,
        :management_contract

    get "/healthz", DeveloperContractController, :health
    get "/readyz", DeveloperContractController, :ready
  end

  # Service management has no browser session or deployment-admin bearer. Each
  # action validates its own installation-scoped credential and operation scope.
  scope "/internal/management/v2", IxwayWeb do
    pipe_through [:api]
    get "/runtime/metrics", ManagementController, :scoped_runtime_metrics
    get "/runtime/metrics/tenant", ManagementController, :tenant_runtime_metrics
  end

  scope "/internal/management/v1", IxwayWeb do
    pipe_through [:api]
    get "/capabilities", ManagementController, :capabilities
    get "/runtime/metrics", ManagementController, :runtime_metrics
    get "/runtime/durability", ManagementController, :runtime_durability
    get "/runtime", ManagementController, :runtime
    post "/runtime/drain", ManagementController, :drain_runtime
    post "/bootstrap", ManagementController, :bootstrap
    post "/directory/bind", ManagementController, :bind_identity
    get "/authority/challenge", ManagementController, :authority_challenge
    post "/authority", ManagementController, :publish_authority
    post "/authority/manifests/pages", ManagementController, :stage_authority_manifest
    post "/authority/manifests/discard", ManagementController, :discard_authority_manifest
    post "/authority/manifests/publish", ManagementController, :publish_authority_manifest
    post "/directory/revoke", ManagementController, :revoke_identity
    post "/directory/policy", ManagementController, :identity_policy
    get "/operations/:id", ManagementController, :operation
    get "/usage/receipts", ManagementController, :usage_receipts
    post "/usage/acknowledge", ManagementController, :usage_acknowledge
    post "/usage/control", ManagementController, :usage_control
  end

  scope "/auth", IxwayWeb do
    pipe_through [:browser]
    post "/enrollment/confirm", OIDCController, :confirm
    post "/:provider/enroll", OIDCController, :enroll
    get "/:provider/continue", OIDCController, :continue_enrollment
    get "/:provider", OIDCController, :request
    get "/:provider/callback", OIDCController, :callback
  end

  pipeline :control_mcp_oauth do
    plug :require_enabled
    plug IxwayWeb.Plugs.Parsers, phase: :routed
  end

  scope "/users/mcp", IxwayWeb.MCP do
    pipe_through [:control_mcp_oauth, :browser]
    get "/authorize", OAuthConsentController, :authorize, log: false
    get "/consent", OAuthConsentController, :consent, log: false
    post "/consent", OAuthConsentController, :decide, log: false
    get "/continue", OAuthConsentController, :continue, log: false
  end

  # Authorization server endpoints use OAuth discovery and response formats.
  scope "/", IxwayWeb.MCP do
    pipe_through [:mcp_api, :control_mcp_oauth]
    get "/.well-known/oauth-protected-resource/api/mcp", OAuthTokenController, :resource_metadata
    get "/.well-known/oauth-authorization-server", OAuthTokenController, :server_metadata

    post "/oauth/mcp/token", OAuthTokenController, :token,
      log: false,
      private: %{ixway_mcp_oauth_token: true}
  end

  # The control MCP: one endpoint, every method answered (or refused) by the
  # transport. `log: false` keeps tool arguments out of the dispatch log.
  scope "/api/mcp", IxwayWeb do
    pipe_through [:mcp_api]

    post "/", MCP.Transport, [], log: false
    # Every other method is the transport's 405, as JSON.
    match :*, "/", MCP.Transport, [], log: false
  end

  scope "/api/admin", IxwayWeb do
    pipe_through [:api, :admin_api]

    get "/routing/allocations/:backend", AllocationController, :show
    post "/routing/allocations/:backend/fence", AllocationController, :fence
    post "/routing/allocations/:backend/release", AllocationController, :release
    get "/keys", AdminController, :keys
    post "/keys", AdminController, :create_key
    post "/harness-bundles", AdminController, :create_harness_bundle
    patch "/keys/:name", AdminController, :update_key
    delete "/keys/:name", AdminController, :revoke_key
    post "/pricing", AdminController, :create_price
    get "/billing/:scope_id", BillingController, :index
    post "/billing/:scope_id", BillingController, :create
    post "/billing/:scope_id/preview", BillingController, :preview
    get "/billing/:scope_id/:id", BillingController, :show
    post "/billing/:scope_id/:id/transition", BillingController, :transition
    post "/webhooks", AdminController, :create_webhook
    get "/settings", AdminController, :settings
    put "/settings/:key", AdminController, :update_setting
    delete "/settings/:key", AdminController, :reset_setting
    get "/secrets", AdminController, :secrets
    get "/subscriptions", SubscriptionController, :index
    put "/subscriptions/:id/quota", SubscriptionController, :observe

    get "/codex-accounts", CodexAccountController, :index
    post "/codex-accounts", CodexAccountController, :create
    put "/codex-accounts/:id", CodexAccountController, :replace
    patch "/codex-accounts/:id", CodexAccountController, :policy
    post "/codex-accounts/:id/:action", CodexAccountController, :transition
    post "/secrets", AdminController, :create_secret
    delete "/secrets/:name", AdminController, :delete_secret
    get "/operations", AdminController, :operations
    post "/operations", AdminController, :create_operation
    delete "/operations/:operation_id", AdminController, :cancel_operation
    # The query surface (ADR-0068) over the same bearer —
    # what Ask plans against and runs through.
    get "/query/describe", QueryController, :describe
    post "/query", QueryController, :run
    # The org model, administered with the same posture
    # as projects — create and update, retire rather than delete.
    get "/org/tree", OrgAdminController, :tree
    get "/org/principals", OrgAdminController, :principals
    post "/org/principals", OrgAdminController, :create_principal
    patch "/org/principals/:principal_id", OrgAdminController, :update_principal
    get "/org/units", OrgAdminController, :units
    post "/org/units", OrgAdminController, :create_unit
    patch "/org/units/:unit_id", OrgAdminController, :update_unit
    get "/org/principals/:principal_id/memberships", OrgAdminController, :memberships
    post "/org/memberships", OrgAdminController, :create_membership
    delete "/org/memberships/:membership_id", OrgAdminController, :end_membership
    get "/org/identities", OrgAdminController, :identities
    post "/org/identities", OrgAdminController, :claim_identity
    delete "/org/identities/:identity_id", OrgAdminController, :release_identity
    post "/org/enterprise-posture", OrgAdminController, :enterprise_posture
    get "/projects", AdminController, :projects
    post "/projects", AdminController, :create_project
    patch "/projects/:project_id", AdminController, :update_project

    post "/projects/:project_id/telemetry-credentials",
         AdminController,
         :create_telemetry_credential

    get "/projects/:project_id/telemetry-credentials",
        AdminController,
        :telemetry_credentials

    delete "/projects/:project_id/telemetry-credentials/:credential_id",
           AdminController,
           :revoke_telemetry_credential
  end

  # ADR-0085 decision 6: `/v1/ixway/` is a reserved prefix, and the first
  # `/v1` path answered by a controller rather than by
  # `IxwayWeb.Plugs.Gateway`. The plug yields it deliberately; see the
  # carve-out in `claim_or_pass/2`.
  scope "/v1/ixway", IxwayWeb do
    pipe_through [:api, :gateway_key_api]

    post "/quotes", EconomicsController, :quote, log: false
    get "/requests/:id", EconomicsController, :receipt
    get "/system-one/models", EconomicsController, :models
    get "/subscription-usage", SubscriptionUsageController, :index
    post "/compaction-advice", EconomicsController, :advice, log: false
    post "/feedback", RoutingFeedbackController, :create
    post "/batches", BatchController, :create
    get "/batches/:id", BatchController, :show
    get "/batches/:id/results/:custom_id", BatchController, :result
    post "/batches/:id/cancel", BatchController, :cancel
  end

  # The never-HTML rule holds under the carve-out too: nothing beneath the
  # reserved prefix may answer with HTML. Deliberately in no pipeline — `:accepts`
  # would raise `Phoenix.NotAcceptableError` on a client that asked for HTML,
  # and this catch-all exists precisely for the request nobody expected.
  scope "/v1/ixway", IxwayWeb do
    match :*, "/", RoutingFeedbackController, :not_found
    match :*, "/*path", RoutingFeedbackController, :not_found
  end

  scope "/api/telemetry", IxwayWeb do
    pipe_through [:api, :telemetry_api]

    post "/outcomes", ExecutionAnnotationController, :outcome
    post "/feedback", ExecutionAnnotationController, :feedback
    post "/artifacts", ExecutionAnnotationController, :artifact
  end

  # Other scopes may use custom stacks.
  # scope "/api", IxwayWeb do
  #   pipe_through :api
  # end

  # Prometheus/OpenMetrics exposition. Deliberately in no pipeline: a scraper
  # sends no cookie, wants no CSRF token, and its `Accept` header
  # (`application/openmetrics-text;…,text/plain;…;q=0.5,*/*;q=0.1`) is not
  # something `:accepts` resolves the way it means. Authorization is
  # `Ixway.Metrics.Access`'s, applied in the controller so that "the endpoint
  # is disabled" and "you may not read it" can answer differently.
  scope "/", IxwayWeb do
    get "/metrics", MetricsController, :index
  end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:ixway, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard",
        metrics: false,
        additional_pages: [metrics: IxwayWeb.DashboardMetricsPage]

      forward "/mailbox", Plug.Swoosh.MailboxPreview

      get "/design/preview/:card", IxwayWeb.Dev.DesignPreviewController, :show

      live_session :dev_design,
        on_mount: [{IxwayWeb.UserAuth, :mount_current_scope}] do
        live "/design", IxwayWeb.Dev.DesignCatalogLive, :index
      end
    end
  end

  ## Authentication routes

  scope "/", IxwayWeb do
    pipe_through [:browser, :require_authenticated_user]

    # Backends became Providers & Models (ADR-0248). Matched before
    # `/configure/:area` below, so the old address redirects, query intact.
    get "/", RedirectController, :home
    get "/me/applications", RedirectController, :my_applications
    get "/tail", RedirectController, :live_requests
    get "/fleet/traffic", RedirectController, :gateway
    get "/gateway/performance", RedirectController, :gateway_performance
    get "/gateway/route-inspector", RedirectController, :route_inspector
    get "/configure/backends", RedirectController, :providers

    # Composition, MCP servers and Network moved under Organization › Observe
    # › Agents. `/agents` opens its first page. Query strings are kept.
    get "/agents", RedirectController, :agents
    get "/composition", RedirectController, :agents
    get "/mcp-servers", RedirectController, :agents
    get "/mcp-servers/:server", RedirectController, :agents
    get "/network", RedirectController, :agents
    get "/network/hosts/:host", RedirectController, :agents
    get "/network/categories/:category", RedirectController, :agents

    # Repetition became Recurring work's Repeats method. Matched before
    # `/efficiency/:id` below; the query string and its old week are kept.
    get "/efficiency/repetition", RedirectController, :repetition

    # The layout adds Ask's drawer beside every page in this session — a
    # sticky nested LiveView, so it survives live navigation (ADR-0141).
    # `SavedViews.Hook` knows which saved view a page is on (ADR-0217).
    get "/demo", DemoController, :show
    get "/me/jobs/:id/results/:custom_id", JobResultController, :show

    live_session :require_authenticated_user,
      session: {IxwayWeb.UserAuth, :dashboard_session, []},
      on_mount: [
        {IxwayWeb.UserAuth, :require_authenticated},
        IxwayWeb.NavState,
        IxwayWeb.SavedViews.Hook,
        {Jumon.Live, IxwayWeb.Commands},
        IxwayWeb.NewsResolver,
        IxwayWeb.NewsBell
      ],
      layout: {IxwayWeb.Layouts, :dashboard} do
      live "/news", NewsLive, :index
      live "/workspace", WorkspaceLive, :index
      live "/workspace/requests/:id", WorkspaceLive, :request
      live "/users/security", UserLive.Settings, :security
      live "/users/security/passkeys", UserLive.Passkeys, :manage

      # Personal reads the viewer's own custody, independently of their global
      # role. Keys use the two-family inventory; Connect is its separate wizard.
      live "/me", Me.OverviewLive, :index
      live "/me/sessions", Me.SessionsLive, :index
      live "/me/requests", Me.RequestsLive, :index
      live "/me/outputs", Me.OutputsLive, :index
      live "/me/findings", Me.FindingsLive, :index
      live "/me/jobs", Me.JobsLive, :mine
      live "/me/jobs/cloud-agent", CloudAgentLive, :index
      live "/me/keys", ApiKeysLive, :index
      live "/me/keys/connect", HarnessLive, :index

      # Configure. Access is the accounts-and-roles page; every other area
      # opens the settings section that held its controls.
      live "/configure/access", AccessLive, :index
      # Control-MCP plans and credential pages (ADR-0281 decisions 5 and 6),
      # matched before `/configure/:area`.
      live "/configure/mcp-changes", MCPChangesLive, :index
      live "/configure/mcp-changes/credential/:token", MCPCredentialEntryLive, :show
      live "/configure/mcp-changes/:plan_id", MCPChangesLive, :show
      live "/configure/:area", SettingsLive, :index
      live "/users/settings", UserLive.Settings, :edit
      live "/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email

      # The whole dashboard exposes operational data — models, spend, session
      # ids, backend topology, raw captured bodies — so every page lives in
      # this existing authenticated live_session. The :require_authenticated
      # on_mount redirects anonymous visitors to log-in and provides the
      # current_scope each LiveView renders with.
      live "/organization", OverviewLive, :index
      live "/gateway", TrafficLive, :index
      live "/requests", RequestLive.Index, :index
      live "/requests/:id", RequestLive.Show, :show
      live "/sessions", SessionLive.Index, :index
      live "/sessions/:id", SessionLive.Show, :show
      live "/turns", TurnLive.Index, :index
      live "/applications", ApplicationLive.Index, :index
      live "/applications/:app_id/runs", ApplicationLive.Runs, :index
      live "/applications/:app_id/runs/:trace_id", ApplicationLive.Show, :show
      live "/insights", InsightsLive, :index
      live "/efficiency", EfficiencyLive, :index
      live "/efficiency/library", EfficiencyLive, :library
      live "/efficiency/:id", EfficiencyLive, :show
      # Organization › Observe › Agents: one entry, a tab per page.
      live "/agents/composition", CompositionLive, :index
      live "/agents/skills", SkillsLive, :index
      live "/agents/skills/:skill", SkillLive, :show
      live "/agents/mcp-servers", MCPLive, :index
      live "/agents/mcp-servers/:server", MCPServerLive, :show
      live "/agents/network", NetworkLive, :index
      live "/agents/network/hosts/:host", NetworkTargetLive, :host
      live "/agents/network/categories/:category", NetworkTargetLive, :category
      live "/agents/bill-of-materials", AIBOMLive, :index
      live "/routing", RoutingLive, :index
      live "/fleet", FleetLive, :index
      live "/gateway/queue", QueueLive, :index
      live "/workload", WorkloadLive, :index
      live "/workload/jobs", ProjectJobsLive, :project
      live "/spend", SpendLive, :index
      # A Cost task rather than a place to watch, so it is a tab beside Spend
      # (and linked from Savings) and has no sidebar entry of its own.
      live "/spend/reconcile", ReconcileLive, :index
      live "/cache", CacheLive, :index
      live "/savings", SavingsLive, :index
      live "/billing", BillingLive, :index
      live "/waste", WasteLive, :index
      live "/inference-debt", InferenceDebtLive, :index
      live "/explore", ExploreLive, :index
      # The reader's saved views (ADR-0217): off-nav, like Explore, and open
      # to any signed-in account, since each lists only its own.
      live "/views", SavedViewsLive, :index
      live "/dashboards", DashboardLive.Index, :index
      live "/dashboards/:id", DashboardLive.Show, :show
      live "/ask", AskLive, :index
      live "/api-docs", APIReferenceLive, :index
      # The configuration guide (`Ixway.Docs`): any signed-in account, like
      # /api-docs, so it lives in this authenticated session.
      live "/docs", DocsLive, :home
      live "/docs/ixway", DocsLive, :index
      live "/docs/:page", DocsLive, :show
      live "/workforce", WorkforceLive, :index
      live "/outputs", OutputLive.Index, :index
      live "/outputs/:id", OutputLive.Show, :show
    end

    # The old addresses, redirected for one release (ADR-0212).
    get "/configure", RedirectController, :configure
    get "/settings", RedirectController, :settings
    get "/access", RedirectController, :access
    get "/keys", RedirectController, :keys
    get "/connect", RedirectController, :connect

    forward "/extensions", Extensions

    post "/users/home-space", SidebarModeController, :home
    post "/users/sidebar-mode", SidebarModeController, :update
    post "/users/verify-mfa", UserSessionController, :verify_mfa
    post "/users/update-password", UserSessionController, :update_password

    # A query result as CSV, re-run under the viewer's scope and the same
    # caps as /explore (ADR-0068, saved queries and export).
    post "/platform-usage/events", PlatformAnalyticsController, :create, log: false
    get "/users/settings/account-data/:snapshot", AccountDataController, :show
    get "/configure/access/audit.json", AuditExportController, :index
    get "/explore/export.csv", ExploreExportController, :csv

    # One of /spend's tables as CSV, over the page's own filter, and the
    # savings statement over the bounds the page resolved. Same pipeline as
    # the explore export: the browser session, never a bearer token.
    get "/spend/export.csv", SpendExportController, :csv
    get "/savings/statement.csv", SavingsExportController, :csv
    # The AI bill of materials over the page's own filter, as CycloneDX JSON
    # or one of its tables as CSV.
    get "/agents/bill-of-materials/export", AIBOMExportController, :show
  end

  scope "/", IxwayWeb do
    pipe_through [:browser]

    live_session :current_user,
      on_mount: [{IxwayWeb.UserAuth, :mount_current_scope}] do
      live "/users/register", UserLive.Registration, :new
      live "/users/log-in", UserLive.Login, :new
      live "/users/log-in/recovery", UserLive.Login, :recovery
      live "/users/log-in/authenticator", UserLive.LoginMFA, :new
      live "/users/log-in/passkey", UserLive.Passkeys, :sign_in
      live "/users/log-in/:token", UserLive.Confirmation, :new
    end

    post "/users/log-in/passkey", UserSessionController, :passkey, log: false
    post "/users/log-in/authenticator", UserSessionController, :complete_mfa, log: false
    post "/users/log-in", UserSessionController, :create, log: false
    delete "/users/log-out", UserSessionController, :delete
  end
end
