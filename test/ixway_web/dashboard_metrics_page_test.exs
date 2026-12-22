defmodule IxwayWeb.DashboardMetricsPageTest do
  use ExUnit.Case, async: false

  alias IxwayWeb.{DashboardMetricsPage, MetricsHistory, Telemetry}
  alias Phoenix.LiveView.Socket

  @sample [:ixway, :dashboard, :sample]

  test "the page mounts charts using its node's retained history" do
    start_supervised!({MetricsHistory, metrics: Telemetry.metrics()})
    :telemetry.execute(@sample, %{requests: 19}, %{})
    {:ok, session} = DashboardMetricsPage.init([])
    socket = %Socket{transport_pid: self(), assigns: %{__changed__: %{}, page: %{node: node()}}}
    {:ok, mounted} = DashboardMetricsPage.mount(%{"nav" => "ixway"}, session, socket)
    assert mounted.assigns.nav == "ixway"
    assert_receive {:phoenix, :send_update, {_chart, %{data: data}}}
    assert Enum.any?(data, fn {_label, measurement, _time} -> measurement == 19 end)
  end

  test "a node without a reporter yields empty charts rather than borrowed history" do
    {:ok, session} = DashboardMetricsPage.init([])
    socket = %Socket{transport_pid: self(), assigns: %{__changed__: %{}, page: %{node: node()}}}
    assert {:ok, mounted} = DashboardMetricsPage.mount(%{"nav" => "ixway"}, session, socket)
    assert mounted.assigns.nav == "ixway"
    refute_received {:phoenix, :send_update, _}
  end
end
