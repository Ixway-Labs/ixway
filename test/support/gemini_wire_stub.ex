defmodule Ixway.GeminiWireStub do
  @moduledoc """
  A Gemini API upstream that replays the **recorded** wire samples in
  `test/fixtures/gemini` (see its README), so passthrough tests compare
  relayed bytes against what Google actually sent.

  The scenario comes from `always:`, an `x-stub-scenario` header, or the
  route: `:generateContent` answers `generate_text.json`,
  `:streamGenerateContent?alt=sse` answers `stream_text.sse` event by event,
  without `alt` the JSON-array stream, and `:countTokens` the recorded count.
  `cut-stream` is constructed: the recorded stream's first event only, with
  no `finishReason` after it.
  """

  @behaviour Plug

  import Plug.Conn

  @dir Path.expand("../fixtures/gemini", __DIR__)

  @doc "A recorded fixture's bytes."
  @spec fixture(String.t()) :: binary()
  def fixture(name), do: File.read!(Path.join(@dir, name))

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def call(conn, config) do
    {:ok, body, conn} = read_body(conn, length: 50_000_000)
    scenario = scenario(conn, config)

    if pid = config[:notify] do
      send(
        pid,
        {:gemini_stub_hit, scenario,
         %{
           path: conn.request_path,
           query: conn.query_string,
           headers: conn.req_headers,
           body: body
         }}
      )
    end

    respond(conn, scenario)
  end

  defp scenario(conn, config) do
    header = conn |> get_req_header("x-stub-scenario") |> List.first()

    cond do
      config[:always] -> config[:always]
      header -> header
      String.ends_with?(conn.request_path, ":countTokens") -> "count"
      String.ends_with?(conn.request_path, ":streamGenerateContent") -> stream_scenario(conn)
      true -> "generate-text"
    end
  end

  defp stream_scenario(conn) do
    if String.contains?(conn.query_string, "alt=sse"), do: "stream-text", else: "stream-array"
  end

  defp respond(conn, "generate-text"), do: json(conn, 200, fixture("generate_text.json"))
  defp respond(conn, "generate-tool"), do: json(conn, 200, fixture("generate_tool.json"))
  defp respond(conn, "count"), do: json(conn, 200, fixture("count_tokens.json"))
  defp respond(conn, "stream-array"), do: json(conn, 200, fixture("stream_text_array.json"))
  defp respond(conn, "stream-text"), do: sse(conn, fixture("stream_text.sse"))
  defp respond(conn, "stream-tool"), do: sse(conn, fixture("stream_tool.sse"))
  defp respond(conn, "stream-thinking"), do: sse(conn, fixture("stream_thinking.sse"))

  defp respond(conn, "cut-stream") do
    [first | _] = events(fixture("stream_text.sse"))
    sse(conn, first)
  end

  defp respond(conn, "error-400"), do: json(conn, 400, fixture("error_invalid_key.json"))
  defp respond(conn, "error-404"), do: json(conn, 404, fixture("error_model_retired.json"))

  defp respond(conn, "error-503") do
    json(
      conn,
      503,
      ~s|{"error":{"code":503,"message":"overloaded, constructed","status":"UNAVAILABLE"}}|
    )
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_header("content-type", "application/json; charset=UTF-8")
    |> send_resp(status, body)
  end

  defp sse(conn, body) do
    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)

    Enum.reduce_while(events(body), conn, fn event, conn ->
      case chunk(conn, event) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  # Recorded framing is CRLF CRLF; each event keeps its own separator.
  defp events(body) do
    body
    |> String.split("\r\n\r\n", trim: true)
    |> Enum.map(&(&1 <> "\r\n\r\n"))
  end

  @doc "Starts the stub on an ephemeral loopback port."
  @spec start(keyword()) :: String.t()
  def start(opts \\ []) do
    pid =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {__MODULE__, opts}, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end
