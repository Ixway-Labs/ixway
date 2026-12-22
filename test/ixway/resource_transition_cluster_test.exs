defmodule Ixway.ResourceTransitionClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000

  alias Ixway.Gateway.{Backend, Dispatch, InFlight, Registry}
  alias Ixway.Operator.{Setting, SettingsCache}

  test "a peer missing maintenance publications survives restart and completes its local handoff" do
    {:ok, cluster} = LocalCluster.start_link(1)
    {:ok, [peer]} = LocalCluster.nodes(cluster)
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
    :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])

    previous = %Backend{
      id: "missed-maintenance-peer",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:9",
      models: ["m"],
      resource_group: "previous-gpu"
    }

    :ok = :erpc.call(peer, Registry, :put_backend, [previous])
    cache = :erpc.call(peer, Process, :whereis, [SettingsCache])

    :ok =
      :erpc.call(peer, SettingsCache, :put, [
        %Setting{
          key: "routing.dispatch",
          value: %{"value" => %{previous.id => %{"limit" => 1, "wait_ms" => 0}}}
        }
      ])

    # Keep simulated local work alive across Registry restarts. An RPC that
    # takes a real lease would immediately release it when its caller exits.
    true =
      :erpc.call(peer, :ets, :insert, [
        Ixway.Gateway.InFlight.Counts,
        {previous.id, 1, 0, 1}
      ])

    latest = %{previous | resource_group: "latest-gpu"}

    config = [
      backends: [latest |> Map.from_struct() |> Map.delete(:served_models)],
      aliases: [],
      intents: [],
      declared_capabilities: [],
      baseline: nil
    ]

    :ok = :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Gateway, config])
    original = :erpc.call(peer, Process, :whereis, [Registry])
    assert :ok = :erpc.call(peer, Registry, :reload, [])
    assert :erpc.call(peer, Process, :whereis, [Registry]) == original
    assert {:ok, %{lifecycle: :draining}} = :erpc.call(peer, Registry, :backend, [previous.id])
    assert [_pending] = :erpc.call(peer, Registry, :pending_resource_transitions, [])

    assert :ok = :erpc.call(peer, Supervisor, :terminate_child, [Ixway.Supervisor, Registry])

    assert {:ok, restarted} =
             :erpc.call(peer, Supervisor, :restart_child, [Ixway.Supervisor, Registry])

    assert restarted != original
    assert [_pending] = :erpc.call(peer, Registry, :pending_resource_transitions, [])
    assert {:ok, %{lifecycle: :draining}} = :erpc.call(peer, Registry, :backend, [previous.id])
    assert :ok = :erpc.call(peer, InFlight, :reset, [])

    assert eventually(fn ->
             :erpc.call(peer, Registry, :pending_resource_transitions, []) == []
           end)

    assert {:ok, %{lifecycle: :ready} = current} =
             :erpc.call(peer, Registry, :backend, [previous.id])

    assert Backend.capacity_key(current) == "resource:latest-gpu"
    assert :erpc.call(peer, Process, :whereis, [Registry]) == restarted
    assert :erpc.call(peer, Process, :whereis, [SettingsCache]) == cache

    assert {:error, :resource_policy_missing} =
             :erpc.call(peer, Dispatch, :acquire, ["resource:latest-gpu", :interactive, 0])

    :ok =
      :erpc.call(peer, SettingsCache, :put, [
        %Setting{
          key: "routing.dispatch",
          value: %{"value" => %{"resource:latest-gpu" => %{"limit" => 1, "wait_ms" => 0}}}
        }
      ])

    assert {:ok, permit, 0} =
             :erpc.call(peer, Dispatch, :acquire, ["resource:latest-gpu", :interactive, 0])

    assert :ok = :erpc.call(peer, Dispatch, :release, [permit])

    # Retirement preserves occupancy without restoring serving authority,
    # including when Registry restarts before the old request closes.
    true =
      :erpc.call(peer, :ets, :insert, [Ixway.Gateway.InFlight.Counts, {previous.id, 1, 0, 1}])

    removed = Keyword.put(config, :backends, [])
    :ok = :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Gateway, removed])
    assert :ok = :erpc.call(peer, Registry, :reload, [])
    assert :error = :erpc.call(peer, Registry, :backend, [previous.id])
    assert [previous.id] == :erpc.call(peer, Registry, :resource_members, ["resource:latest-gpu"])
    assert :ok = :erpc.call(peer, Supervisor, :terminate_child, [Ixway.Supervisor, Registry])
    assert {:ok, _} = :erpc.call(peer, Supervisor, :restart_child, [Ixway.Supervisor, Registry])
    assert :error = :erpc.call(peer, Registry, :backend, [previous.id])
    assert [previous.id] == :erpc.call(peer, Registry, :resource_members, ["resource:latest-gpu"])
    assert :ok = :erpc.call(peer, InFlight, :reset, [])

    assert eventually(fn ->
             :erpc.call(peer, Registry, :resource_members, ["resource:latest-gpu"]) == :unknown
           end)

    assert :error = :erpc.call(peer, Registry, :backend, [previous.id])
  end

  defp eventually(check, remaining \\ 100)
  defp eventually(check, 0), do: check.()

  defp eventually(check, remaining) do
    if check.() do
      true
    else
      receive do
      after
        25 -> eventually(check, remaining - 1)
      end
    end
  end
end
