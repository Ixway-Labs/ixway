defmodule Ixway.Fleet.TrafficClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 60_000

  alias Ixway.Fleet.Traffic

  test "one remote settlement appears once on each connected collector" do
    cluster = start_supervised!({LocalCluster, {1, []}})
    {:ok, [peer]} = LocalCluster.nodes(cluster)
    # LocalCluster's early Swoosh boot can leave a dashboard logger handler;
    # the existing fleet cluster harness uses the same recovery before boot.
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
    :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
    assert {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    backend = "traffic-cluster-#{System.unique_integer([:positive])}"
    row = %{backend_id: backend, output_tokens: 123, unpriced: true, http_status: 200}

    :erpc.call(peer, Phoenix.PubSub, :broadcast, [
      Ixway.PubSub,
      Ixway.Observe.tail_topic(),
      {:gateway_request, row}
    ])

    eventually(fn -> observed?(Traffic.snapshot(), backend) end)
    eventually(fn -> observed?(:erpc.call(peer, Traffic, :snapshot, []), backend) end)
    assert {:ok, local} = Traffic.snapshot()
    assert {:ok, remote} = :erpc.call(peer, Traffic, :snapshot, [])
    assert local.backends[backend].count == 1
    assert remote.backends[backend].count == 1
    assert local.backends[backend].output_tokens == 123
    assert remote.backends[backend].output_tokens == 123
  end

  defp observed?({:ok, %{backends: backends}}, backend), do: Map.has_key?(backends, backend)
  defp observed?(_, _), do: false

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: assert(check.())

  defp eventually(check, attempts) do
    if check.(),
      do: :ok,
      else:
        (
          ref = make_ref()
          Process.send_after(self(), {:retry, ref}, 20)
          assert_receive {:retry, ^ref}, 1_000
          eventually(check, attempts - 1)
        )
  end
end
