defmodule IxwayWeb.PinnedQueriesLive do
  @moduledoc """
  The saved queries pinned to the overview, as panels — the cheap version
  of custom dashboards (ADR-0068, saved queries and export).

  A nested LiveView the overview renders in one line, so the overview
  itself stays a subscription and a render. Each pinned query runs on
  `Ixway.QueryRepo` under the viewer's own `Ixway.Query.Scope` — the same
  caps, the same gate, the same per-user slot as `/explore`, so a pinned
  panel can read `busy` while the viewer's own query runs — and renders
  through the dashboard widget (`IxwayWeb.DashboardLive.Widget.card/1`):
  the chart `Ixway.Query.choose_viz/2` picks with its Chart/Table switch,
  the window and freshness line, and every row.

  Refresh rides the overview's own cadence: the panel subscribes to the
  overview topic and re-runs its queries on a broadcast, but no more than
  once a minute, because a query is a scan and the overview's figures move
  on every settled request.
  """

  use IxwayWeb, :live_view

  alias Ixway.Access
  alias Ixway.Observe.Overview
  alias Ixway.Query
  alias Ixway.Query.{Problem, Scope, Spec}
  alias Ixway.SavedQueries
  alias IxwayWeb.{DashboardLive.Widget, ExploreLink, UserAuth}

  @min_refresh_seconds 60

  @impl true
  def mount(_params, session, socket) do
    owner_id = session["owner_id"]

    {socket, result} = UserAuth.mount_browser_session(socket, session)

    access =
      case result do
        {:ok, %{user: %{id: ^owner_id}} = scope, _deadlines} -> scope
        _ -> nil
      end

    if access && connected?(socket) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Overview.topic(:day))
      Phoenix.PubSub.subscribe(Ixway.PubSub, Access.topic())
    end

    {:ok,
     socket
     |> assign(:current_scope, access)
     |> assign(:ran_at, nil)
     |> refresh()
     |> IxwayWeb.AccessPolicy.attach(session), layout: false}
  end

  @impl true
  def handle_info({:overview, _window, _snapshot}, socket) do
    stale? =
      is_nil(socket.assigns.ran_at) or
        System.monotonic_time(:second) - socket.assigns.ran_at >= @min_refresh_seconds

    {:noreply, if(stale?, do: refresh(socket), else: socket)}
  end

  def handle_info({:access_changed, _user_id, _revision}, socket), do: {:noreply, refresh(socket)}

  defp refresh(socket) do
    caller = socket.assigns.current_scope
    panels = run_panels(SavedQueries.pinned(caller), caller)

    socket
    |> assign(:panels, panels)
    |> assign(:ran_at, System.monotonic_time(:second))
  end

  defp run_panels([], _caller), do: []

  defp run_panels(pins, caller) do
    query_scope = Scope.for_caller(caller)

    for saved <- pins do
      %{
        id: saved.id,
        widget: %{"id" => saved.id, "title" => saved.name, "width" => 1},
        state: run(saved, query_scope)
      }
    end
  end

  # The widget's state (`Widget.state/0`): the result with the chart the
  # dashboard would pick for it, or the reason it has none as a Problem.
  defp run(saved, scope) do
    scope = if saved.project_id, do: Scope.restrict(scope, [saved.project_id]), else: scope

    with {:ok, spec} <- load(saved),
         {:ok, viz} <- Query.choose_viz(spec, "auto"),
         {:ok, result} <- execute(spec, scope) do
      {:ok, result, viz, DateTime.utc_now()}
    end
  end

  defp load(saved) do
    case SavedQueries.load(saved) do
      {:ok, spec} -> {:ok, spec}
      {:error, problems} -> {:error, stale(problems)}
    end
  end

  defp execute(spec, scope) do
    case Query.run(spec, scope) do
      {:ok, result} -> {:ok, result}
      {:error, {:invalid, problems}} -> {:error, stale(problems)}
      {:error, reason} -> {:error, Problem.new("query", error_text(reason))}
    end
  end

  defp stale(problems),
    do:
      Problem.new(
        "query",
        "The saved query no longer parses: " <>
          Enum.map_join(problems, "; ", &"#{&1.path} — #{&1.message}")
      )

  defp error_text(:busy), do: "A query is already running for you."
  defp error_text(:timeout), do: "Cancelled at the statement timeout."
  defp error_text(:disabled), do: "Queries are turned off on this deployment."
  defp error_text(_other), do: "The query failed."

  # The panel's own question on `/explore`, where it can be taken apart;
  # a panel that did not run opens the empty builder.
  defp explore_href({:ok, result, _viz, _at}), do: ExploreLink.href(Spec.to_map(result.spec))
  defp explore_href(_state), do: ~p"/explore"

  @impl true
  def render(assigns) do
    ~H"""
    <section :if={@panels != []} id="pinned-queries" class="mt-6 grid gap-4 md:grid-cols-2">
      <Widget.card
        :for={panel <- @panels}
        id={"pinned-#{panel.id}"}
        widget={panel.widget}
        state={panel.state}
      >
        <:actions>
          <.link
            id={"pinned-#{panel.id}-explore"}
            navigate={explore_href(panel.state)}
            class="link link-hover text-base-content/60"
          >
            Open in Data Explorer
          </.link>
        </:actions>
      </Widget.card>
    </section>
    """
  end
end
