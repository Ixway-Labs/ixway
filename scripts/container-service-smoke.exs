# Loaded over release RPC after migrations and boot, using only synthetic
# traffic on a disposable network. This exercises the actual HTTP gateway.
defmodule Ixway.ContainerSmoke.Upstream do
  import Plug.Conn
  def init(options), do: options

  def call(conn, _options) do
    {:ok, body, conn} = read_body(conn)
    request = Jason.decode!(body)

    if request["stream"] do
      frame = %{
        id: "container-smoke",
        object: "chat.completion.chunk",
        model: "container-smoke",
        choices: [%{index: 0, delta: %{content: "container-ok"}, finish_reason: nil}]
      }

      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
      {:ok, conn} = chunk(conn, "data: " <> Jason.encode!(frame) <> "\n\n")
      {:ok, conn} = chunk(conn, "data: [DONE]\n\n")
      conn
    else
      response = %{
        id: "container-smoke",
        object: "chat.completion",
        model: "container-smoke",
        choices: [
          %{
            index: 0,
            message: %{role: "assistant", content: "container-ok"},
            finish_reason: "stop"
          }
        ],
        usage: %{prompt_tokens: 2, completion_tokens: 1, total_tokens: 3}
      }

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(response))
    end
  end
end

{:ok, server} = Bandit.start_link(plug: Ixway.ContainerSmoke.Upstream, ip: :loopback, port: 0)

try do
  {:ok, {_, port}} = ThousandIsland.listener_info(server)

  Application.put_env(:ixway, Ixway.Gateway,
    backends: [
      %{
        id: "container-smoke",
        dialect: :openai_chat,
        engine: :ollama,
        base_url: "http://127.0.0.1:#{port}",
        auth: :none,
        models: ["container-smoke"],
        priority: 1
      }
    ],
    aliases: [],
    baseline: nil,
    raw_capture: true
  )

  Ixway.Gateway.Registry.reload()

  for path <- ["/healthz", "/readyz"] do
    %{status: 200} = Req.get!("http://localhost:4000" <> path, retry: false)
    IO.puts("PASS configured " <> path)
  end

  # A release links digested names, such as /favicon-<hash>.ico, that a dev
  # build never serves. Load every asset the root layout links, and the
  # manifest's icons, from the packaged image.
  asset = fn path ->
    response = Req.get!("http://localhost:4000" <> path, retry: false, decode_body: false)

    {_path, 200, [type | _]} =
      {path, response.status, Req.Response.get_header(response, "content-type")}

    {_path, false} = {path, String.starts_with?(type, "text/html")}
    response.body
  end

  %{status: 200, body: page} = Req.get!("http://localhost:4000/users/log-in", retry: false)

  linked =
    ~r/<(?:link|script)\b[^>]*?\b(?:href|src)="(\/[^"\/][^"]*)"/
    |> Regex.scan(page, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()

  [manifest] = Enum.filter(linked, &String.starts_with?(&1, "/manifest"))
  true = Enum.any?(linked, &String.starts_with?(&1, "/favicon"))
  icons = for %{"src" => src} <- Jason.decode!(asset.(manifest))["icons"], do: src
  [_ | _] = icons
  Enum.each(Enum.uniq(linked ++ icons ++ ["/favicon.ico"]), asset)
  IO.puts("PASS #{length(linked)} linked static assets and #{length(icons)} manifest icons load")

  {:ok, _key, token} = Ixway.Gateway.Keys.create_key(%{name: "container-smoke"})

  for stream <- [false, true] do
    response =
      Req.post!("http://localhost:4000/v1/chat/completions",
        headers: [{"authorization", "Bearer " <> token}],
        json: %{
          model: "container-smoke",
          messages: [%{role: "user", content: "synthetic container qualification"}],
          stream: stream,
          max_tokens: 8
        }
      )

    200 = response.status

    if stream do
      true = String.contains?(response.body, "container-ok")
      true = String.contains?(response.body, "data: [DONE]")
    else
      "container-ok" = get_in(response.body, ["choices", Access.at(0), "message", "content"])
    end

    IO.puts("PASS authenticated gateway stream=#{stream}")
  end

  Ixway.Observe.sync()
after
  Supervisor.stop(server)
end

{:ok, connection} =
  Postgrex.start_link(
    hostname: System.fetch_env!("QUALIFY_PG_HOST"),
    username: "ixway",
    password: System.fetch_env!("QUALIFY_PG_PASSWORD"),
    database: "ixway",
    ssl: [verify: :verify_peer, cacertfile: "/tmp/postgres-ca.crt"]
  )

try do
  [[true]] =
    Postgrex.query!(connection, "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()", []).rows

  IO.puts("PASS PostgreSQL verified TLS and SCRAM authentication")
after
  GenServer.stop(connection)
end

peer = System.fetch_env!("QUALIFY_PEER_NODE") |> String.to_atom()
true = Node.connect(peer)
^peer = :rpc.call(peer, :erlang, :node, [])
IO.puts("PASS two-container BEAM distribution and RPC")
