defmodule IxwayWeb.Plugs.GatewayStreamKeepaliveTest do
  @moduledoc """
  A streamed response whose upstream is silent must still send bytes (ADR-0175).

  A proxy in front (Cloudflare, for one) can close a streamed request whose
  first byte takes longer than about 100 s — a model reasoning behind the
  translated path, a request a provider queued — and answer the client
  `524` while ixway generates on for no one. These drive the passthrough relay
  against a stub that sleeps before its status line, with the keepalive
  interval shrunk to tens of milliseconds.
  """

  use Ixway.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ixway.Bench.{Profile, StubProvider}
  alias Ixway.ClosingAdapter
  alias Ixway.Egress.Keepalive
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @keepalive_ms 40
  @silence_ms 250

  setup do
    on_exit(fn -> Observe.sync() end)

    silent = StubProvider.start(profile: fixed_latency(@silence_ms))
    prompt = StubProvider.start()
    original = Application.get_env(:ixway, Ixway.Gateway)

    configure = fn overrides ->
      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.merge(
          [
            backends: [
              backend("silent", silent, ["claude-silent"]),
              backend("silent-then-fine", silent, ["claude-failover"], 10),
              backend("fine", prompt, ["claude-failover"], 20)
            ],
            aliases: [
              %{
                name: "claude-failover",
                targets: [
                  %{backend: "silent-then-fine", model: "claude-failover"},
                  %{backend: "fine", model: "claude-failover"}
                ]
              }
            ],
            baseline: nil,
            raw_capture: true,
            stream_keepalive_ms: @keepalive_ms
          ],
          overrides
        )
      )

      Registry.reload()
    end

    configure.([])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "keepalive-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()
    %{token: token, configure: configure}
  end

  defp fixed_latency(ms), do: Profile.new(latency: %{min: ms, p50: ms, p90: ms, p99: ms})

  defp backend(id, url, models, priority \\ 10) do
    %{
      id: id,
      base_url: url,
      dialect: :anthropic,
      engine: :cloud,
      auth: :none,
      models: models,
      priority: priority
    }
  end

  defp post(token, model, opts \\ []) do
    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 64,
        "stream" => Keyword.get(opts, :stream, true),
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    session = "keepalive-#{System.unique_integer([:positive])}"

    conn =
      :post
      |> conn("/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-claude-code-session-id", session)

    conn =
      Enum.reduce(Keyword.get(opts, :headers, []), conn, fn {k, v}, conn ->
        put_req_header(conn, k, v)
      end)

    conn =
      case Keyword.fetch(opts, :close_after) do
        {:ok, n} -> ClosingAdapter.wrap(conn, n)
        :error -> conn
      end

    {Gateway.call(conn, Gateway.init([])), session}
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp captured_response(row) do
    Repo.one!(
      from c in "raw_captures",
        where: c.gateway_request_id == ^Ecto.UUID.dump!(row.id),
        select: c.response_body
    )
  end

  defp counter(name, labels) do
    labels = Enum.sort(labels)

    case Enum.find(Ixway.Metrics.snapshot(), &(&1.name == name and &1.labels == labels)) do
      nil -> 0
      series -> series.value
    end
  end

  # How many keepalive comments open the body.
  defp leading_comments(body), do: leading_comments(body, Keepalive.comment(), 0)

  defp leading_comments(body, comment, count) do
    if String.starts_with?(body, comment) do
      rest = binary_part(body, byte_size(comment), byte_size(body) - byte_size(comment))
      leading_comments(rest, comment, count + 1)
    else
      count
    end
  end

  test "a silent upstream's stream opens with comments, then relays every frame", %{token: token} do
    labels = [ingress_dialect: :anthropic, egress_path: :passthrough]
    commits = counter("ixway_gateway_stream_keepalives_total", [{:phase, :commit} | labels])
    silences = counter("ixway_gateway_stream_keepalives_total", [{:phase, :silence} | labels])

    {conn, session} = post(token, "claude-silent")

    # One stream committed by a keepalive; every comment after it counted too.
    assert counter("ixway_gateway_stream_keepalives_total", [{:phase, :commit} | labels]) ==
             commits + 1

    assert counter("ixway_gateway_stream_keepalives_total", [{:phase, :silence} | labels]) >=
             silences + 2

    assert conn.status == 200
    assert get_resp_header(conn, "content-type") |> hd() =~ "text/event-stream"
    # 250 ms of silence at a 40 ms interval: several comments, then the stub.
    assert leading_comments(conn.resp_body) >= 3
    assert String.ends_with?(conn.resp_body, StubProvider.happy_sse())

    row = settled(session)
    assert row.status == "ok"
    assert row.usage["output_tokens"] == 89
    # The comments are ixway's, not the upstream's: settlement stores the
    # upstream's bytes.
    refute captured_response(row) =~ ": keepalive"
  end

  test "a non-streamed request is never committed early", %{token: token} do
    {conn, _session} = post(token, "claude-silent", stream: false)

    assert conn.status == 200
    refute conn.resp_body =~ ": keepalive"
    assert Jason.decode!(conn.resp_body)["usage"]["output_tokens"] == 89
  end

  test "an interval of 0 turns keepalives off", %{token: token, configure: configure} do
    configure.(stream_keepalive_ms: 0)
    {conn, _session} = post(token, "claude-silent")

    assert conn.resp_body == StubProvider.happy_sse()
  end

  test "an upstream error after the commit is the dialect's in-band error", %{token: token} do
    {conn, session} = post(token, "claude-silent", headers: [{"x-stub-scenario", "error-400"}])

    # The status line went out with the first comment; the error cannot be
    # a status any more, so it is Anthropic's `error` event, with no
    # `message_stop` after it.
    assert conn.status == 200
    assert leading_comments(conn.resp_body) >= 3
    assert conn.resp_body =~ "event: error\n"
    assert conn.resp_body =~ "prompt is too long"
    refute conn.resp_body =~ "message_stop"

    row = settled(session)
    assert row.status == "upstream_error"
    assert row.http_status == 400
  end

  test "a committed attempt still fails over, since no content was sent", %{token: token} do
    {conn, session} =
      post(token, "claude-failover", headers: [{"x-stub-scenario", "error-529"}])

    # The scenario header reaches both stubs, so the second also answers 529:
    # what matters is that both were tried after the commit and the client
    # got one in-band error, not two and not a status.
    assert conn.status == 200
    assert leading_comments(conn.resp_body) >= 3
    assert length(String.split(conn.resp_body, "event: error\n")) == 2

    row = settled(session)
    assert row.status == "upstream_error"
    assert row.http_status == 529
    backends = Enum.map(row.routing_decision["attempts"], & &1["target"]["backend"])
    assert backends == ["silent-then-fine", "fine"]
  end

  test "a client that leaves during the silence is noticed at the next keepalive", %{
    token: token
  } do
    # The ClosingAdapter fails the first chunk write — the first keepalive.
    started = System.monotonic_time(:millisecond)
    {_conn, session} = post(token, "claude-silent", close_after: 0)
    elapsed = System.monotonic_time(:millisecond) - started

    # Without a keepalive nothing is written until the upstream answers, so
    # the relay could not notice before the stub's 250 ms silence ended.
    assert elapsed < @silence_ms

    row = settled(session)
    assert row.status == "client_cancelled"
  end
end
