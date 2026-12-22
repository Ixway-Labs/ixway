defmodule IxwayWeb.PlatformAnalyticsController do
  @moduledoc "Authenticated, CSRF-protected finite-vocabulary page measurement ingestion."
  use IxwayWeb, :controller
  alias Ixway.PlatformAnalytics

  @pages %{
    "overview" => IxwayWeb.OverviewLive,
    "spend" => IxwayWeb.SpendLive,
    "composition" => IxwayWeb.CompositionLive,
    "cache" => IxwayWeb.CacheLive,
    "waste" => IxwayWeb.WasteLive,
    "reconcile" => IxwayWeb.ReconcileLive,
    "savings" => IxwayWeb.SavingsLive,
    "workforce" => IxwayWeb.WorkforceLive,
    "sessions" => IxwayWeb.SessionLive.Index,
    "outputs" => IxwayWeb.OutputLive.Index,
    "insights" => IxwayWeb.InsightsLive,
    # Repetition is Recurring work's Repeats method; an older client may still send it.
    "repetition" => IxwayWeb.InferenceDebtLive,
    "debt" => IxwayWeb.InferenceDebtLive,
    "gateway_overview" => IxwayWeb.TrafficLive,
    "queue" => IxwayWeb.QueueLive,
    "requests" => IxwayWeb.RequestLive.Index,
    "routing" => IxwayWeb.RoutingLive,
    "backends" => IxwayWeb.FleetLive,
    "applications" => IxwayWeb.ApplicationLive.Index,
    "workload" => IxwayWeb.WorkloadLive,
    "efficiency" => IxwayWeb.EfficiencyLive
  }

  @doc "Accepts a permitted page measurement for the signed-in reader."
  @spec create(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create(conn, %{"feature" => feature} = params) when map_size(params) == 1 do
    with true <- is_binary(feature) and byte_size(feature) <= 40,
         ^feature <- PlatformAnalytics.feature(feature),
         true <- page_allowed?(conn.assigns.current_scope, feature) do
      opted_out = get_req_header(conn, "dnt") == ["1"] or get_req_header(conn, "sec-gpc") == ["1"]
      Process.put({PlatformAnalytics, :opt_out}, opted_out)

      transport = %{
        ip: conn.remote_ip |> :inet.ntoa() |> to_string(),
        user_agent:
          conn
          |> get_req_header("user-agent")
          |> List.first()
          |> then(&String.slice(&1 || "", 0, 512))
      }

      PlatformAnalytics.record(conn.assigns.current_scope, feature, "view", nil, transport)
      send_resp(conn, 204, "")
    else
      _ -> send_resp(conn, 422, "Invalid usage event")
    end
  end

  def create(conn, _params), do: send_resp(conn, 422, "Invalid usage event")

  defp page_allowed?(scope, "cfg_" <> area), do: area in IxwayWeb.Configure.readable_pages(scope)
  defp page_allowed?(_scope, "my_" <> _page), do: true

  defp page_allowed?(scope, feature) when feature in ~w(traffic performance),
    do: IxwayWeb.AccessPolicy.gateway_metadata?(scope)

  defp page_allowed?(scope, "explore"),
    do: IxwayWeb.AccessPolicy.mountable?(IxwayWeb.ExploreLive, scope)

  defp page_allowed?(scope, "ask"), do: IxwayWeb.AccessPolicy.mountable?(IxwayWeb.AskLive, scope)

  defp page_allowed?(scope, feature) do
    case @pages[feature] do
      nil ->
        feature not in PlatformAnalytics.workflows() and
          IxwayWeb.AccessPolicy.full_dashboard?(scope)

      view ->
        IxwayWeb.AccessPolicy.mountable?(view, scope)
    end
  end
end
