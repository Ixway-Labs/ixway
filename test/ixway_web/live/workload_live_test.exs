defmodule IxwayWeb.WorkloadLiveTest do
  @moduledoc """
  The Workload page's window: seven days by default, the Organization presets
  that fit inside the seven retained days, in the URL through the shared codec.
  """
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  import Ixway.BatchesFixtures
  alias Ixway.Batches.{Batch, Item}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo

  setup %{conn: conn} do
    Settings.put("routing.batches_enabled", true)
    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    project = project_fixture("Window project")
    member = user_fixture(%{role: "member"})
    grant_fixture(member, project, "member")
    pair = personal_key_fixture(member, project)
    now = DateTime.utc_now()
    old = batch_fixture(pair, "Three days old")
    recent = batch_fixture(pair, "Recent")

    Repo.update_all(from(b in Batch, where: b.id == ^old.id),
      set: [inserted_at: DateTime.add(now, -3, :day)]
    )

    Repo.update_all(from(i in Item, where: i.batch_id == ^old.id),
      set: [state: "completed", updated_at: DateTime.add(now, -3, :day)]
    )

    Repo.update_all(from(i in Item, where: i.batch_id == ^recent.id),
      set: [state: "completed", updated_at: DateTime.add(now, -1, :hour)]
    )

    finance = user_fixture(%{role: "finance", people_read: false})
    %{conn: log_in_user(conn, finance), project: project}
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp completed?(view, n),
    do: has_element?(view, "#workload-outcomes [aria-label='Completed · #{n}']")

  test "with no window the page reads the retained seven days, as before", ctx do
    view = open(ctx.conn, ~p"/workload")
    assert has_element?(view, "p.page-scope", "7d")
    assert has_element?(view, "p.page-scope", "authorized project")
    assert has_element?(view, "#filter-window-week[checked]")
    assert has_element?(view, "#workload-progress", "7d")
    assert completed?(view, 2)
    assert has_element?(view, "#workload-project-table", ctx.project.name)
  end

  test "a preset writes the window to the URL and narrows the outcome counts", ctx do
    view = open(ctx.conn, ~p"/workload")

    view
    |> element("#workload-filters")
    |> render_change(%{"_target" => ["window"], "window" => "day"})

    assert_patch(view, ~p"/workload?window=day")
    render_async(view)
    assert has_element?(view, "p.page-scope", "24h")
    assert has_element?(view, "#filter-window-day[checked]")
    assert has_element?(view, "#workload-progress", "Retained requests · 24h")
    assert has_element?(view, "#workload-project-table", "Completed · 24h")

    assert completed?(view, 1)
    refute completed?(view, 2)
  end

  test "only the presets the seven retained days can answer are offered", ctx do
    view = open(ctx.conn, ~p"/workload")
    assert has_element?(view, "#filter-window-day")
    assert has_element?(view, "#filter-window-week")
    refute has_element?(view, "#filter-window-month")
  end

  test "an unreadable window, or one past retention, reads the default", ctx do
    for path <- [
          ~p"/workload?window=fortnight",
          ~p"/workload?window=month",
          ~p"/workload?window=all"
        ] do
      view = open(ctx.conn, path)
      assert has_element?(view, "p.page-scope", "7d")
      assert has_element?(view, "#filter-window-week[checked]")
      refute has_element?(view, "#filter-window-month")
      assert completed?(view, 2)
    end
  end
end
