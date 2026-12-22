defmodule IxwayWeb.Extensions do
  @moduledoc "Optional application components inside the existing authenticated shell."
  use Phoenix.Component

  attr :slot, :atom, required: true, values: [:account_settings, :navigation]
  attr :current_scope, :any, required: true

  @spec slot(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def slot(assigns) do
    assigns = assign(assigns, :component, Ixway.Extensions.component(assigns.slot))

    render_extension(assigns)
  end

  defp render_extension(
         %{slot: :navigation, component: component, current_scope: scope} = assigns
       )
       when not is_nil(component) and not is_nil(scope),
       do: component.render(assigns)

  defp render_extension(assigns) do
    ~H"""
    <.live_component
      :if={@component && @current_scope}
      module={@component}
      id={"application-extension-#{@slot}"}
      current_scope={@current_scope}
    />
    """
  end

  @doc "Preserves options for the deployment extension route."
  @spec init(opts :: keyword()) :: keyword()
  def init(opts), do: opts

  # The core router has already authenticated the browser and applied CSRF/CSP.
  # Extension routes remain under their reserved namespace and own their finer
  # permissions. Never turn a caller-selected name into a module.
  @doc "Dispatches authenticated extension routes to the deployment module or returns a missing route."
  @spec call(conn :: Plug.Conn.t(), opts :: keyword()) :: Plug.Conn.t()
  def call(conn, _opts) do
    case Ixway.Extensions.module() do
      nil -> Plug.Conn.send_resp(conn, 404, "Not found")
      extension -> extension.call(conn, extension.init([]))
    end
  end
end
