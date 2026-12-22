defmodule IxwayWeb.DashboardMetricsPage do
  @moduledoc """
  The development metrics page loads history from the node it is displaying.

  LiveDashboard's history callback receives a metric but no selected-node
  context. This page adapter takes that context from the dashboard socket,
  fetches one bounded snapshot, then uses the built-in chart renderer and
  listener. A missing or unresponsive peer reporter yields no history, never
  the dashboard host's data. The read happens only on connected page mount.
  """
  use Phoenix.LiveDashboard.PageBuilder, refresher?: false

  alias IxwayWeb.{MetricsHistory, Telemetry}
  alias Phoenix.LiveDashboard.MetricsPage

  @impl true
  def init(_opts), do: {:ok, %{metrics: {Telemetry, :metrics}, metrics_history: nil}}

  @impl true
  def mount(params, session, socket) do
    snapshot =
      if Phoenix.LiveView.connected?(socket),
        do: history_snapshot(socket.assigns.page.node),
        else: %{}

    session = %{session | metrics_history: {MetricsHistory, :metrics_history, [snapshot]}}
    MetricsPage.mount(params, session, socket)
  end

  defp history_snapshot(target_node) do
    MetricsHistory.snapshot({MetricsHistory, target_node})
  catch
    :exit, _unavailable -> %{}
  end

  @impl true
  defdelegate menu_link(session, capabilities), to: MetricsPage

  @impl true
  defdelegate render(assigns), to: MetricsPage

  @impl true
  defdelegate handle_info(message, socket), to: MetricsPage
end
