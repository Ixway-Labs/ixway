defmodule Ixway.Billing.ProjectorClusterTest do
  use Ixway.DataCase, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Billing.{Governance, Projector}
  alias Ixway.Gateway.BillingPolicy
  @moduletag :distributed
  @moduletag timeout: 120_000

  test "peers invalidate a withdrawn snapshot, expire while disconnected and recover their cache owner" do
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)
    Enum.each([first, second], &boot/1)
    # This scope has no database authority. Simulate a previously served value;
    # a genuine cross-node publication must replace it from database truth.
    scope = Ecto.UUID.generate()
    snapshot = %{scope => %{"tariffs" => %{"old" => %{"revision" => "retired"}}}}
    for peer <- [first, second], do: :erpc.call(peer, BillingPolicy, :replace, [snapshot])
    assert :erpc.call(first, BillingPolicy, :get, [scope]) == snapshot[scope]
    :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, Projector])
    Phoenix.PubSub.broadcast(Ixway.PubSub, Governance.topic(), :billing_changed)
    assert eventually(fn -> :erpc.call(first, BillingPolicy, :get, [scope]) == %{} end)
    assert :erpc.call(second, BillingPolicy, :get, [scope]) == snapshot[scope]
    clock = :erpc.call(second, System, :monotonic_time, [:millisecond])
    :erpc.call(second, :ets, :insert, [BillingPolicy, {:snapshot, clock - 90_001, snapshot}])
    assert :erpc.call(second, BillingPolicy, :get, [scope]) == %{}
    {:ok, _} = :erpc.call(second, Supervisor, :restart_child, [Ixway.Supervisor, Projector])
    :ok = :erpc.call(first, Supervisor, :terminate_child, [Ixway.Supervisor, BillingPolicy])
    assert :erpc.call(first, BillingPolicy, :get, [scope]) == %{}
    {:ok, _} = :erpc.call(first, Supervisor, :restart_child, [Ixway.Supervisor, BillingPolicy])
    :erpc.call(first, Kernel, :send, [Projector, :sweep])

    assert eventually(fn ->
             :erpc.call(first, :ets, :lookup, [BillingPolicy, :snapshot]) != []
           end)
  end

  defp boot(peer) do
    _ = :erpc.call(peer, Application, :load, [:swoosh])
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
    _ = :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
    {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    :ok = :erpc.call(peer, Sandbox, :mode, [Repo, :auto])
    :ok = :erpc.call(peer, Application, :put_env, [:ixway, :warm_caches, true])
    :ok = :erpc.call(peer, Supervisor, :terminate_child, [Ixway.Supervisor, Projector])
    {:ok, _} = :erpc.call(peer, Supervisor, :restart_child, [Ixway.Supervisor, Projector])
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(_, 0), do: false

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      ref = make_ref()
      Process.send_after(self(), {:retry, ref}, 50)
      assert_receive {:retry, ^ref}, 1_000
      eventually(check, attempts - 1)
    end
  end
end
