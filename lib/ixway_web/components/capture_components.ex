defmodule IxwayWeb.CaptureComponents do
  @moduledoc """
  The instance capture switch, said where a key's capture box or a request's
  missing body would otherwise point at the key.

  A body is stored only when **Store request and response bodies**
  (`gateway.raw_capture`) and the request's key both allow it
  (`Ixway.Observe.Writer`). With the switch off, every key's capture box can
  still read ticked: an installation upgraded from a release where capture was
  off by default keeps that policy, while its keys were created with capture
  on. Without this note a reader looks for the cause on the key.
  """

  use Phoenix.Component

  import IxwayWeb.DashboardComponents, only: [info: 1]

  alias IxwayWeb.Configure

  @doc "Where the instance switch is turned on: its row on Data & Privacy."
  @spec setting_path() :: String.t()
  def setting_path, do: Configure.path("privacy") <> "#setting-gateway-raw_capture"

  attr :id, :string, required: true
  attr :class, :any, default: nil

  @doc "States that the instance switch is off, links to it, and says why a ticked key stores nothing."
  @spec instance_capture_off(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def instance_capture_off(assigns) do
    ~H"""
    <span id={@id} class={["inline-flex flex-wrap items-center gap-1", @class]} role="note">
      Instance capture is off, so no key stores bodies.
      <.link navigate={setting_path()} class="link">Turn it on</.link>
      <.info label="Why a ticked key stores nothing" id={@id <> "-info"}>
        A body is stored only when Store request and response bodies and the key both allow it.
        An upgraded installation keeps the capture policy it had.
      </.info>
    </span>
    """
  end
end
