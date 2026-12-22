defmodule IxwayWeb.Plugs.GatewayDiversionTest do
  @moduledoc """
  Local-first routing with cloud diversion, end to end.

  The pitch: bursting provisions hardware over 3–10
  minutes, diversion redirects an individual in-flight request in
  milliseconds. What that has to mean concretely is that a saturated local
  backend is skipped *for this request* while staying in rotation, and that
  the trace says why — an operator who cannot see that a request went to the
  cloud, and what the local depth was when it did, cannot tune the policy or
  explain the bill.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Capability, InFlight, Keys, Registry, WaitEstimate}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @model "claude-diversion-test"

  setup do
    on_exit(fn -> Observe.sync() end)
    Ixway.GlobalState.isolate()
    WaitEstimate.reset()
    Capability.reset()
    on_exit(&WaitEstimate.reset/0)
    on_exit(&Capability.reset/0)

    local = StubProvider.start(always: "happy-json")
    cloud = StubProvider.start(always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "local",
          dialect: :anthropic,
          engine: :ollama,
          base_url: local,
          auth: :none,
          models: [@model],
          # Ollama's OLLAMA_NUM_PARALLEL default: the second concurrent
          # request blocks entirely, which is what makes this demonstrable
          # with two requests and no load generator.
          max_parallel: 1,
          priority: 10
        },
        %{
          id: "cloud",
          dialect: :anthropic,
          engine: :cloud,
          base_url: cloud,
          auth: :none,
          models: [@model],
          priority: 20
        }
      ],
      aliases: [
        %{
          name: "claude-local-first-slo",
          # A human is watching, so the deadline is where waiting stops
          # feeling like thinking.
          latency: :interactive,
          targets: [
            %{backend: "local", model: @model},
            %{backend: "cloud", model: @model}
          ]
        }
      ],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "div-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp proxy(token, session_id, headers \\ []) do
    body =
      Jason.encode!(%{
        "model" => "claude-local-first-slo",
        "max_tokens" => 8,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    Enum.reduce(headers, conn(:post, "/v1/messages", body), fn {k, v}, c ->
      put_req_header(c, k, v)
    end)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("x-claude-code-session-id", session_id)
    |> Gateway.call([])
  end

  defp settled(session_id) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_id)
  end

  test "an idle local backend serves locally", %{token: token} do
    session = "div-local-#{System.unique_integer([:positive])}"
    assert proxy(token, session).status == 200

    row = settled(session)
    assert row.backend_id == "local"
    assert row.inflight_at_dispatch == 0
  end

  test "a saturated local backend diverts to cloud, and says so", %{token: token} do
    # Stand in for a request already occupying the single local slot.
    held = InFlight.checkout("local")

    session = "div-cloud-#{System.unique_integer([:positive])}"
    assert proxy(token, session).status == 200

    row = settled(session)
    assert row.backend_id == "cloud"

    # The trace has to carry *why*, with the depth that triggered it. Without
    # this an operator sees cloud spend and no explanation.
    # Structured, not a sentence: a replay asks "was it at its limit, and by
    # how much", which an inspect string cannot answer.
    outcomes = Enum.map(row.routing_decision["attempts"], & &1["outcome"])

    assert Enum.any?(outcomes, fn outcome ->
             outcome["kind"] == "diverted" and outcome["inflight"] == 1 and outcome["limit"] == 1
           end)

    InFlight.checkin(held)
  end

  test "diversion does not cool the local backend down", %{token: token} do
    # A busy backend is not an unhealthy one. Cooling it down would take it out
    # of rotation for every other model it serves, for the cooldown window.
    held = InFlight.checkout("local")

    # `cooled_down?/1` is false for a freshly reloaded registry, so without
    # asserting the request actually happened the refute below held vacuously.
    assert proxy(token, "div-nocool-#{System.unique_integer([:positive])}").status == 200

    refute Registry.cooled_down?("local")
    InFlight.checkin(held)
  end

  test "a backend with a free slot still diverts when the queue will breach the SLO", %{
    token: token
  } do
    # Capacity and latency are different questions. This backend has a slot
    # free, so the capacity check passes — but the work already queued will
    # not clear inside an interactive deadline, and a slot you can enter is
    # worth nothing if the answer arrives too late.
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.update!(Application.get_env(:ixway, Ixway.Gateway), :backends, fn backends ->
        Enum.map(backends, fn b ->
          if b.id == "local", do: %{b | max_parallel: 4}, else: b
        end)
      end)
    )

    Registry.reload()

    # Teach it that requests here take ~10s, then put one in flight.
    for _ <- 1..5, do: WaitEstimate.observe("local", 10_000)
    held = InFlight.checkout("local")

    session = "div-slo-#{System.unique_integer([:positive])}"
    assert proxy(token, session).status == 200

    row = settled(session)
    assert row.backend_id == "cloud"

    outcomes = Enum.map(row.routing_decision["attempts"], & &1["outcome"])

    assert Enum.any?(outcomes, fn outcome ->
             outcome["kind"] == "diverted_slo" and outcome["predicted_ms"] > outcome["slo_ms"]
           end)

    InFlight.checkin(held)
  end

  test "a per-request SLO override beats the alias intent", %{token: token} do
    # One alias serving both an interactive session and a batch job, without
    # declaring two aliases that differ only in patience.
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.update!(Application.get_env(:ixway, Ixway.Gateway), :backends, fn backends ->
        Enum.map(backends, fn b ->
          if b.id == "local", do: %{b | max_parallel: 4}, else: b
        end)
      end)
    )

    Registry.reload()

    for _ <- 1..5, do: WaitEstimate.observe("local", 10_000)
    held = InFlight.checkout("local")

    session = "div-override-#{System.unique_integer([:positive])}"

    # A caller willing to wait a minute keeps the cheap local capacity.
    conn = proxy(token, session, [{"x-ixway-latency-slo-ms", "60000"}])

    assert conn.status == 200
    assert settled(session).backend_id == "local"

    InFlight.checkin(held)
  end

  test "a backend that verifiably cannot serve the request is skipped", %{token: token} do
    # Probed and said no. Unlike saturation, where queueing beats failing,
    # sending a tool-calling request to a model that rejects the field just
    # fails slower and with a worse message.
    Capability.put("local", @model, [:completion], :verified)
    Capability.put("cloud", @model, [:completion, :tools], :verified)

    body =
      Jason.encode!(%{
        "model" => "claude-local-first-slo",
        "max_tokens" => 8,
        "stream" => false,
        "tools" => [%{"name" => "get_weather", "input_schema" => %{}}],
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    session = "div-incapable-#{System.unique_integer([:positive])}"

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-claude-code-session-id", session)
      |> Gateway.call([])

    assert conn.status == 200

    row = settled(session)
    assert row.backend_id == "cloud"

    assert Enum.any?(
             row.routing_decision["attempts"],
             &(&1["outcome"]["kind"] == "incapable")
           )
  end

  test "an unprobed backend is still used", %{token: token} do
    # Unknown is not "cannot". On a fresh install most pairs are unprobed, and
    # routing around all of them would present as a capacity problem.
    body =
      Jason.encode!(%{
        "model" => "claude-local-first-slo",
        "max_tokens" => 8,
        "stream" => false,
        "tools" => [%{"name" => "get_weather", "input_schema" => %{}}],
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    session = "div-unprobed-#{System.unique_integer([:positive])}"

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-claude-code-session-id", session)
      |> Gateway.call([])

    assert conn.status == 200
    assert settled(session).backend_id == "local"
  end

  test "a saturated backend with no alternative is still served", %{token: token} do
    # Diversion is a routing preference, not admission control. With nowhere
    # to divert to, queueing locally beats rejecting the request — turning
    # this into a 5xx would be an unimplemented seam arriving by accident.
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.update!(Application.get_env(:ixway, Ixway.Gateway), :backends, fn backends ->
        Enum.reject(backends, &(&1.id == "cloud"))
      end)
    )

    Registry.reload()

    held = InFlight.checkout("local")
    session = "div-only-#{System.unique_integer([:positive])}"

    assert proxy(token, session).status == 200
    assert settled(session).backend_id == "local"

    InFlight.checkin(held)
  end
end
