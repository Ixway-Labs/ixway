defmodule IxwayWeb.LogoTest do
  @moduledoc """
  The logo components draw the kit's artwork, and the brand files a browser
  asks for are actually served.

  The release image has no `design/`, so `IxwayWeb.Logo` carries a copy of the
  kit's path data; the first test is what keeps the copy honest. The static
  checks guard `IxwayWeb.static_paths/0`: Plug.Static serves only the paths
  listed there, so a new file at the root 404s in every environment until it
  is added. A release links digested root-level names such as
  `/favicon-<hash>.ico`, which only the endpoint's `only_matching` serves.
  Test builds are not digested, so `scripts/container-service-smoke.exs`
  checks those names on the packaged image.
  """

  use IxwayWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.Logo

  @kit "design/telemetry/brand/svg"

  test "the components carry the kit's viewBox and path data" do
    for {file, {view_box, path}} <- Logo.sources() do
      svg = File.read!(Path.join(@kit, file))
      assert svg =~ ~s(viewBox="#{view_box}"), "#{file}: viewBox drifted from IxwayWeb.Logo"
      assert svg =~ ~s( d="#{path}"), "#{file}: path data drifted from IxwayWeb.Logo"
    end
  end

  test "the wordmark names the product and the chip's mark stays out of the way" do
    wordmark = render_component(&Logo.wordmark/1, %{}) |> LazyHTML.from_fragment()
    assert [svg] = wordmark |> LazyHTML.query("svg.ix-wordmark[role=img]") |> Enum.to_list()
    assert LazyHTML.attribute(svg, "aria-label") == ["ixway"]

    mark = render_component(&Logo.brand_mark/1, %{}) |> LazyHTML.from_fragment()

    assert [_] =
             mark
             |> LazyHTML.query("span.ix-brand-mark[aria-hidden=true] > svg")
             |> Enum.to_list()
  end

  test "the flowing mark renders the plain mark and hands the hook its reading" do
    doc =
      render_component(&Logo.flowing_mark/1, %{id: "hub", rate: 2, paused: true, x: "4"})
      |> LazyHTML.from_fragment()

    assert [svg] =
             doc
             |> LazyHTML.query(~s(svg#hub.ix-flow-mark[phx-hook=FlowMark][phx-update=ignore]))
             |> Enum.to_list()

    assert LazyHTML.attribute(svg, "data-rate") == ["2.0"]
    assert LazyHTML.attribute(svg, "data-paused") == ["true"]
    assert LazyHTML.attribute(svg, "aria-label") == ["ixway"]
    assert LazyHTML.attribute(svg, "x") == ["4"]
    # One path and no packets: the hook adds those, so without it this is the mark.
    assert [path] = svg |> LazyHTML.query("path") |> Enum.to_list()
    {_view_box, d} = Logo.sources()["ixway-mark-current.svg"]
    assert LazyHTML.attribute(path, "d") == [d]

    idle =
      render_component(&Logo.flowing_mark/1, %{id: "idle", rate: -1}) |> LazyHTML.from_fragment()

    assert idle |> LazyHTML.query("svg") |> LazyHTML.attribute("data-rate") == ["0.0"]
  end

  test "every brand file the pages link to is served", %{conn: conn} do
    for {path, type} <- [
          {~p"/favicon.ico", "image/vnd.microsoft.icon"},
          {~p"/images/icons/favicon.svg", "image/svg+xml"},
          {~p"/images/icons/apple-touch-icon.png", "image/png"},
          {~p"/manifest.json", "application/json"},
          {"/images/icons/icon-192.png", "image/png"},
          {"/images/icons/icon-512.png", "image/png"},
          {"/images/icons/icon-maskable-512.png", "image/png"},
          {"/fonts/Outfit-Variable-latin.woff2", "font/woff2"}
        ] do
      resp = get(conn, path)
      assert resp.status == 200, "#{path} answered #{resp.status}"
      assert [content_type | _] = get_resp_header(resp, "content-type")
      assert content_type =~ type, "#{path} served as #{content_type}"
    end
  end

  test "the manifest's icons are files that exist" do
    manifest = File.read!("priv/static/manifest.json") |> Jason.decode!()

    for %{"src" => "/" <> rel} <- manifest["icons"] do
      assert File.exists?(Path.join("priv/static", rel)), "manifest names missing #{rel}"
    end
  end

  test "a signed-out page links the icons and shows the stacked lockup", %{conn: conn} do
    doc = conn |> get(~p"/users/log-in") |> html_response(200) |> LazyHTML.from_document()

    for selector <- [
          ~s(link[rel=icon][href="/favicon.ico"]),
          ~s(link[rel=icon][type="image/svg+xml"]),
          ~s(link[rel=apple-touch-icon]),
          ~s(link[rel=manifest][href="/manifest.json"]),
          ~s(#auth-brand svg.ix-lockup-stacked[aria-label=ixway])
        ] do
      assert doc |> LazyHTML.query(selector) |> Enum.count() == 1, "missing #{selector}"
    end
  end

  test "the error page leads home through the stacked lockup" do
    doc =
      IxwayWeb.ErrorHTML
      |> Phoenix.Template.render_to_string("404", "html", [])
      |> LazyHTML.from_document()

    assert [_] =
             doc
             |> LazyHTML.query(~s(a[href="/"] > svg.ix-lockup-stacked[aria-label=ixway]))
             |> Enum.to_list()
  end
end
