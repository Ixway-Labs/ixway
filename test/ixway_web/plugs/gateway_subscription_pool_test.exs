defmodule IxwayWeb.Plugs.GatewaySubscriptionPoolTest do
  use Ixway.DataCase, async: false
  import Plug.Conn
  import Plug.Test
  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Dispatch, Keys, Registry, Subscription, SubscriptionQuota}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Subscriptions
  alias IxwayWeb.Plugs.Gateway

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    urls = for _ <- 1..2, do: StubProvider.start(notify: self())
    ids = for _ <- 1..2, do: Ecto.UUID.generate()

    backends =
      for {id, url} <- Enum.zip(ids, urls),
          do: %{
            id: id,
            dialect: :anthropic,
            base_url: url,
            models: ["shared-model"],
            auth: {:api_key, "synthetic-provider-#{id}"},
            subscription: %{}
          }

    targets = for b <- backends, do: %{backend: b.id, model: "shared-model"}

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [],
      raw_capture: false,
      baseline: nil,
      intents: [
        %{
          name: "ixway/subscription-test",
          capability: :standard,
          targets: targets,
          strategy: {Ixway.Gateway.Routing.Pool, [objective: "remaining_quota"]},
          mode: :enforce,
          pin: false
        }
      ],
      declared_capabilities:
        for(
          b <- backends,
          do: %{
            backend: b.id,
            model: "shared-model",
            class: :standard,
            capabilities: [:completion, :tools]
          }
        )
    )

    Registry.reload()

    {:ok, key, token} =
      Keys.create_key(%{
        name: "subscription-client",
        allowed_intents: ["ixway/subscription-test"]
      })

    now = System.system_time(:second)

    for {id, used} <- Enum.zip(ids, [90, 20]) do
      assert {:ok, _} =
               Subscriptions.observe(id, %{
                 "observed_at" => now,
                 "source" => "provider_fixture",
                 "windows" => [
                   %{"name" => "weekly", "used_percent" => used, "reset_at" => now + 600}
                 ]
               })
    end

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    %{ids: ids, token: token, key: key}
  end

  defp request(token, stream, headers \\ []) do
    conn(
      :post,
      "/v1/messages",
      Jason.encode!(%{
        "model" => "ixway/subscription-test",
        "stream" => stream,
        "max_tokens" => 100,
        "messages" => [%{"role" => "user", "content" => "Hi"}]
      })
    )
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> then(fn conn ->
      Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
    end)
    |> Gateway.call([])
  end

  test "quota routing dispatches with provider credentials and nullable subscription accounting",
       %{ids: [_, best], token: token} do
    conn = request(token, false)
    assert conn.status == 200
    assert_receive {:stub_hit, "happy-json", %{headers: headers, body: body}}
    assert {"x-api-key", "synthetic-provider-#{best}"} in headers
    refute inspect(headers) =~ token
    assert Jason.decode!(body)["model"] == "shared-model"
    Observe.sync()
    [record] = Repo.all(RequestRecord)
    assert record.backend_id == best
    assert record.cost_basis == "subscription_unallocated"
    assert record.cost_usd == nil
    assert record.unpriced
    assert record.usage["output_tokens"] == 89
    assert record.routing_decision["feature_values"]["subscription_backend"] == best
  end

  test "streaming keeps wire bytes and admission rejects exhausted foreground reserve", %{
    token: token,
    ids: [a, b]
  } do
    conn = request(token, true)
    assert conn.status == 200
    assert conn.resp_body == StubProvider.happy_sse()
    assert_receive {:stub_hit, "happy-stream", _}
    {:ok, backend} = Registry.backend(b)
    SubscriptionQuota.block(b, Subscription.identity(backend), 429)
    blocked = request(token, false, [{"x-ixway-priority", "batch"}])
    # Availability, not a rate limit (ADR-0172): the dialect's overloaded
    # answer — 529 on Messages — with a retry hint, not a 429.
    assert blocked.status == 529
    assert get_resp_header(blocked, "retry-after") == ["5"]
    assert Jason.decode!(blocked.resp_body)["error"]["type"] == "overloaded_error"
    refute_receive {:stub_hit, _, _}, 30
    {:ok, other} = Registry.backend(a)
    assert {:error, _} = Subscription.authorize(other, :batch)
  end

  test "mid-stream provider error is never replayed on a second subscription", %{token: token} do
    conn = request(token, true, [{"x-stub-scenario", "mid-stream-error"}])
    assert conn.status == 200
    assert_receive {:stub_hit, "mid-stream-error", _}
    refute_receive {:stub_hit, _, _}, 30
  end

  test "pre-delivery provider failure settles only the account that served the request", %{
    ids: [fallback, first],
    token: token
  } do
    config = Application.fetch_env!(:ixway, Ixway.Gateway)
    failure_url = StubProvider.start(always: "error-529", notify: self())

    backends =
      Enum.map(config[:backends], fn b ->
        if b.id == first, do: %{b | base_url: failure_url}, else: b
      end)

    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :backends, backends))
    Registry.reload()
    now = System.system_time(:second)

    assert {:ok, _} =
             Subscriptions.observe(first, %{
               "observed_at" => now,
               "source" => "provider_fixture",
               "windows" => [
                 %{"name" => "weekly", "used_percent" => 20, "reset_at" => now + 600}
               ]
             })

    assert request(token, false).status == 200
    assert_receive {:stub_hit, "error-529", _}
    assert_receive {:stub_hit, "happy-json", _}
    Observe.sync()
    [row] = Repo.all(RequestRecord)
    assert row.backend_id == fallback
    assert row.routing_decision["feature_values"]["subscription_backend"] == fallback
    assert row.cost_basis == "subscription_unallocated"
  end

  test "quota withdrawn while waiting never dispatches", %{ids: [a, b], token: token} do
    alias Ixway.Operator.{Settings, SettingsCache}
    {:ok, backend} = Registry.backend(b)
    SubscriptionQuota.block(b, Subscription.identity(backend), 429)

    Settings.put("routing.dispatch", %{
      a => %{"limit" => 1, "queue_limit" => 4, "wait_ms" => 2000}
    })

    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    {:ok, lease, 0} = Dispatch.acquire(a, :interactive, 0)
    task = Task.async(fn -> request(token, false) end)
    wait_for_queue(a)
    {:ok, remaining} = Registry.backend(a)
    SubscriptionQuota.block(a, Subscription.identity(remaining), 429)
    Dispatch.release(lease)
    assert Task.await(task).status == 529
    refute_receive {:stub_hit, _, _}, 30
  end

  test "a key losing its profile while queued cannot consume subscription allowance", %{
    ids: [a, b],
    token: token,
    key: key
  } do
    alias Ixway.Operator.{Settings, SettingsCache}
    {:ok, backend} = Registry.backend(b)
    SubscriptionQuota.block(b, Subscription.identity(backend), 429)

    Settings.put("routing.dispatch", %{
      a => %{"limit" => 1, "queue_limit" => 4, "wait_ms" => 2000}
    })

    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    {:ok, lease, 0} = Dispatch.acquire(a, :interactive, 0)
    task = Task.async(fn -> request(token, false) end)
    wait_for_queue(a)
    assert {:ok, _} = Keys.update_key(key.name, %{allowed_intents: []})
    Dispatch.release(lease)
    assert Task.await(task).status == 403
    refute_receive {:stub_hit, _, _}, 30
  end

  defp wait_for_queue(backend) do
    Ixway.TestSync.await(Dispatch, fn -> Dispatch.snapshot(backend).queued == 1 end)
  end

  test "hard token price ceiling excludes subscription targets", %{token: token} do
    conn = request(token, false, [{"x-ixway-max-cost-per-mtok", "100"}])
    assert conn.status >= 400
    refute_receive {:stub_hit, _, _}, 30
  end
end
