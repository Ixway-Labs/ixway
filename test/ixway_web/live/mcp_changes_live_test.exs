defmodule IxwayWeb.MCPChangesLiveTest do
  @moduledoc """
  Settings › MCP changes (ADR-0281 decision 5): the person's plans, the
  approval page, its assurance and Tier 2 confirmation, one-time reveals and
  the read-only view of another person's applied plan.
  """
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Changes, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.{FakeOperation, Operations, Plan, Plans}
  alias Ixway.MCP.{Context, Grant, Tokens}
  alias Ixway.Observe.Overview
  alias IxwayWeb.Configure.ChangeLog
  alias IxwayWeb.MCPChangesLive

  setup %{conn: conn} = context do
    previous = Application.get_env(:ixway, Operations)
    Application.put_env(:ixway, Operations, modules: [FakeOperation, FakeOperation.Sensitive])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, Operations, previous),
        else: Application.delete_env(:ixway, Operations)
    end)

    user = user_fixture(%{role: "owner"})
    opts = context |> Map.take([:token_method]) |> Enum.into([])
    {token, mcp} = token_context(user)

    %{conn: log_in_user(conn, user, opts), user: user, token: token, mcp: mcp}
  end

  defp token_context(user) do
    {:ok, token, _plaintext} =
      Tokens.create(Scope.for_user(user), %{
        name: "Laptop harness",
        scopes: ["self:read"],
        all_projects: true
      })

    {token,
     %Context{
       scope: Access.scope(%{id: user.id}),
       grant: %Grant{
         token_id: token.id,
         user_id: user.id,
         name: token.name,
         scopes: MapSet.new([:admin_plan]),
         project_ids: :all,
         revision: token.revision,
         expires_at: token.expires_at
       },
       now: DateTime.utc_now(),
       correlation_id: Ecto.UUID.generate(),
       client: %{"name" => "claude-code"}
     }}
  end

  defp unique, do: "fake-#{System.unique_integer([:positive])}"

  defp op(name, extra \\ %{}),
    do: %{"kind" => "fake.write", "args" => Map.merge(%{"name" => name}, extra)}

  defp sensitive(name), do: %{"kind" => "fake.sensitive", "args" => %{"name" => name}}

  defp propose!(mcp, operations, title \\ "Set up payments") do
    {:ok, plan} = Plans.propose(mcp, title, operations)
    plan
  end

  defp drift!(name),
    do:
      Changes.record!(
        %{subject_type: "project", subject_id: name, action: "fake", source: "page"},
        nil
      )

  defp path(plan), do: "/configure/mcp-changes/#{plan.id}"

  test "notifications link only the holder's outstanding reviews in the panel and archive", %{
    conn: conn,
    user: user,
    mcp: mcp
  } do
    :ok = Overview.reconcile()
    other = user_fixture(%{role: "owner"})
    {_token, other_mcp} = token_context(other)
    hidden = propose!(other_mcp, [op(unique())], "Private proposal")
    expired = propose!(mcp, [op(unique())], "Expired proposal")

    Repo.update_all(from(p in Plan, where: p.id == ^expired.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1, :second)]
    )

    {:ok, view, _} = live(conn, "/news")
    assert Tayori.Test.unread(view) == 3
    plan = propose!(mcp, [op(unique())])
    # Synchronize the delivered invalidation and its component update.
    :sys.get_state(view.pid)
    assert Tayori.Test.unread(view) == 4
    view |> element("#product-news-open") |> render_click()
    assert has_element?(view, ~s(#product-news-open[aria-label*="1 MCP change to review"]))

    for selector <- ["#news-reviews", "#archive-reviews"] do
      links = view |> element(selector) |> render()
      assert links =~ path(plan)
      assert links =~ plan.title
      refute links =~ hidden.title
      refute links =~ expired.title
    end

    {:ok, _} = Plans.reject(Access.scope(user), plan.id)
    :sys.get_state(view.pid)
    assert Tayori.Test.unread(view) == 3
    refute has_element?(view, "#news-reviews")
    refute has_element?(view, "#archive-reviews")
    assert has_element?(view, "#news-empty", "You're all caught up!")
  end

  describe "the list" do
    test "an empty list says so and points at MCP tokens", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/mcp-changes")

      assert has_element?(view, "main h1", "MCP Changes")
      assert has_element?(view, "#mcp-plans-empty")
      assert has_element?(view, ~s(#mcp-plans-empty a[href="/me/keys?type=mcp"]))
    end

    test "lists the person's plans, each drilling to its page", %{conn: conn, mcp: mcp} do
      plan = propose!(mcp, [sensitive(unique())], "Add a provider")
      other = user_fixture(%{role: "owner"})
      {_token, other_mcp} = token_context(other)
      hidden = propose!(other_mcp, [op(unique())], "Someone else's plan")

      {:ok, view, _html} = live(conn, "/configure/mcp-changes")

      row = ".masu-row:has(#mcp-plans-table-row-#{plan.id})"
      assert has_element?(view, row, "Add a provider")
      assert has_element?(view, row, "Waiting for you")
      assert has_element?(view, row, "Tier 2 · needs careful approval")
      assert has_element?(view, row, "Laptop harness · claude-code")
      assert has_element?(view, ~s(#{row} a[data-row-link][href="#{path(plan)}"]))
      refute has_element?(view, ".masu-row:has(#mcp-plans-table-row-#{hidden.id})")

      assert has_element?(
               view,
               "#mcp-plans-table [role=columnheader][data-key=created][aria-sort]"
             )
    end

    test "is offered in Configure beside Setup", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/mcp-changes")

      assert has_element?(
               view,
               ~s(#nav-sidebar a[href^="/configure/mcp-changes"].menu-active),
               "MCP Changes"
             )
    end
  end

  describe "approving" do
    test "a Tier 1 plan applies with one Approve and links what it changed", %{
      conn: conn,
      mcp: mcp
    } do
      name = unique()
      plan = propose!(mcp, [op(name)])
      {:ok, view, _html} = live(conn, path(plan))

      assert has_element?(view, "#mcp-plan-status", "Waiting for you")
      assert has_element?(view, "#mcp-plan-tier", "Tier 1 · routine")
      assert_no_page_diff(view)
      assert has_element?(view, "#mcp-plan-expiry")
      assert has_element?(view, "#mcp-plan-op-1", "Fake write")
      assert has_element?(view, "#mcp-plan-op-1", "fake #{name}")
      assert has_element?(view, "#mcp-plan-op-1", "0 changes → 1 changes")
      assert has_element?(view, "#mcp-plan-op-1", "A fake change is recorded.")
      refute has_element?(view, "#mcp-plan-confirm")
      refute has_element?(view, "#mcp-plan-reauthenticate")
      refute has_element?(view, "#mcp-plan-approve[disabled]")

      refute has_element?(view, "#mcp-plan-outcome")

      view |> element("#mcp-plan-approve") |> render_click()

      assert has_element?(view, "#mcp-plan-status", "Applied")
      refute has_element?(view, "#mcp-plan-approve")
      refute has_element?(view, "#mcp-plan-reveals")
      assert %Plan{status: "applied"} = Repo.reload!(plan)
      assert [%{source: "mcp"}] = Changes.for_plan(plan.id)

      # A banner that stays says it happened, takes focus, and says what next.
      assert has_element?(view, "#mcp-plan-outcome", "Applied · your changes are live")
      assert has_element?(view, "#mcp-plan-outcome[phx-hook=CredentialReceipt]")
      assert has_element?(view, "#mcp-plan-decided", "Approved by you")
      assert has_element?(view, "#mcp-plan-next", "Go back to your agent")
      assert has_element?(view, "#mcp-plan-next", "Laptop harness · claude-code")
      assert has_element?(view, "#mcp-plan-next", "get_plan")

      # Each result beside its operation, in a table.
      assert has_element?(view, "#mcp-plan-results-table #mcp-plan-result-1", "Fake write")

      assert has_element?(
               view,
               "#mcp-plan-results-table #mcp-plan-result-1",
               "Recorded a fake change for #{name}."
             )

      # Each change-log row, linked to the page that shows it.
      projects = "/configure/access?tab=projects"
      assert has_element?(view, "#mcp-plan-changes-table [role=gridcell]", "Project")
      assert has_element?(view, "#mcp-plan-changes-table [role=gridcell]", "removed")

      assert has_element?(
               view,
               ~s(#mcp-plan-changes-table a[href="#{projects}"]),
               "Access › Projects"
             )

      assert has_element?(view, ~s(#mcp-plan-pages a[href="#{projects}"]), "Access › Projects")
      assert has_element?(view, "#mcp-plan-operations", "What Was Proposed")

      # A reload keeps the banner, without pulling focus again.
      {:ok, view, _html} = live(conn, path(plan))
      assert has_element?(view, "#mcp-plan-outcome", "Applied · your changes are live")
      refute has_element?(view, "#mcp-plan-outcome[phx-hook]")
      assert has_element?(view, "#mcp-plan-next")
    end

    test "shows each reveal once, and never after Done or a reload", %{conn: conn, mcp: mcp} do
      plan = propose!(mcp, [op(unique(), %{"reveal" => true})])
      {:ok, view, _html} = live(conn, path(plan))

      html = view |> element("#mcp-plan-approve") |> render_click()
      html = if html =~ "ixk_fake_once", do: html, else: render(view)

      assert html =~ "ixk_fake_once"
      assert has_element?(view, "#mcp-plan-reveals [phx-hook=CredentialReceipt]")
      assert has_element?(view, "#mcp-plan-reveal-1")
      # Each value is named on screen, not only for screen readers.
      assert has_element?(view, "#mcp-plan-reveal-1-label", "Fake secret")

      view |> element("#mcp-plan-dismiss-reveals") |> render_click()
      refute render(view) =~ "ixk_fake_once"

      {:ok, _view, html} = live(conn, path(plan))
      refute html =~ "ixk_fake_once"
      refute inspect(Repo.reload!(plan)) =~ "ixk_fake_once"
    end

    test "a plan that creates a project keeps the page and its reveal", %{conn: conn, mcp: mcp} do
      # The applied plan changes the approver's own project set; the page must
      # not send them away, or the key shown once is lost.
      plan = propose!(mcp, [op(unique(), %{"reveal" => true, "create_project" => true})])
      {:ok, view, _html} = live(conn, path(plan))

      view |> element("#mcp-plan-approve") |> render_click()
      send(view.pid, :authorization_refresh)
      html = render(view)

      assert html =~ "ixk_fake_once"
      assert Repo.reload!(plan).status == "applied"
    end

    test "a Tier 2 plan needs the confirmation before Approve enables", %{conn: conn, mcp: mcp} do
      plan = propose!(mcp, [sensitive(unique())])
      {:ok, view, _html} = live(conn, path(plan))

      assert has_element?(view, "#mcp-plan-tier", "Tier 2")
      assert has_element?(view, "#mcp-plan-confirm-box")
      assert has_element?(view, "#mcp-plan-approve[disabled]")

      # Forcing the event without confirming applies nothing.
      render_click(view, "approve")
      assert render(view) =~ "Confirm that you reviewed where this plan sends traffic."
      assert Repo.reload!(plan).status == "proposed"

      view |> element("#mcp-plan-confirm") |> render_change(%{"confirm" => "true"})
      refute has_element?(view, "#mcp-plan-approve[disabled]")

      view |> element("#mcp-plan-approve") |> render_click()
      assert has_element?(view, "#mcp-plan-status", "Applied")
    end

    @tag token_method: "magic_link"
    test "a lapsed sign-in shows the way back instead of applying", %{conn: conn, mcp: mcp} do
      plan = propose!(mcp, [op(unique())])
      {:ok, view, _html} = live(conn, path(plan))

      assert has_element?(view, "#mcp-plan-reauthenticate")
      href = view |> element("#mcp-plan-sign-in") |> render() |> attribute("href")
      assert href =~ "/users/log-in?"
      assert URI.decode_query(URI.parse(href).query)["return_to"] == path(plan)
      assert has_element?(view, "#mcp-plan-approve[disabled]")

      render_click(view, "approve")
      assert render(view) =~ MCPChangesLive.approve_error(:not_assured)
      assert Repo.reload!(plan).status == "proposed"

      # Rejecting needs no fresh sign-in.
      refute has_element?(view, "#mcp-plan-reject[disabled]")
    end

    test "a drifted plan warns, refuses and can be rebuilt", %{conn: conn, mcp: mcp} do
      name = unique()
      plan = propose!(mcp, [op(name)])
      drift!(name)

      {:ok, view, _html} = live(conn, path(plan))
      assert has_element?(view, "#mcp-plan-drift")
      assert has_element?(view, "#mcp-plan-approve[disabled]")

      render_click(view, "approve")
      assert render(view) =~ MCPChangesLive.approve_error(:stale)
      assert %Plan{status: "failed", outcome: %{"reason" => "stale"}} = Repo.reload!(plan)
      assert has_element?(view, "#mcp-plan-status", "Failed · drifted")

      view |> element("#mcp-plan-rebuild") |> render_click()
      new_path = assert_patch(view)
      assert new_path != path(plan)
      assert has_element?(view, "#mcp-plan-status", "Waiting for you")
      assert has_element?(view, "#mcp-plan-op-1", "1 changes → 2 changes")
    end

    test "names the operation that was refused", %{conn: conn, mcp: mcp} do
      plan = propose!(mcp, [op(unique()), op(unique(), %{"fail" => true})])
      {:ok, view, _html} = live(conn, path(plan))

      view |> element("#mcp-plan-approve") |> render_click()

      assert render(view) =~
               MCPChangesLive.approve_error({:failed, 2, "the fake refused the change."})

      assert has_element?(view, "#mcp-plan-outcome", "Operation 2 was refused")
      assert Changes.for_plan(plan.id) == []
      assert has_element?(view, "#mcp-plan-rebuild")
    end

    test "an expired plan and a revoked token say so", %{conn: conn, mcp: mcp, user: user} do
      expired = propose!(mcp, [op(unique())])
      {:ok, view, _html} = live(conn, path(expired))

      Repo.update_all(from(p in Plan, where: p.id == ^expired.id),
        set: [expires_at: DateTime.add(DateTime.utc_now(:second), -60)]
      )

      render_click(view, "approve")
      assert render(view) =~ MCPChangesLive.approve_error(:expired)
      assert has_element?(view, "#mcp-plan-status", "Expired")
      assert has_element?(view, "#mcp-plan-rebuild")

      revoked = propose!(mcp, [op(unique())])
      {:ok, view, _html} = live(conn, path(revoked))
      {:ok, _} = Tokens.revoke(Scope.for_user(user), mcp.grant.token_id)

      render_click(view, "approve")
      assert render(view) =~ MCPChangesLive.approve_error(:token_inactive)
      assert Repo.reload!(revoked).status == "proposed"
    end

    test "every refusal reads as a sentence" do
      for reason <- [
            :not_found,
            :forbidden,
            :not_assured,
            :expired,
            :decided,
            :token_inactive,
            :stale,
            {:failed, 0, "it rolled back."},
            {:failed, 3, "it was refused."}
          ] do
        sentence = MCPChangesLive.approve_error(reason)
        assert sentence =~ ~r/\A[A-Z].*\.\z/, inspect(reason)
      end
    end
  end

  describe "rejecting" do
    test "closes the plan without applying it", %{conn: conn, mcp: mcp} do
      name = unique()
      plan = propose!(mcp, [op(name)])
      {:ok, view, _html} = live(conn, path(plan))

      view |> element("#mcp-plan-reject") |> render_click()

      assert has_element?(view, "#mcp-plan-status", "Rejected")
      assert has_element?(view, "#mcp-plan-outcome", "Nothing was changed.")
      assert has_element?(view, "#mcp-plan-decided", "Rejected by you")
      assert has_element?(view, "#mcp-plan-next", "you rejected this plan")
      refute has_element?(view, "#mcp-plan-results")
      refute has_element?(view, "#mcp-plan-approve")
      assert Changes.for_subject("project", name) == []

      render_click(view, "approve")
      assert render(view) =~ MCPChangesLive.approve_error(:decided)
    end
  end

  describe "another person's plan" do
    test "a proposed plan is not found, even for an owner", %{mcp: mcp} do
      plan = propose!(mcp, [op(unique())])
      conn = log_in_user(build_conn(), user_fixture(%{role: "owner"}))

      {:ok, view, _html} = live(conn, path(plan))
      assert has_element?(view, "#mcp-plan-missing")
      refute has_element?(view, "#mcp-plan-approve")
    end

    test "an applied plan opens read-only for an owner, and not for a member", %{
      conn: conn,
      mcp: mcp,
      user: user
    } do
      plan = propose!(mcp, [op(unique())])
      {:ok, view, _html} = live(conn, path(plan))
      view |> element("#mcp-plan-approve") |> render_click()

      owner = log_in_user(build_conn(), user_fixture(%{role: "owner"}))
      {:ok, view, _html} = live(owner, path(plan))
      assert has_element?(view, "#mcp-plan-read-only")
      assert has_element?(view, "#mcp-plan-changes")
      assert has_element?(view, "#mcp-plan-decided", "Approved by #{user.email}")
      # What next is the holder's to do, not a reader's.
      refute has_element?(view, "#mcp-plan-next")
      refute has_element?(view, "#mcp-plan-approve")
      refute has_element?(view, "#mcp-plan-reject")

      member = log_in_user(build_conn(), user_fixture(%{role: "member"}))
      {:ok, view, _html} = live(member, path(plan))
      assert has_element?(view, "#mcp-plan-missing")
    end

    test "an unknown id is not found", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/mcp-changes/#{Ecto.UUID.generate()}")
      assert has_element?(view, "#mcp-plan-missing")
    end
  end

  describe "where a change is seen" do
    test "each place links to its Configure tab or the person's keys" do
      scope = Scope.for_user(user_fixture(%{role: "owner"}))

      assert %{path: "/configure/pricing#pricing-overrides", label: "Model Pricing › Prices"} =
               ChangeLog.place_link(
                 %{area: "pricing", tab: "prices", anchor: "pricing-overrides"},
                 scope
               )

      assert %{path: "/configure/providers", label: "Providers & Models"} =
               "gateway.topology" |> ChangeLog.setting_place() |> ChangeLog.place_link(scope)

      assert %{path: "/me/keys", label: "Keys & connections"} =
               ChangeLog.place_link(:keys, scope)

      assert ChangeLog.place_link(nil, scope) == nil
    end

    test "a page the viewer cannot open is not linked" do
      scope = Scope.for_user(user_fixture(%{role: "member"}))

      assert ChangeLog.place_link(%{area: "pricing", tab: "prices", anchor: nil}, scope) == nil
    end
  end

  describe "Setup" do
    test "says how many changes wait for approval, and only then", %{conn: conn, mcp: mcp} do
      {:ok, view, _html} = live(conn, "/configure/setup")
      refute has_element?(view, "#setup-mcp-pending")

      propose!(mcp, [op(unique())])
      propose!(mcp, [op(unique())])

      {:ok, view, _html} = live(conn, "/configure/setup")

      assert has_element?(
               view,
               ~s(#setup-mcp-pending[href="/configure/mcp-changes"]),
               "2 MCP changes waiting for approval"
             )
    end
  end

  defp attribute(html, name) do
    html |> LazyHTML.from_fragment() |> LazyHTML.attribute(name) |> List.first()
  end
end
