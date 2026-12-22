defmodule Ixway.Gateway.SubscriptionQuotaClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.Gateway.{Backend, Subscription, SubscriptionQuota}

  test "failure reaches peers and credential identity is stable across gateways" do
    {:ok, cluster} = LocalCluster.start_link(2)
    {:ok, [first, second]} = LocalCluster.nodes(cluster)

    backend =
      Backend.from_config!(%{
        id: Ecto.UUID.generate(),
        provider: :openai,
        models: ["test"],
        auth: {:bearer, "synthetic-cluster-secret"},
        subscription: %{}
      })

    identity = Subscription.identity(backend)
    now = System.system_time(:second)

    quota = %{
      "observed_at" => now,
      "source" => "cluster_fixture",
      "allowed" => true,
      "windows" => [%{"name" => "primary", "used_percent" => 10, "reset_at" => now + 600}]
    }

    for peer <- [first, second] do
      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
      assert identity == :erpc.call(peer, Subscription, :identity, [backend])
      :ok = :erpc.call(peer, SubscriptionQuota, :put, [backend.id, identity, quota])
      assert {:ok, _} = :erpc.call(peer, Subscription, :authorize, [backend, :interactive])
    end

    :ok = :erpc.call(first, SubscriptionQuota, :block, [backend.id, identity, 429])
    await_block(second, backend.id, identity)

    assert {:error, :subscription_unavailable} =
             :erpc.call(second, Subscription, :authorize, [backend, :interactive])
  end

  defp await_block(peer, id, identity) do
    Ixway.TestSync.await({SubscriptionQuota, peer}, fn ->
      :erpc.call(peer, SubscriptionQuota, :blocked?, [id, identity])
    end)
  end
end
