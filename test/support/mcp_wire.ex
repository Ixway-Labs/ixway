defmodule IxwayWeb.MCPWire do
  @moduledoc """
  Test helpers for driving the control MCP over HTTP.

  `Phantom.Plug` turns the request process into a `:gen_server` loop while it
  answers, which only a `proc_lib` process may do. Bandit's connection
  processes are; an ExUnit test process is not. `post/3` therefore
  dispatches from a `Task` (whose `$callers` keep the SQL sandbox reachable).

  Phantom answers a request as an event stream and a refusal as JSON;
  `decode!/1` reads either into the JSON-RPC message the client receives.
  """

  import ExUnit.Assertions

  @endpoint IxwayWeb.Endpoint

  @doc "Dispatches a request to `/api/mcp` from a `proc_lib` process."
  @spec dispatch(conn :: Plug.Conn.t(), method :: atom(), body :: term()) :: Plug.Conn.t()
  def dispatch(conn, method \\ :post, body \\ nil) do
    fn -> Phoenix.ConnTest.dispatch(conn, @endpoint, method, "/api/mcp", body) end
    |> Task.async()
    |> Task.await(15_000)
  end

  @doc "POSTs a JSON body (a map is encoded) to `/api/mcp`."
  @spec post(conn :: Plug.Conn.t(), body :: map() | String.t()) :: Plug.Conn.t()
  def post(conn, body) when is_map(body) or is_list(body), do: post(conn, Jason.encode!(body))
  def post(conn, body) when is_binary(body), do: dispatch(conn, :post, body)

  @doc """
  The JSON-RPC message a response carries, from a JSON body or from the
  single `message` event of an event stream.
  """
  @spec decode!(conn :: Plug.Conn.t()) :: map()
  def decode!(%Plug.Conn{} = conn) do
    case Plug.Conn.get_resp_header(conn, "content-type") do
      ["text/event-stream" <> _ | _] ->
        assert [message] = events(conn.resp_body)
        message

      [type | _] ->
        assert type =~ "application/json"
        Jason.decode!(conn.resp_body)
    end
  end

  @doc "Every `message` event's JSON in an event-stream body."
  @spec events(body :: String.t()) :: [map()]
  def events(body) do
    for event <- String.split(body, "\n\n", trim: true),
        lines = String.split(event, "\n"),
        "event: message" in lines,
        "data: " <> data <- lines,
        do: Jason.decode!(data)
  end
end
