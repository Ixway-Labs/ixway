defmodule IxwayWeb.Plugs.GatewayDrainCutTest do
  @moduledoc """
  A request still running at a stopping node's drain deadline ends in a way
  the client can read, and settles (ADR-0196).

  Before, the endpoint killed it: the client saw the connection close and the
  ledger never got a row. The drain now sends each in-flight request process
  `Ixway.Egress.Pump.cut/2` near its deadline; these tests send that message
  themselves, at a known point in the request, from a process the stub
  upstream tells when it has been reached.
  """

  use Ixway.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ixway.Bench.{Profile, StubProvider}
  alias Ixway.Egress.{Keepalive, Pump}
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.OpenAIStubProvider
  alias IxwayWeb.Plugs.Gateway

  setup do
    on_exit(fn -> Observe.sync() end)
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "drain-cut-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()
    %{token: token}
  end

  # A process the stub upstream notifies when the request reaches it; it then
  # waits `delay_ms` of simulated drain time and cuts the test process, which
  # is the one running the request.
  defp cutter(delay_ms) do
    test = self()

    spawn(fn ->
      receive do
        {hit, _scenario, _request} when hit in [:stub_hit, :openai_stub_hit] ->
          Process.sleep(delay_ms)
          Pump.cut(test, :drain_deadline)
      end
    end)
  end

  defp configure(backends, aliases \\ [], keepalive_ms \\ 60_000) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: aliases,
      baseline: nil,
      raw_capture: true,
      stream_keepalive_ms: keepalive_ms
    )

    Registry.reload()
  end

  defp anthropic(id, url, models, priority \\ 10),
    do: %{
      id: id,
      base_url: url,
      dialect: :anthropic,
      engine: :cloud,
      auth: :none,
      models: models,
      priority: priority
    }

  defp openai(id, url, models),
    do: %{
      id: id,
      base_url: url,
      dialect: :openai_chat,
      engine: :vllm,
      auth: :none,
      models: models
    }

  defp fixed(ms), do: %{min: ms, p50: ms, p90: ms, p99: ms}

  defp post(token, model, stream) do
    session = "drain-cut-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 64,
        "stream" => stream,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn =
      :post
      |> conn("/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call(Gateway.init([]))

    {conn, session}
  end

  defp counter(name, labels) do
    labels = Enum.sort(labels)

    case Enum.find(Ixway.Metrics.snapshot(), &(&1.name == name and &1.labels == labels)) do
      nil -> 0
      series -> series.value
    end
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp assert_restart_frame(body) do
    [_before, frame] = String.split(body, "event: error\n", parts: 2)
    assert %{"type" => "overloaded_error", "message" => message} = frame_error(frame)
    assert message =~ "restarting"
    refute frame =~ "message_stop"
  end

  defp frame_error("data: " <> rest),
    do: rest |> String.split("\n", parts: 2) |> hd() |> Jason.decode!() |> Map.fetch!("error")

  test "a streaming relay is ended with the dialect's in-band error and settled", %{token: token} do
    paced =
      StubProvider.start(
        always: "bench-stream",
        notify: cutter(150),
        profile: Profile.new(chunk_latency: fixed(20))
      )

    configure([anthropic("paced", paced, ["claude-paced"])])
    cuts = counter("ixway_gateway_drain_cuts_total", egress_path: :passthrough, phase: :relay)

    {conn, session} = post(token, "claude-paced", true)

    assert counter("ixway_gateway_drain_cuts_total", egress_path: :passthrough, phase: :relay) ==
             cuts + 1

    # The client had a 200 and text; it now gets the error it retries on, and
    # the stream ends there rather than at the upstream's 200th chunk.
    assert conn.status == 200
    assert conn.resp_body =~ "chunk 1 "
    refute conn.resp_body =~ "chunk 200 "
    assert_restart_frame(conn.resp_body)

    row = settled(session)
    assert row.status == "gateway_error"
    assert row.http_status == 200
    assert row.interrupted == true
    assert row.error["type"] == "gateway_restart"
  end

  test "a request with nothing sent yet is refused retryably, without failover", %{token: token} do
    silent =
      StubProvider.start(notify: cutter(50), profile: Profile.new(latency: fixed(3_000)))

    fallback = StubProvider.start(notify: self())

    configure(
      [
        anthropic("silent", silent, ["claude-drain"], 10),
        anthropic("fallback", fallback, ["claude-drain"], 20)
      ],
      [
        %{
          name: "claude-drain",
          targets: [
            %{backend: "silent", model: "claude-drain"},
            %{backend: "fallback", model: "claude-drain"}
          ]
        }
      ]
    )

    cuts = counter("ixway_gateway_drain_cuts_total", egress_path: :passthrough, phase: :pending)
    {conn, session} = post(token, "claude-drain", true)

    assert counter("ixway_gateway_drain_cuts_total", egress_path: :passthrough, phase: :pending) ==
             cuts + 1

    assert conn.status == 529
    assert get_resp_header(conn, "retry-after") != []

    assert %{"type" => "overloaded_error", "message" => message} =
             Jason.decode!(conn.resp_body)["error"]

    assert message =~ "restarting"
    # Another candidate would be dispatched from a node about to stop.
    refute_received {:stub_hit, _scenario, _request}

    row = settled(session)
    assert row.status == "gateway_error"
    assert row.http_status == 529
    assert [%{"outcome" => %{"kind" => "gateway_draining"}}] = row.routing_decision["attempts"]
  end

  test "after a keepalive committed the response, the refusal is in-band", %{token: token} do
    silent =
      StubProvider.start(notify: cutter(200), profile: Profile.new(latency: fixed(3_000)))

    configure([anthropic("silent", silent, ["claude-silent"])], [], 40)

    {conn, session} = post(token, "claude-silent", true)

    assert conn.status == 200
    assert String.starts_with?(conn.resp_body, Keepalive.comment())
    assert_restart_frame(conn.resp_body)
    assert settled(session).status == "gateway_error"
  end

  test "a translated stream is ended in-band too", %{token: token} do
    slow = OpenAIStubProvider.start(always: "slow-stream", notify: cutter(200))
    configure([openai("slow", slow, ["llama-slow"])])
    cuts = counter("ixway_gateway_drain_cuts_total", egress_path: :req_llm, phase: :relay)

    {conn, session} = post(token, "llama-slow", true)

    assert counter("ixway_gateway_drain_cuts_total", egress_path: :req_llm, phase: :relay) ==
             cuts + 1

    assert conn.status == 200
    assert conn.resp_body =~ "word1 "
    refute conn.resp_body =~ "word100 "
    assert_restart_frame(conn.resp_body)

    row = settled(session)
    assert row.status == "gateway_error"
    assert row.interrupted == true
  end

  test "a translated non-streamed request is refused retryably", %{token: token} do
    delayed =
      OpenAIStubProvider.start(always: "happy-json", delay_ms: 3_000, notify: cutter(50))

    configure([openai("delayed", delayed, ["llama-delayed"])])

    cuts = counter("ixway_gateway_drain_cuts_total", egress_path: :req_llm, phase: :pending)
    {conn, session} = post(token, "llama-delayed", false)

    assert counter("ixway_gateway_drain_cuts_total", egress_path: :req_llm, phase: :pending) ==
             cuts + 1

    assert conn.status == 529
    assert Jason.decode!(conn.resp_body)["error"]["type"] == "overloaded_error"
    assert settled(session).status == "gateway_error"
  end
end
