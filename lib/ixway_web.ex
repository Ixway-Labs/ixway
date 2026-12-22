defmodule IxwayWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, components, channels, and so on.

  This can be used in your application as:

      use IxwayWeb, :controller
      use IxwayWeb, :html

  The definitions below will be executed for every controller,
  component, etc, so keep them short and clean, focused
  on imports, uses and aliases.

  Do NOT define functions inside the quoted expressions
  below. Instead, define additional modules and import
  those modules here.
  """

  @doc "Lists the static paths served by the endpoint and checked by verified routes."
  @spec static_paths() :: [String.t()]
  def static_paths, do: ~w(assets fonts images favicon.ico manifest.json robots.txt)

  @doc "Imports connection, controller and LiveView routing helpers for the browser and API pipelines."
  @spec router() :: Macro.t()
  def router do
    quote do
      use Phoenix.Router, helpers: false

      # Import common connection and controller functions to use in pipelines
      import Plug.Conn
      import Phoenix.Controller
      import Phoenix.LiveView.Router
    end
  end

  @doc "Sets up a Phoenix channel module."
  @spec channel() :: Macro.t()
  def channel do
    quote do
      use Phoenix.Channel
    end
  end

  @doc "Sets up HTML and JSON controllers with the application's translations and routes."
  @spec controller() :: Macro.t()
  def controller do
    quote do
      use Phoenix.Controller, formats: [:html, :json]

      use Gettext, backend: IxwayWeb.Gettext

      import Plug.Conn

      unquote(verified_routes())
    end
  end

  @doc "Installs shared view helpers and the stale-asset mount check."
  @spec live_view(opts :: keyword()) :: Macro.t()
  def live_view(opts \\ []) do
    quote do
      use Phoenix.LiveView, unquote(opts)

      # A tab still running a previous build's assets is told to reload.
      on_mount IxwayWeb.StaleAssets

      unquote(html_helpers())
    end
  end

  @doc "Installs the application's HTML helpers in a stateful LiveComponent."
  @spec live_component() :: Macro.t()
  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  @doc "Imports the shared template and component helpers for an HTML module."
  @spec html() :: Macro.t()
  def html do
    quote do
      use Phoenix.Component

      # Import convenience functions from controllers
      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      # Include general helpers for rendering HTML
      unquote(html_helpers())
    end
  end

  defp html_helpers do
    metric_components = [
      basis_marker: 1,
      cost_parts: 1,
      metric_number: 1,
      money: 1,
      stat: 1,
      tier_bar: 1,
      token_count: 1,
      token_tile: 1
    ]

    quote do
      # Translation
      use Gettext, backend: IxwayWeb.Gettext

      # HTML escaping functionality
      import Phoenix.HTML
      # Core UI components
      import IxwayWeb.CoreComponents
      # Dashboard vocabulary — money/1 and token_count/1 in particular, which
      # keep UNPRICED from ever rendering as $0.
      import IxwayWeb.DashboardComponents, except: unquote(metric_components)
      import IxwayWeb.DashboardMetrics, only: unquote(metric_components)
      # Only the component: `Pagination.page/2` and `page/4` are called by name
      # from a LiveView's own render, where an unqualified `page(...)` would say
      # nothing about what it does.
      import IxwayWeb.Pagination, only: [pager: 1]
      # The chart/table toggle every chart panel sits in (display rule R1).
      import IxwayWeb.Viz, only: [viz: 1]

      # Common modules used in templates
      # The control kit (ADR-0248): `<Controls.toggle>`, `<Controls.picker>`, …
      alias IxwayWeb.Controls
      alias IxwayWeb.Layouts
      alias IxwayWeb.Pagination
      alias Phoenix.LiveView.JS

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  @doc "Configures route verification against this endpoint, router and static paths."
  @spec verified_routes() :: Macro.t()
  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: IxwayWeb.Endpoint,
        router: IxwayWeb.Router,
        statics: IxwayWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/live_view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end

  defmacro __using__({:live_view, options}), do: live_view(options)
end
