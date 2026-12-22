defmodule Ixway.Routing.AllocationClusterTest do
  use Ixway.DataCase, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.Gateway.Dispatch
  alias Ixway.Operator.{Setting, Settings, SettingsCache}
  alias Ixway.Routing.{Allocation, Reclamation}

  test "two real gateway nodes hand capacity over only after the old CAS fence drains" do
    {:ok, cluster} = LocalCluster.start_link(2)
    {:ok, [a, b]} = LocalCluster.nodes(cluster)
    backend = "dynamic-cluster"
    config = %{"limit" => 2, "dynamic" => true, "batch_wait_ms" => 10_000}
    Settings.put("routing.dispatch", %{backend => config})
    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)

    for peer <- [a, b] do
      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])

      :erpc.call(peer, SettingsCache, :put, [
        %Setting{key: "routing.dispatch", value: %{"value" => %{backend => config}}}
      ])
    end

    grant_a = heartbeat(a, backend)
    assert grant_a["limit"] == 2
    install(a, backend, config, grant_a)

    {:ok, holder1} =
      :erpc.call(a, Agent, :start, [Dispatch, :acquire, [backend, :interactive, 0], []])

    {:ok, holder2} =
      :erpc.call(a, Agent, :start, [Dispatch, :acquire, [backend, :interactive, 0], []])

    heartbeat(a, backend)

    {:ok, _waiter} = :erpc.call(b, Task, :start, [Dispatch, :acquire, [backend, :batch, 10_000]])
    eventually(b, fn -> :erpc.call(b, Dispatch, :snapshot, [backend]).queued == 1 end)
    assert heartbeat(b, backend)["held"] == 0
    reduction = heartbeat(a, backend)
    assert reduction["limit"] == 1
    assert reduction["held"] == 2
    install(a, backend, config, reduction)
    assert heartbeat(b, backend)["held"] == 0

    :erpc.call(a, Agent, :stop, [holder1])
    eventually(a, fn -> :erpc.call(a, Dispatch, :snapshot, [backend]).active == 1 end)
    assert heartbeat(a, backend)["held"] == 1
    grant_b = heartbeat(b, backend)
    assert grant_b["limit"] == 1
    install(b, backend, config, grant_b)
    eventually(b, fn -> :erpc.call(b, Dispatch, :snapshot, [backend]).queued == 0 end)
    eventually(b, fn -> :erpc.call(b, Dispatch, :snapshot, [backend]).active == 0 end)

    {:ok, _holder3} =
      :erpc.call(b, Agent, :start, [Dispatch, :acquire, [backend, :interactive, 0], []])

    assert :erpc.call(a, Dispatch, :snapshot, [backend]).active +
             :erpc.call(b, Dispatch, :snapshot, [backend]).active == 2

    install(a, backend, config, grant_a)
    assert {:error, :capacity} = :erpc.call(a, Dispatch, :acquire, [backend, :interactive, 0])

    # A persisted tombstone still refuses the old incarnation after its charged
    # permits are explicitly released and reassigned to the surviving gateway.
    {:ok, fenced} = Reclamation.fence(backend, Atom.to_string(a), "cluster-test")
    :erpc.call(a, Agent, :stop, [holder2])
    eventually(a, fn -> :erpc.call(a, Dispatch, :snapshot, [backend]).active == 0 end)

    {:ok, _} =
      Reclamation.release(backend, Atom.to_string(a), fenced["revision"], %{
        "actor" => "cluster-test",
        "upstream_stopped" => true,
        "evidence" => "Test owner stopped and all synthetic upstream holders drained"
      })

    assert {:error, :incarnation_fenced} =
             Allocation.heartbeat(backend, Atom.to_string(a), %{
               "revision" => fenced["revision"],
               "active" => 0,
               "queued" => 0
             })

    assert heartbeat(b, backend)["held"] == 2
  end

  defp heartbeat(peer, backend) do
    snap = :erpc.call(peer, Dispatch, :allocation_snapshot, [backend])

    assert {:ok, %{grant: grant}} =
             Allocation.heartbeat(backend, Atom.to_string(peer), %{
               "revision" => snap.revision,
               "active" => snap.active,
               "queued" => snap.queued
             })

    grant
  end

  defp install(peer, backend, config, grant) do
    deadline = :erpc.call(peer, System, :monotonic_time, [:millisecond]) + 10_000

    :erpc.call(peer, Dispatch, :install_grant, [
      backend,
      config,
      grant["revision"],
      grant["limit"],
      deadline
    ])
  end

  defp eventually(peer, fun), do: Ixway.TestSync.await({Dispatch, peer}, fun)
end
