defmodule IxwayWeb.Plugs.Parsers do
  @moduledoc """
  `Plug.Parsers`, re-raising its failures with the connection they failed on.

  Phoenix.Endpoint.RenderErrors renders an exception raised in the
  endpoint's own pipeline against the connection the endpoint was *called*
  with — before `IxwayWeb.MachineApi` marked a machine request JSON — unless
  the exception arrives wrapped in `Plug.Conn.WrapperError`, which carries the
  connection at the point of failure. The router wraps everything it raises;
  the endpoint's plugs do not. So a malformed JSON body on `/api/admin/*` or
  `/v1/ixway/*` from a client sending curl's `Accept: */*` negotiated
  Phoenix's HTML 400, past a mark that was already on the connection.

  Wrapping is the same move `Phoenix.Router` makes. Nothing is rescued to
  carry on: the exception is re-raised unchanged inside the wrapper, and
  `IxwayWeb.ErrorJSON` answers it in ixway's error envelope (ADR-0136).

  Machine surfaces that authenticate (`/api/admin`, `/api/telemetry`,
  `/v1/ixway`) are not parsed here. Their router pipelines parse after
  authentication (`phase: :authenticated`), so an anonymous caller cannot make
  the server buffer and JSON-decode a body of up to the full length limit
  before being refused. Authenticated traffic uses the same limits and parsers:
  8 MB for JSON, and Plug's defaults for forms.

  Control MCP OAuth form routes are also deferred. Their own pipeline parses
  after the operator switch admits the request, before browser CSRF checks.
  """

  @behaviour Plug

  alias Plug.Conn.WrapperError

  # Plug reads 1 MB of JSON by default. The admin API takes billing documents of
  # up to 1 MiB, wrapped in a larger body, and answers a bigger one itself.
  @max_json_bytes 8_000_000

  @parser_opts [
    parsers: [:urlencoded, :multipart, {:json, length: @max_json_bytes}],
    pass: ["*/*"],
    body_reader: {IxwayWeb.MCP.BodyReader, :read_body, []},
    json_decoder: Phoenix.json_library()
  ]
  @oauth_form_paths [~w(oauth mcp token), ~w(users mcp consent)]

  @impl true
  def init(opts) do
    {phase, _rest} = Keyword.pop(opts, :phase, :endpoint)
    {phase, Plug.Parsers.init(@parser_opts)}
  end

  @impl true
  def call(%Plug.Conn{path_info: path_info} = conn, {:endpoint, parser_opts}) do
    if deferred?(path_info), do: conn, else: parse(conn, parser_opts)
  end

  def call(conn, {:authenticated, parser_opts}), do: parse(conn, parser_opts)

  def call(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn, {:routed, parser_opts}),
    do: parse(conn, parser_opts)

  def call(conn, {:routed, _parser_opts}), do: conn

  # Decided on the same segments the router dispatches on: `path_info` has
  # empty segments dropped (`/api//admin`) and the router URI-decodes each
  # segment (`/api/%61dmin`), so `request_path` is not a safe proxy for it.
  defp deferred?([first, second | _]) when first in ["api", "v1"] do
    case {first, decode(second)} do
      {"api", segment} when segment in ["admin", "telemetry"] -> true
      {"v1", "ixway"} -> true
      _other -> false
    end
  end

  defp deferred?([_, _, _] = path_info), do: Enum.map(path_info, &decode/1) in @oauth_form_paths

  defp deferred?(_path_info), do: false

  # Phoenix.Router raises on a malformed escape; here an undecodable segment
  # simply is not one of the deferred names, and the router refuses it.
  defp decode(segment) do
    URI.decode(segment)
  rescue
    ArgumentError -> segment
  end

  defp parse(conn, parser_opts) do
    Plug.Parsers.call(conn, parser_opts)
  rescue
    # Re-raised, never swallowed: only the connection RenderErrors reads
    # changes.
    exception -> WrapperError.reraise(conn, :error, exception, __STACKTRACE__)
  end
end
