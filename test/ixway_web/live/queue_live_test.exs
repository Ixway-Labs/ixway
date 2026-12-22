defmodule IxwayWeb.QueueLiveTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  alias Ixway.Batches
  alias Ixway.Batches.{Batch, Item}
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    Settings.put("routing.batches_enabled", true)
    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    {:ok, key, token} = Keys.create_key(%{name: "local-team"})

    {:ok, batch} =
      Batches.submit(key, token, %{
        "idempotency_key" => "ui-queue",
        "queue" => %{"min_items" => 4, "max_wait_seconds" => 30},
        "requests" => [
          %{
            "custom_id" => "summary-1",
            "path" => "/v1/messages",
            "body" => %{
              "model" => "local-model",
              "max_tokens" => 20,
              "messages" => [%{"role" => "user", "content" => "PRIVATE-PROMPT"}]
            }
          }
        ]
      })

    %{batch: batch}
  end

  test "board exposes collection and operator controls against real persisted state", %{
    conn: conn,
    batch: batch
  } do
    {:ok, view, _} = live(conn, ~p"/gateway/queue?batch=#{batch.id}")
    render_async(view)
    assert has_element?(view, "h1", "Jobs")
    assert has_element?(view, "[data-page-ask-context]")
    assert has_element?(view, "#queue-collecting", "1 / 4 target")
    assert has_element?(view, "#queue-collecting a[href$='#queue-submission']")
    assert has_element?(view, "#queue-inspector", "summary-1")
    refute render(view) =~ "PRIVATE-PROMPT"
    view |> element("#queue-pause-batch") |> render_click()
    render_async(view)
    assert Repo.get!(Batch, batch.id).paused_at != nil
    assert has_element?(view, "#queue-paused", "local-team")
    view |> element("#queue-run-now") |> render_click()
    render_async(view)
    assert has_element?(view, "#queue-ready", "summary-1")
    assert Repo.get!(Batch, batch.id).dispatch_now_at != nil
    view |> element("#queue-cancel-batch") |> render_click()
    render_async(view)
    assert Repo.get_by!(Item, batch_id: batch.id).state == "cancelled"
    assert has_element?(view, "#queue-inspector", "Cancelled")
    assert has_element?(view, "#queue-recent", "summary-1")
    assert has_element?(view, "#inference-queue", "No matching active work")
  end

  test "paused admission is already visible in the first render and survives hydration", %{
    conn: conn
  } do
    Settings.put("routing.batches_enabled", false)
    conn = get(conn, ~p"/gateway/queue")
    html = html_response(conn, 200)

    assert html |> LazyHTML.from_document() |> LazyHTML.query("#queue-disabled") |> Enum.count() ==
             1

    assert html =~ "Batch admission and new claims are paused."
    {:ok, view, _} = live(conn)
    render_async(view)
    assert has_element?(view, "#queue-disabled", "Known provider work continues reconciling.")
  end

  test "freeze stops sampling and resuming reloads current metadata", %{conn: conn, batch: batch} do
    {:ok, view, _} = live(conn, ~p"/gateway/queue")
    render_async(view)
    view |> element("#queue-freeze") |> render_click()
    assert has_element?(view, "#inference-queue[data-frozen=true]")

    Repo.get!(Batch, batch.id)
    |> Ecto.Changeset.change(paused_at: DateTime.utc_now())
    |> Repo.update!()

    send(view.pid, :refresh_queue)
    assert has_element?(view, "#queue-collecting", "summary-1")
    view |> element("#queue-freeze") |> render_click()
    render_async(view)
    assert has_element?(view, "#queue-paused", "summary-1")
  end

  test "anonymous and member accounts cannot mount deployment queue metadata", %{conn: conn} do
    assert get(build_conn(), ~p"/gateway/queue") |> redirected_to() =~ "/users/log-in"
    member = Ixway.AccountsFixtures.user_fixture(%{role: "member"})

    assert {:error, {:redirect, %{to: "/me"}}} =
             live(log_in_user(conn, member), ~p"/gateway/queue")
  end

  test "a lapsed operator may inspect but cannot release waiting work", %{
    conn: conn,
    batch: batch
  } do
    token = get_session(conn, :user_token)

    Repo.update_all(from(t in Ixway.Accounts.UserToken, where: t.token == ^token),
      set: [mfa_verified_at: DateTime.add(DateTime.utc_now(:second), -7201)]
    )

    {:ok, view, _} = live(conn, ~p"/gateway/queue?batch=#{batch.id}")
    render_async(view)
    assert has_element?(view, "#queue-run-now[disabled]")
    assert has_element?(view, "#queue-operator-required")
    render_click(view, "run_now", %{"id" => batch.id})
    assert Repo.get!(Batch, batch.id).dispatch_now_at == nil
  end

  test "failed refresh preserves a labelled stale snapshot" do
    snapshot = %{at: DateTime.utc_now(), item_count: 1}

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, snapshot: snapshot, loading: true, stale: false}
    }

    assert {:noreply, cancelled} =
             IxwayWeb.QueueLive.handle_async(:queue, {:exit, {:shutdown, :cancel}}, socket)

    refute cancelled.assigns.stale

    assert {:noreply, socket} = IxwayWeb.QueueLive.handle_async(:queue, {:exit, :timeout}, socket)
    assert socket.assigns.stale
    assert socket.assigns.snapshot == snapshot
    refute socket.assigns.loading
  end

  test "a collection whose deadline passed explains that it is awaiting a worker", %{
    conn: conn,
    batch: batch
  } do
    Repo.get!(Batch, batch.id)
    |> Ecto.Changeset.change(collect_until: DateTime.add(DateTime.utc_now(), -1))
    |> Repo.update!()

    {:ok, view, _} = live(conn, ~p"/gateway/queue")
    render_async(view)
    assert has_element?(view, "#queue-collecting", "Release due · awaiting worker")
  end
end
