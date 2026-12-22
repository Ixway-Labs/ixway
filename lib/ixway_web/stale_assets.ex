defmodule IxwayWeb.StaleAssets do
  @moduledoc """
  Tells a tab still running a previous build's CSS and JavaScript to reload.

  A LiveView reconnects by itself after a deploy, and is then drawn by the
  new server: new markup, with the stylesheet and scripts the tab loaded
  before. Classes the old stylesheet lacks draw unstyled, and hooks the old
  scripts lack do nothing, so the page looks and acts broken. The root
  layout tracks its assets (`phx-track-static`), and a connecting LiveView
  learns whether they changed (`Phoenix.LiveView.static_changed?/1`, from
  the digested names of the release's cache manifest). When they did, the
  page shows a notice with a Reload link (`IxwayWeb.Layouts.flash_group/1`,
  flash `:assets_changed`), styled with classes every earlier build had,
  rather than reloading by itself: whatever the reader typed stays theirs
  until they choose.

  Every LiveView mounts this (`IxwayWeb.live_view/0`); a nested one has no
  assets of its own, and only a connected mount has any to compare.
  """

  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, static_changed?: 1]

  @doc false
  @spec on_mount(
          stage :: :default,
          params :: map() | :not_mounted_at_router,
          session :: map(),
          socket :: Phoenix.LiveView.Socket.t()
        ) :: {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    if changed?(socket),
      do: {:cont, put_flash(socket, :assets_changed, "reload")},
      else: {:cont, socket}
  end

  # Only a root LiveView's connected mount carries the tab's tracked assets.
  defp changed?(socket) do
    is_nil(socket.parent_pid) and connected?(socket) and
      is_map(socket.private[:connect_params]) and static_changed?(socket)
  end
end
