defmodule IxwayWeb.OverviewReaderLinksTest do
  @moduledoc """
  The Organization overview offers only links whose page opens for the
  reader (`IxwayWeb.Drill`'s `reader`). A unit-scoped leader opens the
  overview pinned to their units, but the request ledger refuses them, so
  the per-model spend rows and the hourly volume bars do not lead there.

  Sync for the same reason as `IxwayWeb.OverviewLiveTest`: the page renders
  `Ixway.Observe.Overview`, a named singleton that outlives the sandbox.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Observe, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Observe.{Overview, Rollups}
  alias Ixway.WorkforceCorpus

  setup do
    on_exit(&Observe.sync/0)
    corpus = WorkforceCorpus.seed()
    # The model split and the hourly bars read the rollups the corpus skipped.
    :ok = Rollups.rebuild()
    :ok = Overview.reconcile()
    owner = user_fixture(%{role: "owner"})
    %{corpus: corpus, owner: owner}
  end

  defp unit_leader(ctx, unit) do
    user =
      user_fixture(%{
        role: "leader",
        people_read: true,
        content_read: false,
        export_aggregate: true,
        export_content: false
      })

    user = Repo.update!(Ecto.Changeset.change(user, unit_scoped: true))
    {:ok, _} = Access.put_unit_grant(Scope.for_user(ctx.owner), user.id, unit.id)
    user
  end

  # The browser's `phx-mounted` push for the share panel, then its read.
  defp open(ctx, user) do
    {:ok, view, _html} = live(log_in_user(ctx.conn, user), ~p"/organization?window=week")
    render_hook(view, "refresh", %{"section" => "share"})
    render_async(view)
    view
  end

  defp hours(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.to_list()
  end

  test "a unit-scoped leader is offered no link to the request ledger", ctx do
    view = open(ctx, unit_leader(ctx, ctx.corpus.engineering))

    assert has_element?(view, "#overview-share-model[aria-pressed=true]")
    assert has_element?(view, "#overview-share-rows", "wf-model")
    refute has_element?(view, "#overview-share-rows a[href^='/requests']")
    refute has_element?(view, "#overview-share-viz a[href^='/requests']")

    assert [_ | _] = hours(view, "#overview-histogram a.ix-chart-mark[role=group]")
    assert hours(view, "#overview-histogram a[href]") == []
    refute has_element?(view, "a[href^='/requests']")
  end

  test "an owner's model rows and hourly bars open the request ledger", ctx do
    view = open(ctx, ctx.owner)

    assert has_element?(view, "#overview-share-rows a[href^='/requests'][href*='model=']")
    assert [_ | _] = hours(view, "#overview-histogram a[href^='/requests']")
  end
end
