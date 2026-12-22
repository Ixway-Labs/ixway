defmodule IxwayWeb.ExploreDrillDeliveryTest do
  use Ixway.QueryCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures, only: [authenticated_fixture: 1]
  import IxwayWeb.ConnCase, only: [log_in_user: 2]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Accounts.{AccessGrant, User}
  alias Ixway.Repo

  @endpoint IxwayWeb.Endpoint

  setup do
    seed_corpus()

    users =
      for role <- ["analyst", "owner"] do
        Repo.insert!(%User{
          email: "explore-drill-#{Ecto.UUID.generate()}@example.com",
          role: role,
          status: "active",
          people_read: role == "owner",
          content_read: role == "owner",
          confirmed_at: DateTime.utc_now(:second)
        })
        |> authenticated_fixture()
      end

    [analyst, owner] = users
    Repo.insert!(%AccessGrant{user_id: analyst.id, project_id: alpha_project(), role: "analyst"})
    ids = Enum.map(users, & &1.id)

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)

      try do
        Repo.delete_all(from g in AccessGrant, where: g.user_id in ^ids)
        Ixway.QueryCase.purge()
        Repo.delete_all(from u in User, where: u.id in ^ids)
      after
        Sandbox.checkin(Repo)
      end
    end)

    %{analyst: analyst, owner: owner}
  end

  test "Analyst model-cost results remain populated without inaccessible dashboard links", ctx do
    {:ok, view, _html} = live(log_in_user(build_conn(), ctx.analyst), "/explore")
    run_model_cost(view)
    assert has_element?(view, "#explore-table-row-0", "opus")
    assert has_element?(view, "#explore-table", "$4.00")
    refute has_element?(view, "#explore-table", "$14.00")
    assert has_element?(view, "#explore-drill-scope-note", "refine this query")
    refute has_element?(view, "#explore-table a")
  end

  test "Owner model-cost results retain their legacy dashboard drill", ctx do
    {:ok, view, _html} = live(log_in_user(build_conn(), ctx.owner), "/explore")
    run_model_cost(view)
    assert has_element?(view, "#explore-table-row-0", "opus")
    assert has_element?(view, "#explore-table", "$14.00")
    assert has_element?(view, "#explore-table a[href^='/requests?']", "opus")
    refute has_element?(view, "#explore-drill-scope-note")
  end

  defp run_model_cost(view) do
    view
    |> form("#explore-text-form", %{
      "text" => "requests since:7d | stats sum(cost_usd) as spend by model | sort -spend"
    })
    |> render_submit()
  end
end
