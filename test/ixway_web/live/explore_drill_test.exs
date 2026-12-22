defmodule IxwayWeb.ExploreDrillTest do
  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.Execution.Project
  alias Ixway.Query.{Filter, Presenter, Spec}
  alias IxwayWeb.ExploreLive

  test "scoped analysts cannot drill into legacy pages even with explicit disclosure" do
    user = user_fixture(%{role: "analyst"})

    Ixway.Repo.insert!(%AccessGrant{
      user_id: user.id,
      project_id: Project.default_id(),
      role: "analyst"
    })

    caller = Scope.for_user(user)
    assert Ixway.Access.allowed?(caller, :aggregate_read, Project.default_id())

    # Each drill asks the page it lands on: none of these admits the analyst.
    [{entity, entity_row}, {grouped, row}] = results()
    drill = ExploreLive.drill_builder(caller)
    assert drill.(entity, entity_row) == nil
    assert drill.(grouped, row) == nil

    html =
      render_component(&IxwayWeb.Charts.table/1,
        id: "scoped-results",
        columns: grouped.columns,
        rows: [row],
        drill: &drill.(grouped, &1)
      )

    document = LazyHTML.from_fragment(html)
    assert Enum.count(LazyHTML.query(document, "#scoped-results-row-0")) == 1
    assert Enum.empty?(LazyHTML.query(document, "#scoped-results a"))

    conn = log_in_user(build_conn(), user)
    assert {:error, {:redirect, %{to: "/me"}}} = live(conn, "/requests")

    {:ok, view, _html} = live(conn, "/explore")
    assert has_element?(view, "#explore-builder")
    refute has_element?(view, "#explore-activation-costs")
    refute has_element?(view, "#explore-people")
  end

  test "global owners retain entity and grouped drills, and a lapsed disclosure keeps only what still opens" do
    user = user_fixture(%{role: "owner"})
    caller = Scope.for_user(user)
    [{entity, row}, {grouped, group_row}] = results()
    drill = ExploreLive.drill_builder(caller)
    assert drill.(entity, row) == "/requests/request-id?via=explore"
    assert drill.(grouped, group_row) =~ "/requests?"

    # Without content the owner is no longer org-wide: a request page is
    # custody-only for them, while Gateway › Requests still admits them.
    Ixway.Repo.update!(Ecto.Changeset.change(user, content_read: false))
    drill = ExploreLive.drill_builder(caller)
    assert drill.(entity, row) == nil
    assert drill.(grouped, group_row) =~ "/requests?"
    assert IxwayWeb.AccessPolicy.allowed?(IxwayWeb.RequestLive.Index, caller)
  end

  test "operators with complete disclosure keep drills and missing callers get none" do
    assert is_function(ExploreLive.drill_builder(Scope.for_user(user_fixture())), 2)
    assert ExploreLive.drill_builder(nil) == nil
  end

  # Each library link asks its own page. Finance reads Composition, which is
  # aggregate, but not People, which names people.
  test "the question library offers a finance reader only the page they may open" do
    finance =
      user_fixture(%{role: "finance", people_read: false, content_read: false})

    {:ok, view, _html} = live(log_in_user(build_conn(), finance), "/explore")

    assert has_element?(view, ~s(#explore-activation-costs[href^="/agents/composition"]))
    refute has_element?(view, "#explore-people")
  end

  test "the question library links authorized readers to bounded activation costs and people" do
    user = user_fixture(%{role: "owner"})
    conn = log_in_user(build_conn(), user)
    {:ok, view, _html} = live(conn, "/explore")

    assert has_element?(
             view,
             ~s(#explore-activation-costs[href="/agents/composition?via=explore&window=week#composition-activations"])
           )

    assert has_element?(view, "#explore-library", "Estimated loading content")
    assert has_element?(view, ~s(#explore-people[href="/workforce?via=explore&window=week"]))

    assert has_element?(
             view,
             "#explore-starter-spend-by-workflow",
             "Recorded request spend by workflow"
           )
  end

  defp results do
    entity = %Presenter.Result{
      result_id: "test",
      columns: [],
      rows: [],
      shape: :table,
      truncated: false,
      elapsed_ms: 0,
      row_count: 0,
      entity: :requests,
      spec: %Spec{from: :requests, filter: Filter.new(:requests), group_by: [], aggregate: []}
    }

    grouped = %Presenter.Result{
      result_id: "test",
      rows: [],
      shape: :table,
      truncated: false,
      elapsed_ms: 0,
      row_count: 0,
      entity: :requests,
      spec: %Spec{from: :requests, group_by: [:model], filter: Filter.new(:requests)},
      columns: [%{kind: :dimension, name: "model", field: :model, type: :string, unit: nil}]
    }

    [{entity, %{"id" => "request-id"}}, {grouped, %{"model" => "example-model"}}]
  end
end
