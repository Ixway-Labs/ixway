defmodule IxwayWeb.Dashboards do
  @moduledoc """
  Whether custom dashboards are offered in the UI.

  Dashboards (`Ixway.Dashboards`, `IxwayWeb.DashboardLive.*`) are kept but not
  offered yet: saved views come first. Off, nothing links to them (the Saved
  views menu, Data Explorer's link and its "Add to dashboard" form); the
  routes stay mounted, so a typed address still opens them.
  `config :ixway, :dashboards_exposed, true` offers them again.
  """

  @doc "Reports whether this deployment offers custom dashboards in the UI."
  @spec exposed?() :: boolean()
  def exposed?, do: Application.get_env(:ixway, :dashboards_exposed, false)
end
