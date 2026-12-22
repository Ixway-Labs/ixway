defmodule IxwayWeb.RedirectController do
  @moduledoc """
  The addresses the UI restructure moved, redirected for one release
  (ADR-0212): `/settings`, `/access`, `/keys`, `/connect`, and `/configure`
  itself, which opens the first area the reader may use: Setup, for anyone
  who may open any (ADR-0248 decision 7). `/configure/backends` is
  Providers & Models now, and keeps its query string. `/efficiency/repetition`
  is Recurring work's Repeats method.

  A browser keeps a URL fragment across a redirect that names none, so a
  setting anchor on an old `/settings#setting-…` link survives.
  """
  use IxwayWeb, :controller

  alias IxwayWeb.{AccessPolicy, Configure}

  @sections ~w(gateway routing access privacy insights security integrations system operations activity runtime people)

  @doc "Opens the home page allowed by the current reader's access policy."
  @spec home(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def home(conn, _params),
    do: redirect(conn, to: AccessPolicy.home_path(conn.assigns.current_scope))

  @doc "Opens the request list in live mode."
  @spec live_requests(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def live_requests(conn, _params), do: redirect(conn, to: ~p"/requests?mode=live")

  @doc "Redirects the legacy gateway route to its overview."
  @spec gateway(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def gateway(conn, _params), do: redirect(conn, to: ~p"/gateway")

  @doc "Opens the performance section, preserving supported report windows."
  @spec gateway_performance(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def gateway_performance(conn, %{"window" => window}) when window in ["24h", "7d"],
    do: redirect(conn, to: ~p"/gateway?window=#{window}" <> "#performance")

  def gateway_performance(conn, _params), do: redirect(conn, to: ~p"/gateway#performance")

  @doc "Opens applications with the personal scope selected."
  @spec my_applications(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def my_applications(conn, _params), do: redirect(conn, to: ~p"/applications?scope=mine")

  @doc "Opens the routing page at the route inspector."
  @spec route_inspector(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def route_inspector(conn, _params), do: redirect(conn, to: ~p"/routing" <> "#route-inspector")

  @doc "Opens the first configuration area available to this reader."
  @spec configure(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def configure(conn, params) do
    scope = conn.assigns.current_scope

    area = Enum.find(Configure.areas(), &AccessPolicy.configure_area?(&1.slug, scope))

    case area do
      nil -> redirect(conn, to: ~p"/me")
      %{slug: slug} -> redirect(conn, to: Configure.area_path(slug) <> query(params, ~w(from)))
    end
  end

  @doc "Preserves the query string when opening provider settings."
  @spec providers(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def providers(conn, _params) do
    query = if conn.query_string == "", do: "", else: "?" <> conn.query_string
    redirect(conn, to: Configure.area_path("providers") <> query)
  end

  @doc """
  Composition, MCP servers and Network moved under `/agents/` (Organization
  › Observe › Agents). The old path, its segments and its query string are
  kept, so a bookmarked `/mcp-servers/github?window=month` still lands on
  that server under that window. Bare `/agents` opens Composition.
  """
  @spec agents(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def agents(conn, _params) do
    # The router matched one of the moved prefixes, so the raw (still
    # encoded) path is a local address under `/agents`.
    path =
      case conn.path_info do
        ["agents"] -> ~p"/agents/composition"
        _moved -> "/agents" <> conn.request_path
      end

    query = if conn.query_string == "", do: "", else: "?" <> conn.query_string
    redirect(conn, to: path <> query)
  end

  @doc """
  Repetition became the Repeats method of Recurring work
  (`IxwayWeb.InferenceDebtLive`). The query string is kept, with
  `method=repeats`; an address that named no window keeps the week
  Repetition opened on, since Recurring work's default is a month.
  """
  @spec repetition(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def repetition(conn, params) do
    params =
      if Enum.any?(~w(window from to), &Map.has_key?(params, &1)),
        do: params,
        else: Map.put(params, "window", "week")

    redirect(conn, to: ~p"/inference-debt?#{Map.put(params, "method", "repeats")}")
  end

  @doc "Maps a legacy settings section to its current configuration area."
  @spec settings(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def settings(conn, params) do
    section = params["section"]
    rest = Map.drop(params, ["section"])

    redirect(conn,
      to: Configure.path(if(section in @sections, do: section, else: "gateway"), rest)
    )
  end

  @doc "Opens access settings with the supported return context."
  @spec access(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def access(conn, params),
    do: redirect(conn, to: Configure.area_path("access") <> query(params, ~w(from)))

  @doc "Opens personal keys with the requested credential type."
  @spec keys(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def keys(conn, params), do: redirect(conn, to: ~p"/me/keys" <> query(params, ~w(type)))

  @doc "Opens the personal key connection guide."
  @spec connect(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def connect(conn, _params), do: redirect(conn, to: ~p"/me/keys/connect")

  defp query(params, keys) do
    case Map.take(params, keys) do
      kept when map_size(kept) == 0 -> ""
      kept -> "?" <> URI.encode_query(kept)
    end
  end
end
