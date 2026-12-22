defmodule IxwayWeb.EntitySpaceTest do
  @moduledoc """
  ADR-0216: an entity page belongs to no space. It opens in the space of the
  page it was drilled from, with that page's entry lit, and passes the origin
  on to the entities it links. Without an origin it opens under its own index
  when the reader may open that, else under the reader's own list.
  """
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.MyUsageFixtures, as: Fixtures

  setup do
    project = Fixtures.project()
    owner = Fixtures.person(project, role: "owner")
    alice = Fixtures.person(project)
    %{owner: owner, alice: alice}
  end

  defp open(ctx, who, path) do
    {:ok, view, _html} = live(log_in_user(ctx.conn, Map.fetch!(ctx, who).user), path)
    render_async(view)
    view
  end

  # The sidebar entry the page says it is under.
  defp lit(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#nav-sidebar a[aria-current]:not([aria-current=location])")
    |> Enum.map(&(&1 |> LazyHTML.attribute("href") |> List.first()))
    |> Enum.reject(&String.starts_with?(&1, "/configure"))
  end

  defp hrefs(view, prefix) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#main-content a[href^='#{prefix}']")
    |> Enum.map(&(&1 |> LazyHTML.attribute("href") |> List.first()))
  end

  test "a session drilled from Personal opens in Personal", ctx do
    view = open(ctx, :owner, "/sessions/#{ctx.owner.session_id}?via=my_sessions")
    assert has_element?(view, "#space-me[aria-current=location]")
    assert lit(view) == ["/me/sessions"]
  end

  test "a session with no origin opens under the index the reader may open", ctx do
    assert lit(open(ctx, :owner, "/sessions/#{ctx.owner.session_id}")) == ["/sessions"]
    assert lit(open(ctx, :alice, "/sessions/#{ctx.alice.session_id}")) == ["/me/sessions"]
  end

  test "an origin the reader may not open is replaced, never lit", ctx do
    view = open(ctx, :alice, "/sessions/#{ctx.alice.session_id}?via=spend")
    assert lit(view) == ["/me/sessions"]
  end

  test "a request drilled from Personal stays in Personal rather than Gateway", ctx do
    view = open(ctx, :owner, "/requests/#{hd(ctx.owner.ids)}?via=my_requests")
    assert lit(view) == ["/me/requests"]
  end

  test "a session's tabs keep the origin, so a tab never changes space", ctx do
    view = open(ctx, :owner, "/sessions/#{ctx.owner.session_id}?via=my_sessions")

    tabs =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#main-content a[href^='/sessions/#{ctx.owner.session_id}?']")
      |> Enum.map(&(&1 |> LazyHTML.attribute("href") |> List.first()))

    assert Enum.any?(tabs, &String.contains?(&1, "view=replay"))
    assert Enum.all?(tabs, &String.contains?(&1, "via=my_sessions")), inspect(tabs)

    view |> element("a[href*='view=billed']") |> render_click()
    assert lit(view) == ["/me/sessions"]
  end

  test "an entity page passes its origin on to the entities it links", ctx do
    view = open(ctx, :owner, "/sessions/#{ctx.owner.session_id}?via=my_sessions&view=billed")
    links = hrefs(view, "/requests/")

    assert links != []
    assert Enum.all?(links, &String.contains?(&1, "via=my_sessions")), inspect(links)
  end
end
