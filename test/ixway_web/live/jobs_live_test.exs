defmodule IxwayWeb.JobsLiveTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  import Ixway.BatchesFixtures
  alias Ixway.Accounts.Scope
  alias Ixway.Batches.{Batch, Cipher, Item, Queue}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo

  setup do
    Settings.put("routing.batches_enabled", true)
    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    project = project_fixture("Jobs project")
    member = user_fixture(%{role: "member", self_content: true})
    grant = grant_fixture(member, project, "member")
    pair = personal_key_fixture(member, project)
    %{member: member, project: project, pair: pair, grant: grant}
  end

  test "a member manages their own job and sees its retained result after completion", ctx do
    batch = batch_fixture(ctx.pair, "Nightly report")
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.member), ~p"/me/jobs?batch=#{batch.id}")
    render_async(view)
    assert has_element?(view, "h1", "Jobs")
    assert has_element?(view, "#queue-action-scope", "This submission · 1 request")
    refute render(view) =~ "PRIVATE-QUEUE-PROMPT"
    view |> element("#queue-pause-batch") |> render_click()
    render_async(view)
    assert Repo.get!(Batch, batch.id).paused_at
    view |> element("#queue-run-now") |> render_click()
    render_async(view)
    refute is_nil(Repo.get!(Batch, batch.id).dispatch_now_at)
    item = Repo.get_by!(Item, batch_id: batch.id)

    Repo.update!(
      Ecto.Changeset.change(item,
        state: "completed",
        result: Cipher.seal(%{"body" => "result"}, item.id <> ":result")
      )
    )

    {key, _} = ctx.pair
    Queue.changed(key.id)
    wait_for_board(view, "#queue-recent", "Nightly report")
    render_async(view)
    assert has_element?(view, "#queue-recent", "Nightly report")
    assert has_element?(view, "#queue-inspector a", "View result")
    assert has_element?(view, "#queue-cancel-batch[disabled]")
  end

  test "a collection opens a group inspector and requires explicit submission selection", ctx do
    extra = %{"queue" => %{"min_items" => 8, "max_wait_seconds" => 300}}
    a = batch_fixture(ctx.pair, "Report A", extra)
    b = batch_fixture(ctx.pair, "Report B", extra)
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.member), ~p"/me/jobs")
    render_async(view)
    view |> form("#queue-filters", filter: %{q: "Report", lane: [""]}) |> render_change()
    render_async(view)
    view |> element("#queue-collecting a") |> render_click()
    render_async(view)
    assert has_element?(view, "#queue-filters input[value=Report]")
    assert has_element?(view, "#queue-group-inspector", "2 requests across 2 submissions")
    refute has_element?(view, "#queue-pause-batch")
    assert has_element?(view, "#queue-group-inspector a[href*='batch=#{a.id}']")
    assert has_element?(view, "#queue-group-inspector a[href*='batch=#{b.id}']")
    view |> element("#queue-group-inspector a[href*='batch=#{b.id}']") |> render_click()
    render_async(view)
    assert has_element?(view, "#queue-pause-batch[phx-value-id='#{b.id}']", "Pause pending (1)")
    view |> element("#queue-pause-batch") |> render_click()
    render_async(view)
    assert Repo.get!(Batch, b.id).paused_at
    refute Repo.get!(Batch, a.id).paused_at
  end

  test "a mounted personal board receives new submissions only in its custody", ctx do
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.member), ~p"/me/jobs")
    render_async(view)
    refute has_element?(view, "#queue-freeze")
    refute has_element?(view, "#queue-refresh")

    other = user_fixture(%{role: "member"})
    grant_fixture(other, ctx.project, "member")
    batch_fixture(personal_key_fixture(other, ctx.project), "Other person's work")
    batch_fixture(ctx.pair, "New personal work")
    wait_for_board(view, "#inference-queue", "New personal work")
    refute render(view) =~ "Other person's work"
  end

  # The fallback poll takes five seconds. This deadline exercises the queue signal.
  defp wait_for_board(view, selector, text) do
    assert Enum.any?(1..45, fn _ ->
             if has_element?(view, selector, text) do
               true
             else
               Process.sleep(25)
               false
             end
           end)
  end

  test "security inspection explains permission rather than offering ineffective authentication",
       ctx do
    batch = batch_fixture(ctx.pair, "Security review")
    security = user_fixture(%{role: "security_admin", people_read: true, content_read: false})
    {:ok, view, _} = live(log_in_user(ctx.conn, security), ~p"/gateway/queue?batch=#{batch.id}")
    render_async(view)
    assert has_element?(view, "#queue-permission-required")
    assert has_element?(view, "#queue-run-now[disabled]")
    refute has_element?(view, "#queue-operator-required")
    refute has_element?(view, "a[href='/configure/routing?tab=policy']")
    assert has_element?(view, "a[href='/configure/access?tab=audit']")
    render_click(view, "run_now", %{"id" => batch.id})
    refute Repo.get!(Batch, batch.id).dispatch_now_at
  end

  test "native cancellation is explicit on the card and persistent inspector", ctx do
    batch = batch_fixture(ctx.pair, "Provider work")

    Repo.update_all(from(b in Batch, where: b.id == ^batch.id),
      set: [
        execution: %{"mode" => "native", "state" => "processing", "backend" => "synthetic"},
        cancelled_at: DateTime.utc_now(:second)
      ]
    )

    Repo.update_all(from(i in Item, where: i.batch_id == ^batch.id), set: [state: "running"])
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.member), ~p"/me/jobs?batch=#{batch.id}")
    render_async(view)
    assert has_element?(view, "#queue-attention", "Cancellation requested")
    assert has_element?(view, "#queue-cancellation", "provider reconciliation continues")
    assert has_element?(view, "#queue-cancel-batch[disabled]")
  end

  test "filters and exact lookup retain custody; a revoked grant closes held data", ctx do
    mine = batch_fixture(ctx.pair, "Match this")
    other = user_fixture(%{role: "member"})
    grant_fixture(other, ctx.project, "member")
    theirs = batch_fixture(personal_key_fixture(other, ctx.project), "Match other")
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.member), ~p"/me/jobs")
    render_async(view)

    view
    |> form("#queue-filters", filter: %{q: "Match", lane: ["ready", "running"]})
    |> render_change()

    render_async(view)
    assert has_element?(view, "#queue-ready", "Match this")
    refute render(view) =~ "Match other"
    view |> form("#queue-lookup", lookup: %{id: theirs.id}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#queue-selection-gone")
    view |> form("#queue-lookup", lookup: %{id: mine.id}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#queue-inspector", "Match this")
    Repo.delete!(ctx.grant)
    send(view.pid, :refresh_queue)
    assert_redirect(view, "/me")
  end

  test "finance gets aggregate progress and project leads get scoped job inspection", ctx do
    batch_fixture(ctx.pair, "Hidden-financial-job-name")
    finance = user_fixture(%{role: "finance", people_read: false})
    {:ok, view, _} = live(log_in_user(ctx.conn, finance), ~p"/workload")
    render_async(view)
    assert has_element?(view, "#workload-projects", "Jobs project")
    assert has_element?(view, "#workload-projects", "Aggregate access")
    refute render(view) =~ "Hidden-financial-job-name"
    refute has_element?(view, "#page-tab-insights")
    refute has_element?(view, "#page-tab-outputs")
    refute has_element?(view, "a[href^='/workload/jobs?project=']")
    admin = user_fixture(%{role: "project_admin"})
    grant_fixture(admin, ctx.project, "project_admin", %{people_read: true})
    {:ok, projects, _} = live(log_in_user(ctx.conn, admin), ~p"/workload")
    render_async(projects)
    assert has_element?(projects, "a[href='/workload/jobs?project=#{ctx.project.id}']")

    {:ok, jobs, _} =
      live(log_in_user(ctx.conn, admin), ~p"/workload/jobs?project=#{ctx.project.id}")

    render_async(jobs)
    assert has_element?(jobs, "#queue-ready", "Hidden-financial-job-name")
    refute IxwayWeb.AccessPolicy.allowed?(IxwayWeb.QueueLive, Scope.for_user(admin))
  end
end
