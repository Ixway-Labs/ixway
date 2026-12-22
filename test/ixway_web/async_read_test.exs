defmodule IxwayWeb.AsyncReadTest do
  @moduledoc """
  `IxwayWeb.AsyncRead`: the Cost pages' figures are one read off the mount.

  What is checked here is what a reader can see: the dead render carries no
  figures (so it never claims "no waste" for a window nobody has read), a
  landed read assigns them, a failed one says so, and refresh is disabled
  while a read is in flight.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias IxwayWeb.AsyncRead
  alias Phoenix.LiveView.Socket

  describe "the socket helpers" do
    test "a disconnected socket is not read" do
      socket = AsyncRead.init(%Socket{})
      assert AsyncRead.start(socket, fn -> flunk("read on the dead render") end) == socket
      assert socket.assigns.read_at == nil
      refute socket.assigns.loading?
    end

    test "a landed read assigns the figures and stops loading" do
      socket =
        %Socket{}
        |> AsyncRead.init()
        |> Phoenix.Component.assign(:loading?, true)
        |> then(&AsyncRead.landed({:ok, %{rows: [1], read_at: ~U[2026-09-01 00:00:00Z]}}, &1))

      assert socket.assigns.rows == [1]
      assert socket.assigns.read_at == ~U[2026-09-01 00:00:00Z]
      refute socket.assigns.loading?
    end

    test "a failed read keeps what was on screen and records the failure" do
      socket =
        %Socket{}
        |> AsyncRead.init()
        |> Phoenix.Component.assign(rows: [1], loading?: true)
        |> then(&AsyncRead.landed({:exit, :boom}, &1))

      assert socket.assigns.rows == [1]
      assert socket.assigns.failed == :boom
      refute socket.assigns.loading?
    end
  end

  describe "the components" do
    test "refresh is disabled and the indicator shown only while loading" do
      loading = render_component(&AsyncRead.status/1, id: "p", loading: true, label: "x")
      idle = render_component(&AsyncRead.status/1, id: "p", loading: false, label: "x")

      assert loading
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("button#p-refresh[disabled]")
             |> Enum.count() == 1

      assert loading |> LazyHTML.from_fragment() |> LazyHTML.query("#p-loading") |> Enum.count() ==
               1

      assert idle
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("button#p-refresh[disabled]")
             |> Enum.count() == 0

      assert idle |> LazyHTML.from_fragment() |> LazyHTML.query("#p-loading") |> Enum.count() == 0
    end

    test "the failure alert renders only for a failed read" do
      assert render_component(&AsyncRead.failed/1, id: "f", failed: :boom, label: "x") =~ "failed"
      refute render_component(&AsyncRead.failed/1, id: "f", failed: nil, label: "x") =~ "failed"
    end
  end

  describe "the pages" do
    setup :register_and_log_in_user

    test "Cache, Waste and Savings paint without reading, then land their figures", %{
      conn: conn
    } do
      for {path, figures} <- [
            {~p"/cache", "#cache-coverage"},
            {~p"/waste", "#waste-figures"},
            {~p"/savings", "#savings-figures"}
          ] do
        # The dead render is the HTTP response: no read, so no figures.
        dead = conn |> get(path) |> html_response(200) |> LazyHTML.from_document()
        assert dead |> LazyHTML.query(figures) |> Enum.count() == 0, path

        {:ok, view, _html} = live(conn, path)
        render_async(view, 5_000)
        assert has_element?(view, figures), path
      end
    end
  end
end
