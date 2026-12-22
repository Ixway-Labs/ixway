defmodule IxwayWeb.Plugs.GatewayOverloadTest do
  @moduledoc """
  Overload must shed honestly: 529 with Retry-After, which clients retry with
  backoff — never a 404, which they surface as "that model may not exist".

  The gateway's own egress pool running out of connections earns that answer,
  and must never cool the backend down — the pool
  being full says nothing about the backend's health, and a cooldown converts
  local saturation into a repeating 15s full-model outage. A pool whose every
  candidate is cooling down is *not* shed any more (ADR-0172): a cooldown
  prefers a healthy sibling, and with none to prefer the request is
  dispatched to the cooling backend so the upstream's own answer, or its
  recovery, reaches the client instead of a synthesized refusal.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @tiny_finch :gateway_overload_tiny_finch

  setup do
    on_exit(fn -> Observe.sync() end)

    stub = StubProvider.start(notify: self(), shutdown_timeout: 100)
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "solo",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["claude-overload-test"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "overload-#{System.unique_integer([:positive])}"})

    %{token: token, stub: stub}
  end

  defp proxy(token) do
    body =
      Jason.encode!(%{
        "model" => "claude-overload-test",
        "max_tokens" => 16,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> Gateway.call([])
  end

  test "the only candidate is dispatched while cooling down, and the override is recorded", %{
    token: token
  } do
    :ok = Registry.cooldown("solo", 60_000)

    conn = proxy(token)

    assert conn.status == 200
    assert_receive {:stub_hit, "happy-json", _request}, 1_000

    assert [request_id] = get_resp_header(conn, "x-ixway-request-id")
    assert :ok = Observe.sync()
    record = Repo.get(RequestRecord, request_id)
    assert record.status == "ok"
    assert record.routing_decision["feature_values"]["cooldown_overridden"] == ["solo"]
  end

  test "the shed valve answers 529 with Retry-After when the node is at capacity", %{
    token: token
  } do
    original = Application.get_env(:ixway, Ixway.Gateway.Admission, [])
    Application.put_env(:ixway, Ixway.Gateway.Admission, max_in_flight: 0)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway.Admission, original) end)

    conn = proxy(token)

    assert conn.status == 529
    assert get_resp_header(conn, "retry-after") == ["5"]
    assert Jason.decode!(conn.resp_body)["error"]["type"] == "overloaded_error"
    # A shed must not cool the backend or record a routing failure against it.
    refute Registry.cooled_down?("solo")
  end

  test "egress pool exhaustion answers 529 and does not cool the backend down", %{
    token: token,
    stub: stub
  } do
    start_supervised!(
      {Finch, name: @tiny_finch, pools: %{default: [size: 1, count: 1, protocols: [:http1]]}}
    )

    original = Application.get_env(:ixway, :egress_pool, [])

    Application.put_env(:ixway, :egress_pool,
      finch: @tiny_finch,
      pool_timeout: 100
    )

    on_exit(fn -> Application.put_env(:ixway, :egress_pool, original) end)

    # Occupy the pool's single connection with a request the stub holds open.
    blocker =
      Task.async(fn ->
        Finch.build(:post, stub <> "/v1/messages", [{"x-stub-scenario", "hang"}], "{}")
        |> Finch.request(@tiny_finch, receive_timeout: 30_000)
      end)

    # The stub notifies once it has read the blocker's body — from here on the
    # single connection is held until the stub's timer, long after this test.
    assert_receive {:stub_hit, "hang", _request}, 1_000

    conn = proxy(token)

    assert conn.status == 529
    assert get_resp_header(conn, "retry-after") == ["5"]
    assert Jason.decode!(conn.resp_body)["error"]["type"] == "overloaded_error"

    # The load-bearing half: the backend was never reached, so it must not be
    # cooled — a cooldown here turns saturation into 15s of 404s for a model
    # the backend serves fine.
    refute Registry.cooled_down?("solo")

    # Error responses and successful relays carry the same durable identity
    # contract: an operator can look up the ID returned to the client.
    assert [request_id] = get_resp_header(conn, "x-ixway-request-id")
    assert :ok = Observe.sync()

    assert %RequestRecord{status: "gateway_error", http_status: 529} =
             Repo.get(RequestRecord, request_id)

    Task.shutdown(blocker, :brutal_kill)
  end
end
