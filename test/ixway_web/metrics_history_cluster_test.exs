defmodule IxwayWeb.MetricsHistoryClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000

  alias IxwayWeb.{DashboardMetricsPage, MetricsHistory, Telemetry}
  alias Phoenix.LiveView.Socket
  @sample [:ixway, :dashboard, :sample]

  test "the selected peer's history is used instead of the dashboard host's" do
    start_supervised!({MetricsHistory, metrics: Telemetry.metrics()})
    :telemetry.execute(@sample, %{requests: 6}, %{})
    cluster = start_supervised!({LocalCluster, {1, applications: [:mix, :logger]}})
    {:ok, [peer]} = LocalCluster.nodes(cluster)
    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:phoenix_live_dashboard])

    {:ok, reporter} =
      :erpc.call(peer, GenServer, :start, [
        MetricsHistory,
        [metrics: Telemetry.metrics()],
        [name: MetricsHistory]
      ])

    :ok = :erpc.call(peer, :telemetry, :execute, [@sample, %{requests: 21}, %{}])
    {:ok, session} = DashboardMetricsPage.init([])
    socket = %Socket{transport_pid: self(), assigns: %{__changed__: %{}, page: %{node: peer}}}
    {:ok, mounted} = DashboardMetricsPage.mount(%{"nav" => "ixway"}, session, socket)
    assert mounted.assigns.page.node == peer
    assert_receive {:phoenix, :send_update, {_chart, %{data: data}}}
    assert Enum.any?(data, fn {_label, measurement, _time} -> measurement == 21 end)
    refute Enum.any?(data, fn {_label, measurement, _time} -> measurement == 6 end)

    :ok = :erpc.call(peer, GenServer, :stop, [reporter])
    assert {:ok, _mounted} = DashboardMetricsPage.mount(%{"nav" => "ixway"}, session, socket)
    refute_received {:phoenix, :send_update, _}
  end
end
