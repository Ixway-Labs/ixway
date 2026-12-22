defmodule IxwayWeb.SessionLive.Show.Links do
  @moduledoc "Filter-preserving links between session views, pinned calls, turns and related reports."

  use IxwayWeb, :verified_routes

  alias Ixway.Query.Filter
  alias IxwayWeb.{Drill, Filters}

  @filter_opts [entity: :requests, page_params: ["id", "call", "t", "agent"]]

  @doc "Names the page parameters reserved alongside request filters."
  @spec filter_opts() :: Filters.opts()
  def filter_opts, do: @filter_opts

  # Every URL this page writes for itself: the filter as `Filters.encode/2`
  # (or, from the bar, `Filters.to_params/3`) spells it, plus the page's own
  # params. One spelling for the bar, the tabs, the turn pin and the alias
  # rewrite, and it is `/requests`' spelling.
  @doc "Applies the filter bar without leaving the current session view."
  @spec filtered_path(socket :: Phoenix.LiveView.Socket.t(), filter_params :: map()) :: String.t()
  def filtered_path(socket, filter_params) do
    session_path(
      socket.assigns.session.id,
      Map.put(filter_params, "view", socket.assigns.view),
      socket.assigns.via
    )
  end

  # `/waste` narrowed to this session over its own span — the replay the
  # tree tab counts, priced.
  @doc "Opens replay cost for this session over its own time span."
  @spec waste_href(session :: map(), via :: atom()) :: String.t() | nil
  def waste_href(session, via) do
    Drill.to(
      {:waste, Filter.put(Filter.new(:requests), {:session, :eq, session.id})},
      %{window: %{from: session.started_at, to: nil}, via: via}
    )
  end

  # This session's requests on `/requests`, narrowed the way this table is:
  # the session becomes the clause that page speaks and the filter rides
  # along unchanged, over all time because the session may be older than the
  # week `/requests` opens on.
  @doc "Carries the session and current request filter to the requests list."
  @spec requests_href(session :: map(), filter :: Filter.t(), via :: atom()) :: String.t() | nil
  def requests_href(session, filter, via) do
    Drill.to(
      {:requests, Filter.put(filter, {:session, :eq, session.id})},
      %{window: :all, via: via}
    )
  end

  # The same destination for the header's unpriced count, whatever the
  # table is filtered to: the count is session-wide, so its list is too.
  @doc "Opens all unpriced requests for the session, independent of the table filter."
  @spec unpriced_href(session :: map(), via :: atom()) :: String.t() | nil
  def unpriced_href(session, via) do
    requests_href(session, Filter.put(Filter.new(:requests), {:unpriced, :eq, true}), via)
  end

  # The tabs carry the filter with them. Without this a reader who narrowed the
  # tree and then looked at the timeline got the whole session back, silently —
  # the filter bar still showed their selection while the page below it had
  # stopped honouring it.
  @doc "Changes tabs while retaining the selected request filters."
  @spec tab_path(
          session_id :: String.t(),
          filter :: Filter.t(),
          view :: String.t(),
          via :: atom()
        ) :: String.t()
  def tab_path(session_id, filter, view, via) do
    session_path(
      session_id,
      filter |> Filters.encode(@filter_opts) |> Map.put("view", view),
      via
    )
  end

  @doc "Opens a timeline turn with the current filter and origin."
  @spec turn_path(socket :: Phoenix.LiveView.Socket.t(), turn_id :: String.t()) :: String.t()
  def turn_path(socket, turn_id) do
    query =
      socket.assigns.filter
      |> Filters.encode(@filter_opts)
      |> Map.merge(%{"view" => "timeline", "turn" => turn_id})

    session_path(socket.assigns.session.id, query, socket.assigns.via)
  end

  # The same URL with the alias resolved: filters and the turn address ride
  # across, nothing else does.
  @doc "Resolves a legacy view while preserving the turn or call pin."
  @spec canonical_path(socket :: Phoenix.LiveView.Socket.t(), params :: map()) :: String.t()
  def canonical_path(socket, params) do
    query =
      socket.assigns.filter
      |> Filters.encode(@filter_opts)
      |> Map.merge(%{
        "view" => socket.assigns.view,
        "turn" => params["turn"],
        "call" => params["call"]
      })

    session_path(socket.assigns.session.id, query, socket.assigns.via)
  end

  # Every address this page builds for itself keeps the reader's origin, so a
  # tab, a filter or a turn never moves them to another space (ADR-0216).
  @doc "Keeps the reader’s origin and omits blank selectors."
  @spec session_path(session_id :: String.t(), query :: map(), via :: atom()) :: String.t()
  def session_path(session_id, query, via) do
    query = if via, do: Map.put(query, "via", Atom.to_string(via)), else: query
    # drill: own address — the page's tabs and filters, carrying `via` above
    ~p"/sessions/#{session_id}?#{drop_empty(query)}"
  end

  defp drop_empty(query), do: Enum.reject(query, fn {_key, value} -> value in [nil, "", []] end)

  # A drill into composition covers this session's own span, first to last
  # request (`/composition` reads a custom from/to), not all of history.

  @doc "Bounds a drill to the session’s observed activity."
  @spec session_window(session :: map()) :: %{from: DateTime.t(), to: DateTime.t() | nil}
  def session_window(session), do: %{from: session.started_at, to: session.last_seen_at}
end
