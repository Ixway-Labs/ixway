defmodule IxwayWeb.PinnedQueriesLiveTest do
  @moduledoc """
  A pinned saved query is a panel on the overview, rendered by its shape;
  one that no longer parses says so rather than crashing the page; nothing
  pinned renders nothing.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ixway.Query.Spec
  alias Ixway.SavedQueries

  setup :register_and_log_in_user

  @tag :regression
  test "the pinned panel reconnects empty without its owner's session", %{conn: conn, user: user} do
    token = get_session(conn, :user_token)

    from(t in Ixway.Accounts.UserToken, where: t.token == ^token)
    |> Ixway.Repo.update_all(set: [expires_at: DateTime.utc_now(:second)])

    for session <- [%{"owner_id" => user.id}, %{"owner_id" => user.id, "user_token" => token}] do
      assert {:ok, pins, _html} =
               live_isolated(conn, IxwayWeb.PinnedQueriesLive, session: session)

      refute has_element?(pins, "#pinned-queries")
    end
  end

  test "renders nothing when nothing is pinned", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/organization")
    refute has_element?(view, "#pinned-queries")
  end

  test "a pinned stat and a stale spec each render as a panel", %{conn: conn, user: user} do
    {:ok, spec} =
      Spec.parse(%{"from" => "projects", "aggregate" => [%{"count" => true}], "shape" => "stat"})

    {:ok, stat} = SavedQueries.save(user.id, "ixq-pinned-stat", spec)
    :ok = SavedQueries.pin(user.id, stat.id, true)

    {:ok, stale} = SavedQueries.save(user.id, "ixq-pinned-stale", spec)
    :ok = SavedQueries.pin(user.id, stale.id, true)
    Ixway.Repo.update_all(Ixway.SavedQueries.SavedQuery, set: [spec: %{"from" => "gone"}])

    Ixway.Repo.update_all(
      from(q in Ixway.SavedQueries.SavedQuery, where: q.id == ^stat.id),
      set: [spec: Spec.to_map(spec)]
    )

    {:ok, view, _html} = live(conn, ~p"/organization")

    assert has_element?(view, "#pinned-queries")
    # Drawn by the dashboard widget: its title, a single row as the
    # shared stat tile, the Chart/Table switch, the window and freshness
    # line, and the link back to the question.
    assert has_element?(view, "#pinned-#{stat.id} .ix-viz-title", "ixq-pinned-stat")
    assert has_element?(view, "#pinned-#{stat.id}-stat .ix-stat-value", "1")
    assert has_element?(view, "#pinned-#{stat.id}-stat .ix-label", "Projects")
    assert has_element?(view, "#pinned-#{stat.id}-viz-show-table")
    assert has_element?(view, "#pinned-#{stat.id}-disclosure", "read")
    assert has_element?(view, "#pinned-#{stat.id}-explore[href^='/explore']")
    assert has_element?(view, "#pinned-#{stale.id}", "no longer parses")

    assert {:error, :not_found} = SavedQueries.pin(Ecto.UUID.generate(), stat.id, false)
  end
end
