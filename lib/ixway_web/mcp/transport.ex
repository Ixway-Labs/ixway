defmodule IxwayWeb.MCP.Transport do
  @moduledoc """
  `/api/mcp` — the control MCP over Streamable HTTP (ADR-0281), served by
  `Phantom.Plug` with the Phantom router IxwayWeb.MCP.Router.

  Router-mounted after `Plug.Parsers`, on the management plane: it may read
  Postgres, and nothing on the gateway request path reaches it (`.reach.exs`).
  The shaping-retrieval `/mcp` (`IxwayWeb.Plugs.Retrieval`) is a different
  endpoint and is unchanged.

  This plug refuses, as `IxwayWeb.ErrorEnvelope` bodies, what Phantom would
  otherwise accept:

  1. any method but POST (405): no GET event stream and no DELETE, since
     nothing is kept between requests that a client could resume or end;
  2. a body that is not `application/json` (415);
  3. a batch (400, JSON-RPC `-32600`), so one POST is one call against the
     rate limit, in either era.

  A body over #{div(IxwayWeb.MCP.BodyReader.max_body(), 1024)} KB is refused
  earlier, by `Plug.Parsers` through `IxwayWeb.MCP.BodyReader` (413).

  Phantom then refuses, as JSON-RPC errors: an `Origin` that is present and
  not this deployment's own (403, checked by `own_origin?/1` — a browser page
  cannot drive a person's harness token by DNS rebinding), protocol and
  header errors (400), and, from the router's connect callback, a missing
  or invalid token (401 with a `WWW-Authenticate` challenge). Over the call
  budget is a 429 envelope with `Retry-After`. Successful answers are
  Phantom's: an event stream for a request, 202 for a notification.

  Every request emits `[:ixway, :mcp, :call]` with `%{duration: native}` and
  `%{method, tool, outcome, protocol_version}`. Nothing about the arguments,
  the token or the result is logged.
  """

  @behaviour Plug

  import Plug.Conn

  alias IxwayWeb.ErrorEnvelope
  alias IxwayWeb.MCP.BodyReader

  @rate_limited {__MODULE__, :rate_limited}

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{} = conn, _opts) do
    started = System.monotonic_time()
    Process.delete(@rate_limited)
    {conn, outcome} = serve(conn)

    :telemetry.execute(
      [:ixway, :mcp, :call],
      %{duration: System.monotonic_time() - started},
      Map.put(event(conn), :outcome, outcome)
    )

    halt(conn)
  end

  @doc """
  The options `Phantom.Plug` is called with. GET streams, sessions kept in
  memory and cross-node replication are off: `pubsub` is nil and no
  `Phantom.Tracker` runs.
  """
  @spec phantom_opts() :: map()
  def phantom_opts do
    Phantom.Plug.init(
      router: IxwayWeb.MCP.Router,
      origins: {__MODULE__, :own_origin?, []},
      validate_origin: true,
      validate_session: false,
      pubsub: nil,
      max_request_size: BodyReader.max_body()
    )
  end

  defp serve(conn) do
    with :ok <- check_method(conn),
         :ok <- check_content_type(conn),
         :ok <- check_single(conn) do
      conn =
        conn
        |> register_before_send(&rate_limited/1)
        |> Phantom.Plug.call(phantom_opts())

      {conn, outcome(conn)}
    else
      {:refuse, conn, outcome} -> {conn, outcome}
    end
  end

  defp check_method(%Plug.Conn{method: "POST"}), do: :ok

  defp check_method(conn) do
    conn =
      conn
      |> put_resp_header("allow", "POST")
      |> ErrorEnvelope.reply(
        :method_not_allowed,
        "The Ixway control server accepts only POST. It offers no event stream and no session."
      )

    {:refuse, conn, :method_not_allowed}
  end

  defp check_content_type(conn) do
    with [type | _] <- get_req_header(conn, "content-type"),
         true <- type |> String.downcase() |> String.starts_with?("application/json") do
      :ok
    else
      _other ->
        conn =
          ErrorEnvelope.reply(
            conn,
            :unsupported_media_type,
            "Send the JSON-RPC message as application/json."
          )

        {:refuse, conn, :unsupported_media_type}
    end
  end

  defp check_single(%Plug.Conn{body_params: %{"_json" => batch}} = conn) when is_list(batch) do
    error = %{
      "jsonrpc" => "2.0",
      "id" => nil,
      "error" => %{
        "code" => -32_600,
        "message" => "Batch requests are not supported; send one message per POST."
      }
    }

    conn =
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(400, Jason.encode!(error))

    {:refuse, conn, :invalid}
  end

  defp check_single(_conn), do: :ok

  @doc false
  # `IxwayWeb.MCP.Router.connect/2` runs in this process and can only refuse
  # with Phantom's statuses; it marks a budget refusal here, and the response
  # is rewritten to the 429 envelope as it is sent.
  @spec mark_rate_limited() :: :ok
  def mark_rate_limited do
    Process.put(@rate_limited, true)
    :ok
  end

  defp rate_limited(conn) do
    if Process.delete(@rate_limited) do
      body =
        ErrorEnvelope.body(
          :rate_limit_error,
          "Too many control calls. Wait a minute, then retry."
        )

      %{conn | status: ErrorEnvelope.status(:rate_limit_error), resp_body: Jason.encode!(body)}
      |> put_resp_header("retry-after", "60")
      |> delete_resp_header("www-authenticate")
    else
      conn
    end
  end

  @doc """
  Whether an `Origin` header names this deployment: the configured endpoint
  URL, never the request's `Host`, since a rebinding page sends its own host
  in both. `Phantom.Plug` calls this only for a request that carries one.
  """
  @spec own_origin?(origin :: String.t()) :: boolean()
  def own_origin?(origin) when is_binary(origin) do
    own = IxwayWeb.Endpoint.struct_url()

    case URI.new(origin) do
      {:ok, %URI{scheme: scheme, host: host} = uri} when is_binary(scheme) and is_binary(host) ->
        String.downcase(scheme) == String.downcase(own.scheme || "") and
          String.downcase(host) == String.downcase(own.host || "") and
          port(uri) == port(own)

      _null_or_malformed ->
        false
    end
  end

  def own_origin?(_origin), do: false

  defp port(%URI{port: port}) when is_integer(port), do: port
  defp port(%URI{scheme: scheme}), do: URI.default_port(String.downcase(scheme || ""))

  defp outcome(%Plug.Conn{status: status}) do
    case status do
      200 -> :ok
      202 -> :accepted
      401 -> :unauthorized
      403 -> :forbidden
      404 -> :not_found
      429 -> :rate_limited
      _other -> :invalid
    end
  end

  defp event(%Plug.Conn{body_params: %{"method" => method} = body} = conn)
       when is_binary(method) do
    %{method: method, tool: tool(method, body), protocol_version: version(conn, body)}
  end

  defp event(_conn), do: %{method: nil, tool: nil, protocol_version: nil}

  defp tool("tools/call", %{"params" => %{"name" => name}}) when is_binary(name),
    do: String.slice(name, 0, 128)

  defp tool(_method, _body), do: nil

  defp version(conn, body) do
    case get_in(body, ["params", "_meta", "io.modelcontextprotocol/protocolVersion"]) do
      version when is_binary(version) -> version
      _other -> conn |> get_req_header("mcp-protocol-version") |> List.first()
    end
  end
end
