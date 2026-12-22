defmodule IxwayWeb.MachineApi do
  @moduledoc """
  Which request paths belong to a machine client, and how an error reaches one.

  ## Why ownership moved out of the plug

  The rule that an API path is never answered with HTML was enforced inside
  `IxwayWeb.Plugs.Gateway`, which is the right place for every failure the
  gateway produces and no place at all for the ones above it. The endpoint
  mounts `Plug.Static`, the dev code reloader and the OTLP lane *ahead* of the
  proxy, and a failure in any of them answers the client before the gateway's
  error surface exists at all.

  This is not hypothetical. A half-written LiveView made
  `Phoenix.CodeReloader` answer a streaming client with its HTML compile-error
  page under a 500, mid-run, for an edit in a file the request never touched.
  Every gateway protection was present and none of it ran, because all of it
  was mounted below the plug that failed.

  So ownership lives here, once, and four readers ask it: the gateway plug
  (which paths it claims), `IxwayWeb.Plugs.SensitiveErrorBoundary` and
  `IxwayWeb.ErrorJSON` (which envelope an error body takes, through
  `error_body/3`) and `call/2` below (which requests must never be handed an
  HTML error page). Adding a served root means adding it *here*.
  A second spelling is how the case-insensitive `/V1` hole opened, and the
  reason ADR-0113 collapsed the tool vocabularies into one projection.

  ## The plug

  `call/2` marks a machine request's response format as JSON before anything
  that can fail has run. Phoenix.Endpoint.RenderErrors honours a format
  already on the conn and negotiates only when none is set; left to negotiate
  it falls back to the **first** configured format — `html` — for any client
  whose `Accept` it cannot match. That includes every SSE client asking for
  `text/event-stream`, which is to say every streaming client we serve. So the
  HTML fallback was reachable on the proxy surface in *all* environments, not
  just the dev one the compile error exposed.

  Marking costs one regex per request and removes the fallback. It sets only
  the error format: a served response still writes its own content type.

  ## Two error shapes, one decision

  A machine path is either a provider dialect or one of ixway's own surfaces
  (ADR-0136). A dialect path — `/v1/messages`, `/v1/chat/completions` and the
  rest the gateway serves — answers in its vendor's shape, because the
  harness on the other end parses it with the vendor's SDK. Every other
  machine path — `/api/*`, `/v1/ixway/*`, `/v1/systemone`, `/v1/traces`,
  `/mcp` — answers `IxwayWeb.ErrorEnvelope`. `dialect?/1` draws that line and
  `error_body/3` applies it, so a failure no surface anticipated still reaches
  each client in the shape it parses.
  """

  @behaviour Plug

  alias Ixway.Dialect.Gemini
  alias IxwayWeb.ErrorEnvelope
  alias Plug.Conn.Status

  # Path roots the gateway owns in bare form. Requests under them are answered
  # by the gateway even when no route matches, rather than falling through to
  # Phoenix.
  @api_roots ~w(/messages /models /chat /completions /embeddings /responses /v1beta /claude-subscription)

  # The one path root under `/v1` the gateway does not claim (ADR-0085
  # decision 6), in `normalize_path/1`'s bare form.
  @reserved_prefix "/ixway"

  # The retrieval channel. A machine surface, and deliberately
  # *not* part of `api_surface?/1`: the gateway plug is mounted before
  # `IxwayWeb.Plugs.Retrieval`, so claiming `/mcp` there would 404 the channel
  # before it ever ran.
  @retrieval_path "/mcp"

  # ixway's own API surfaces outside `/v1`: the admin API, the control MCP
  # at `/api/mcp` (ADR-0281; distinct from the retrieval `/mcp` below) and
  # the delayed annotation endpoints. A trailing slash on purpose —
  # `/api-docs` is a dashboard page.
  @own_api_prefix "/api/"
  @management_prefix "/internal/management/"

  # The unary System One lane and the OTLP receiver sit under `/v1` but are
  # ixway's, not a provider's. Bare-form for System One, which
  # `IxwayWeb.Plugs.SystemOne` matches through `normalize_path/1`; the OTLP
  # receiver claims only its exact path.
  @system_one_path "/systemone"
  @traces_path "/v1/traces"
  @logs_path "/v1/logs"

  @v1_prefix ~r{^/+v1(/|$)}i
  @leading_slashes ~r{^/+}
  @doubled_v1 ~r{^(/v1)+/}i
  @anthropic_path ~r{/(?:v1/)*(?:messages)(?:/|$)}i
  @gemini_operation ~r{\A/models/[^/]+(?::|%3A)[A-Za-z]+\z}

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{request_path: path} = conn, _opts) do
    normalized = normalize_path(path)

    cond do
      api_surface?(path, normalized) ->
        conn
        |> Phoenix.Controller.put_format("json")
        |> Plug.Conn.put_private(:ixway_log_level, :debug)
        |> mark_claude_subscription(normalized)

      ixway_surface?(path) ->
        Phoenix.Controller.put_format(conn, "json")

      true ->
        conn
    end
  end

  @doc """
  The level `Phoenix.Logger` writes this request's two lines at — the
  endpoint's `Plug.Telemetry` `:log` callback.

  `:debug` on the API surface, `:info` everywhere else. The proxy is the
  deployment's request rate. At `:info`, which production runs, every proxied
  request wrote two lines through the default `:logger` handler, and that
  handler turns synchronous once ten messages queue (`sync_mode_qlen`). Under
  load, every request process then waited on one stdout writer. The same
  facts are on `/metrics` and in the ledger, so the line carried nothing a
  proxy operator lacked. Dev logs at `:debug` and still prints it.

  Read from a private key `call/2` sets, so the start and stop events cost a
  map lookup rather than another regex. A conn that never passed `call/2`
  logs at `:info`.
  """
  @spec log_level(conn :: Plug.Conn.t()) :: Logger.level()
  def log_level(%Plug.Conn{private: %{ixway_log_level: level}}), do: level
  def log_level(%Plug.Conn{}), do: :info

  @doc """
  Whether a machine client sent this request, for any of ixway's machine
  surfaces.

  Broader than `api_surface?/1` by ixway's own surfaces outside the gateway's
  claim: the retrieval channel, the admin and annotation APIs under `/api/`,
  and the bare System One path. No browser reaches any of them and each
  parses every response as JSON — an admin client posting malformed JSON
  with curl's `Accept: */*` used to be answered with Phoenix's HTML 400.
  """
  @spec machine?(request_path :: String.t()) :: boolean()
  def machine?(request_path),
    do: api_surface?(request_path) or ixway_surface?(request_path)

  @doc """
  Whether this is one of ixway's own API surfaces, whose errors take
  `IxwayWeb.ErrorEnvelope` rather than a provider's shape (ADR-0136).

  `/api/*` (including the control MCP at `/api/mcp`), the reserved
  `/v1/ixway/*` prefix, `/v1/systemone`, the OTLP receivers at `/v1/traces`
  and `/v1/logs`,
  and the retrieval channel.
  """
  @spec ixway_surface?(request_path :: String.t()) :: boolean()
  def ixway_surface?(request_path) do
    String.starts_with?(request_path, [@own_api_prefix, @management_prefix]) or
      reserved_prefix?(request_path) or
      normalize_path(request_path) == @system_one_path or
      request_path in [@traces_path, @logs_path] or
      retrieval?(request_path)
  end

  @doc """
  Whether an error on this path speaks a provider dialect.

  True for what the gateway claims (`api_surface?/1`) minus ixway's own
  surfaces beneath `/v1`. A path that is neither — a dashboard page — is not
  a dialect path either.
  """
  @spec dialect?(request_path :: String.t()) :: boolean()
  def dialect?(request_path),
    do: api_surface?(request_path) and not ixway_surface?(request_path)

  @doc """
  The error body a failure on this path answers with, when all that is known
  is a status and a sentence.

  A dialect path gets its dialect's envelope: Anthropic's, with the `type`
  wrapper, on `/messages`; the bare `{"error": {...}}` every OpenAI-shaped
  dialect shares everywhere else, with the vendor's kind for the status.
  Anything else gets `IxwayWeb.ErrorEnvelope`, typed by
  `IxwayWeb.ErrorEnvelope.type_for_status/1` — a type whose one status is
  the status given, so the pairing holds on this path too.
  """
  @spec error_body(path :: String.t(), status :: Plug.Conn.status(), message :: String.t()) ::
          map()
  def error_body(path, status, message) do
    status = Status.code(status)

    cond do
      not dialect?(path) ->
        ErrorEnvelope.body(ErrorEnvelope.type_for_status(status), message)

      anthropic?(path) ->
        %{"type" => "error", "error" => dialect_error(status, message)}

      gemini?(path) ->
        Gemini.error_envelope(status, message)

      true ->
        %{"error" => dialect_error(status, message)}
    end
  end

  @doc "Send and halt an early request rejection using the path's error envelope."
  @spec reject(conn :: Plug.Conn.t(), status :: Plug.Conn.status(), message :: String.t()) ::
          Plug.Conn.t()
  def reject(%Plug.Conn{} = conn, status, message) do
    body = error_body(conn.request_path, status, message)

    conn
    |> Plug.Conn.put_resp_header("cache-control", "no-store")
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
    |> Plug.Conn.halt()
  end

  # The vendors' own kinds, which is what their SDKs map to exception classes.
  defp dialect_error(status, message),
    do: %{"type" => dialect_kind(status), "message" => message}

  defp dialect_kind(400), do: "invalid_request_error"
  defp dialect_kind(401), do: "authentication_error"
  defp dialect_kind(403), do: "permission_error"
  defp dialect_kind(404), do: "not_found_error"
  defp dialect_kind(413), do: "request_too_large"
  defp dialect_kind(429), do: "rate_limit_error"
  defp dialect_kind(529), do: "overloaded_error"
  defp dialect_kind(status) when status in 400..499, do: "invalid_request_error"
  defp dialect_kind(_status), do: "api_error"

  @doc """
  Whether the gateway claims this path.

  Ownership is the `/v1` prefix every Anthropic and OpenAI SDK emits, plus the
  served roots in bare form (a base_url that already carries `/v1` makes
  `normalize_path/1` hand back a bare path).

  Case-insensitive on the `/v1` prefix. `POST /V1/messages` used to miss the
  claim, fall through to the Phoenix router, and answer with HTML — the exact
  failure the never-HTML rule forbids. A client on a hand-typed `ANTHROPIC_BASE_URL`
  reports it as `Unrecognized token '<'`, with the real cause nowhere in the
  message.
  """
  @spec api_surface?(request_path :: String.t()) :: boolean()
  def api_surface?(request_path), do: api_surface?(request_path, normalize_path(request_path))

  defp api_surface?(request_path, normalized) do
    String.match?(request_path, @v1_prefix) or
      normalized == @reserved_prefix or String.starts_with?(normalized, @reserved_prefix <> "/") or
      Enum.any?(@api_roots, &(normalized == &1 or String.starts_with?(normalized, &1 <> "/")))
  end

  @doc """
  The canonical bare form of a request path.

  `/v1` inversion: Anthropic SDKs append `/v1`, OpenAI SDKs include it,
  and misconfiguration doubles it. Reduce to one spelling before routing.
  """
  @spec normalize_path(path :: String.t()) :: String.t()
  def normalize_path(path) do
    path
    |> String.replace(@leading_slashes, "/")
    |> String.replace(@doubled_v1, "/")
  end

  @doc "Classifies the relay namespace using the gateway's normalized path."
  @spec claude_subscription_route(String.t(), String.t()) ::
          {:claude_subscription, :chat | :count_tokens | :unmatched} | nil
  def claude_subscription_route("POST", "/claude-subscription/v1/messages"),
    do: {:claude_subscription, :chat}

  def claude_subscription_route("POST", "/claude-subscription/v1/messages/count_tokens"),
    do: {:claude_subscription, :count_tokens}

  def claude_subscription_route(_method, "/claude-subscription"),
    do: {:claude_subscription, :unmatched}

  def claude_subscription_route(_method, "/claude-subscription/" <> _),
    do: {:claude_subscription, :unmatched}

  def claude_subscription_route(_method, _path), do: nil

  defp mark_claude_subscription(conn, normalized) do
    case claude_subscription_route(conn.method, normalized) do
      nil -> conn
      route -> Plug.Conn.put_private(conn, :ixway_claude_subscription_route, route)
    end
  end

  @doc """
  Whether `/v1/ixway/*` — the one prefix the gateway yields to the router
  (ADR-0085 decision 6).

  Phoenix routes this prefix literally, so only the canonical raw spelling is
  yielded. Case, slash and doubled-`v1` variants stay on the gateway's JSON
  error surface rather than falling through to an HTML 404.
  """
  @spec reserved_prefix?(request_path :: String.t()) :: boolean()
  def reserved_prefix?(request_path),
    do:
      request_path == "/v1" <> @reserved_prefix or
        String.starts_with?(request_path, "/v1" <> @reserved_prefix <> "/")

  @doc """
  Whether an error body for this path takes Anthropic's envelope.

  A binary choice on purpose, and the one `IxwayWeb.Plugs.SensitiveErrorBoundary`
  has always made: outside `/messages` every dialect ixway serves nests its
  error under a bare `error` key, so the distinction that matters is
  Anthropic's extra `type` wrapper, not which OpenAI-shaped dialect it is.
  """
  @spec anthropic?(request_path :: String.t()) :: boolean()
  def anthropic?(request_path), do: String.match?(request_path, @anthropic_path)

  @doc """
  Whether an error body for this path takes Google's envelope: the Gemini
  API's `/v1beta` root, and its `models/{model}:{method}` operations under
  `/v1` (ADR-0294).
  """
  @spec gemini?(request_path :: String.t()) :: boolean()
  def gemini?(request_path) do
    normalized = normalize_path(request_path)

    normalized == "/v1beta" or String.starts_with?(normalized, "/v1beta/") or
      String.match?(normalized, @gemini_operation)
  end

  defp retrieval?(request_path),
    do: String.trim_trailing(request_path, "/") == @retrieval_path
end
