defmodule Ixway.Gateway.DispatchClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.Gateway.Dispatch
  alias Ixway.Operator.{Setting, SettingsCache}

  test "two gateways hold only their disjoint allowances for one shared backend" do
    {:ok, cluster} = LocalCluster.start_link(2)
    {:ok, [first, second]} = LocalCluster.nodes(cluster)
    allowances = %{Atom.to_string(first) => 1, Atom.to_string(second) => 1}

    setting = %Setting{
      key: "routing.dispatch",
      value: %{
        "value" => %{
          "shared-capacity" => %{"limit" => 2, "node_limits" => allowances}
        }
      }
    }

    for peer <- [first, second] do
      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
      :ok = :erpc.call(peer, SettingsCache, :put, [setting])

      {:ok, _holder} =
        :erpc.call(peer, Agent, :start, [
          Dispatch,
          :acquire,
          ["shared-capacity", :interactive, 0],
          []
        ])

      assert :erpc.call(peer, Dispatch, :snapshot, ["shared-capacity"]).active == 1

      assert {:error, :capacity} =
               :erpc.call(peer, Dispatch, :acquire, ["shared-capacity", :interactive, 0])
    end
  end
end
