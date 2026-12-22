defmodule IxwayWeb.Endpoint do
  @moduledoc "HTTP and socket entry point for the gateway and Phoenix application."

  use Phoenix.Endpoint, otp_app: :ixway

  alias Ixway.Security.ClaudeSubscriptionCredential
  alias IxwayWeb.Plugs.{Gateway, SharedScope}

  # Phoenix prepends Plug.SSL before user-declared plugs. Capture the adapter's
  # scheme outside that pipeline: forwarded redirect hints are not evidence of
  # encryption on the management connection. Ordinary gateway paths stay on the
  # existing pipeline without an additional assign or transport-policy lookup.
  @impl Plug
  def call(conn, opts) do
    dispatch = fn conn -> super(conn, opts) end

    # Phoenix dispatches sockets and Plug.SSL before user-declared plugs.
    ClaudeSubscriptionCredential.protect(conn, fn conn, credential ->
      Gateway.with_subscription_credential(conn, credential, fn -> call_scoped(conn, dispatch) end)
    end)
  end

  defp call_scoped(conn, dispatch) do
    case SharedScope.call(conn, []) do
      %{halted: true} = refused -> refused
      permitted -> dispatch.(management_transport(permitted))
    end
  end

  defp management_transport(%{path_info: ["internal", "management", version | _]} = conn)
       when version in ["v1", "v2"],
       do: Plug.Conn.put_private(conn, :ixway_management_transport, conn.scheme)

  defp management_transport(conn), do: conn

  # The session will be stored in the cookie and signed,
  # this means its contents can be read but not tampered with.
  # Set :encryption_salt if you would also like to encrypt it.
  @session_options [
    store: :cookie,
    key: "_ixway_key",
    signing_salt: "pCsjiiQI",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options]],
    longpoll: [connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options]]

  # Serve at "/" the static files from "priv/static" directory.
  #
  # When code reloading is disabled (e.g., in production),
  # the compression options serve the precompressed static files generated
  # by `phx.digest`. Brotli is preferred when the client supports it; gzip is
  # retained as the compatibility fallback.
  plug Plug.Static,
    at: "/",
    from: Application.compile_env(:ixway, :static_asset_app, :ixway),
    brotli: not code_reloading?,
    gzip: not code_reloading?,
    only: IxwayWeb.static_paths(),
    # A release digests root-level files to names such as favicon-<hash>.ico,
    # which `only` (an exact first-segment match) never serves.
    only_matching: ~w(favicon manifest),
    raise_on_missing_only: code_reloading?

  # Before anything above the gateway that can fail. Phoenix.Endpoint.RenderErrors
  # negotiates a format only when none is set, and falls back to the *first*
  # configured format — html — for any `Accept` it cannot match, which includes
  # `text/event-stream`. Marking a machine request json here is what keeps the
  # never-HTML rule true for failures the gateway plug never gets to see.
  plug IxwayWeb.MachineApi

  if Mix.env() == :dev do
    plug Tidewave
  end

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    # Phoenix's own reloader answers a failed compile with an HTML 500 and
    # halts, above the gateway and above every JSON error surface below it.
    # Ours delegates that page to it for a browser and refuses a machine
    # request retryably instead. Still above the gateway on purpose: gateway
    # edits have to keep hot-reloading, since dev also serves proxied traffic.
    plug IxwayWeb.Plugs.CodeReloader
    # Deliberately NOT Phoenix.Ecto.CheckRepoStatus here — it queries Postgres
    # on every request, and dev also serves proxied traffic, so mounting it above the
    # gateway put a database round trip in front of every proxied request in
    # the one environment where the hot path is actually exercised. It is
    # remounted below, after the gateway has claimed its own surface.
    #
    # Code reloading stays above so gateway edits still hot-reload.
  end

  plug Phoenix.LiveDashboard.RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"

  # Proxied requests log at :debug, not :info (`IxwayWeb.MachineApi.log_level/1`
  # says why): two :info lines per request serialize every request process on
  # the logger's stdout writer once production is under load. Named through
  # `log_level/1` below so this option holds no compile-time reference to
  # another module (`mix xref graph --label compile-connected`).
  plug :instrument_request

  # The proxy hot path intercepts before Plug.Parsers on purpose: gateway
  # requests must relay raw iodata and parse only a copy
  # (docs/architecture.md#transport-and-dialects), and Plug.Parsers would
  # consume the body.
  # OTLP also needs the raw body, but is deliberately a separate, Postgres-
  # authenticated and bounded lane. It claims only the exact trace and logs
  # endpoints before the gateway's broader `/v1/*` ownership rule.
  plug IxwayWeb.Plugs.DemoGuard
  plug IxwayWeb.Plugs.TelemetryIngest
  plug IxwayWeb.Plugs.SystemOne
  plug IxwayWeb.Plugs.Gateway
  # The retrieval channel (`POST /mcp`): raw body, key ETS auth,
  # no Postgres — so before the parsers, beside the gateway it serves.
  plug IxwayWeb.Plugs.Retrieval

  # Everything below here is the dashboard, never the proxy: the gateway plug
  # above halts on its own surface.
  if code_reloading? do
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :ixway
  end

  # `Plug.Parsers`, re-raising with the marked connection so a malformed body
  # on a machine path is answered JSON, not negotiated to HTML (ADR-0136).
  # The body reader caps the control MCP's `/api/mcp` bodies (ADR-0281).
  # OAuth forms reach their router gate before parsing.
  plug IxwayWeb.Plugs.Parsers

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug IxwayWeb.AuthSource
  plug IxwayWeb.Router

  @request_id Plug.RequestId.init([])
  @endpoint_telemetry Plug.Telemetry.init(
                        event_prefix: [:phoenix, :endpoint],
                        log: {__MODULE__, :log_level, []}
                      )

  defp instrument_request(%{private: %{ixway_claude_subscription_route: _}} = conn, _opts),
    do: instrument_subscription_request(conn)

  defp instrument_request(conn, _opts) do
    if ClaudeSubscriptionCredential.protected?(conn) do
      instrument_subscription_request(conn)
    else
      conn |> Plug.RequestId.call(@request_id) |> Plug.Telemetry.call(@endpoint_telemetry)
    end
  end

  defp instrument_subscription_request(conn) do
    conn = conn |> Plug.Conn.delete_req_header("x-request-id") |> Plug.RequestId.call(@request_id)

    # Phoenix.Logger reads method, path, status and state. A separately
    # constructed conn also keeps an upstream response echo out of the stop
    # event and omits body, adapter and private state from both events.
    metadata = %{
      conn: %Plug.Conn{
        method: relay_log_method(conn.method),
        request_path: "/claude-subscription",
        resp_headers: []
      },
      options: [log: :debug]
    }

    start = System.monotonic_time()

    :telemetry.execute(
      [:phoenix, :endpoint, :start],
      %{system_time: System.system_time()},
      metadata
    )

    Plug.Conn.register_before_send(conn, fn conn ->
      safe = %{metadata.conn | status: conn.status, state: conn.state}

      :telemetry.execute(
        [:phoenix, :endpoint, :stop],
        %{duration: System.monotonic_time() - start},
        %{metadata | conn: safe}
      )

      conn
    end)
  end

  defp relay_log_method(method) when method in ~w(POST GET HEAD OPTIONS PUT DELETE PATCH),
    do: method

  defp relay_log_method(_method), do: "OTHER"

  # These paths end in a one-time credential: a sign-in link token, an
  # email-change token, or an MCP credential-entry handle.
  @doc false
  @spec log_level(conn :: Plug.Conn.t()) :: Logger.level() | false
  def log_level(%{path_info: ["users", "log-in" | _]}), do: false
  def log_level(%{path_info: ["users", "settings", "confirm-email" | _]}), do: false
  def log_level(%{path_info: ["configure", "mcp-changes", "credential" | _]}), do: false
  def log_level(conn), do: IxwayWeb.MachineApi.log_level(conn)
end
