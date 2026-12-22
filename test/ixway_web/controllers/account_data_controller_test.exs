defmodule IxwayWeb.AccountDataControllerTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Ixway.AccountsFixtures

  test "a signed-in member can prepare and download only their own account data", %{conn: conn} do
    user = AccountsFixtures.user_fixture(%{role: "member"})
    authed = log_in_user(conn, user)
    {:ok, view, _} = live(authed, ~p"/users/settings")
    view |> element("#prepare-account-export") |> render_click()
    assert has_element?(view, "#download-account-export")

    path =
      view
      |> element("#download-account-export")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("action")
      |> List.first()

    page = get(authed, path, %{"page" => "1", "user_id" => Ecto.UUID.generate()})
    assert get_resp_header(page, "cache-control") == ["private, no-store"]
    assert String.starts_with?(hd(get_resp_header(page, "content-disposition")), "attachment;")
    assert %{"subject_id" => id, "next" => nil, "version" => 1} = json_response(page, 200)
    assert id == user.id
    assert json_response(get(authed, path, %{"page" => ["bad"]}), 404)
    other = log_in_user(conn, AccountsFixtures.user_fixture(%{role: "owner"}))
    assert json_response(get(other, path), 404)
    assert redirected_to(get(conn, path)) =~ "/users/log-in"
  end
end
