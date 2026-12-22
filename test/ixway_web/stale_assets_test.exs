defmodule IxwayWeb.StaleAssetsTest do
  @moduledoc """
  A tab still running a previous build's CSS and JavaScript after a deploy
  reconnects to the new server and is drawn with new markup: it is told to
  reload (`IxwayWeb.StaleAssets`), in the flash group's own alert.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket

  # The endpoint of a release whose stylesheet is now app-new.css.
  defmodule Release do
    def config(:cache_static_manifest_latest),
      do: %{
        "assets/css/app.css" => "assets/css/app-new.css",
        "assets/js/app.js" => "assets/js/app-new.js"
      }
  end

  defp socket(tracked, opts \\ []) do
    %Socket{
      endpoint: Release,
      transport_pid: Keyword.get(opts, :transport, self()),
      parent_pid: Keyword.get(opts, :parent),
      assigns: %{flash: %{}, __changed__: %{}},
      private: %{connect_params: %{"_track_static" => tracked}, live_temp: %{}}
    }
  end

  defp flash(socket) do
    {:cont, socket} = IxwayWeb.StaleAssets.on_mount(:default, %{}, %{}, socket)
    socket.assigns.flash
  end

  test "a tab holding the previous build's assets is told to reload" do
    stale = [
      "http://ixway.test/assets/css/app-old.css?vsn=d",
      "http://ixway.test/assets/js/app-old.js"
    ]

    assert %{"assets_changed" => _} = flash(socket(stale))
  end

  test "a tab with this build's assets, a nested LiveView and a dead render are left alone" do
    fresh = [
      "http://ixway.test/assets/css/app-new.css?vsn=d",
      "http://ixway.test/assets/js/app-new.js"
    ]

    stale = ["http://ixway.test/assets/css/app-old.css"]

    assert flash(socket(fresh)) == %{}
    assert flash(socket(stale, parent: self())) == %{}
    assert flash(socket(stale, transport: nil)) == %{}
  end

  test "the notice is an alert whose Reload loads the page again" do
    html =
      render_component(&IxwayWeb.Layouts.flash_group/1, flash: %{"assets_changed" => "reload"})

    assert html =~ ~s(id="assets-changed")
    assert html =~ ~s(role="alert")
    assert html =~ ~s(id="assets-changed-reload" href="")
    refute render_component(&IxwayWeb.Layouts.flash_group/1, flash: %{}) =~ "assets-changed"
  end
end
