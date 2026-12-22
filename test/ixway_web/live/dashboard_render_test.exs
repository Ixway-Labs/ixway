defmodule IxwayWeb.DashboardRenderTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias IxwayWeb.{Configure, Router}

  setup :register_and_log_in_owner

  # Entity routes need records visible to the caller. Their populated detail
  # tests use the same assertion after opening the entity.
  routes =
    for route <- Router.__routes__(),
        {_, _, _, %{name: :require_authenticated_user}} <- [route.metadata[:phoenix_live_view]],
        !String.contains?(route.path, [":", "*"]),
        do: route.path

  areas =
    for area <- Configure.areas(),
        tab <- [nil | Enum.map(area.tabs ++ Map.get(area, :details, []), & &1.id)],
        do: Configure.tab_path(area.slug, tab)

  variants = ~w(/applications?scope=mine /spend?class=main)

  for path <- Enum.uniq(routes ++ areas ++ variants) do
    test "#{path} skips an unrelated LiveView change", %{conn: conn} do
      {:ok, view, _html} = live(conn, unquote(path))
      render_async(view, 5_000)

      assert has_element?(
               view,
               "header#top-bar[data-dashboard-landmark]:not([phx-update=ignore])"
             )

      assert has_element?(
               view,
               "nav#nav-sidebar[data-dashboard-landmark]:not([phx-update=ignore])"
             )

      assert_no_page_diff(view)
    end
  end
end
