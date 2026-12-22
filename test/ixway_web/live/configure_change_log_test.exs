defmodule IxwayWeb.ConfigureChangeLogTest do
  @moduledoc """
  ADR-0281 decision 5 on the page: Setup's recent changes, a setting's
  History, a project's and a key's History and the admin API all show the
  configuration change log, and a change an applied MCP plan made reads "via
  MCP plan", linked to the plan.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Ixway.ChangeLogFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.Scope
  alias Ixway.Changes.Change
  alias Ixway.Execution
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{SettingChange, Settings, SettingsCache}
  alias Ixway.Repo

  @admin_token "w2-change-log-admin-token"

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  setup %{conn: conn} do
    SettingsCache.refresh("retention.raw_capture_days")
    on_exit(fn -> SettingsCache.delete("retention.raw_capture_days") end)

    owner = user_fixture(%{role: "owner"})
    %{conn: log_in_user(conn, owner), owner: owner, scope: Scope.for_user(owner)}
  end

  test "Setup lists a plan's project and setting changes as via MCP plan", ctx do
    name = unique("Planned")

    {plan, {:ok, project}} =
      in_plan(ctx.owner, fn ->
        {:ok, _} = Settings.put("retention.raw_capture_days", 21, ctx.owner.id, "browser")
        Execution.create_project(ctx.scope, %{slug: unique("planned"), name: name})
      end)

    change = Repo.get_by!(Change, subject_type: "project", subject_id: project.id)

    setting =
      Repo.one!(
        from c in SettingChange,
          where: c.setting_key == "retention.raw_capture_days" and c.plan_id == ^plan.id
      )

    {:ok, view, _html} = live(ctx.conn, "/configure/setup")

    assert has_element?(view, "#setup-change-#{change.id}", "Project · #{name}")
    assert has_element?(view, "#setup-change-#{change.id}", "created")

    for id <- [change.id, setting.id] do
      assert has_element?(
               view,
               ~s(#setup-change-plan-#{id}[href="/configure/mcp-changes/#{plan.id}"]),
               "via MCP plan"
             )
    end

    # A change a page made carries no plan link.
    {:ok, other} = Execution.create_project(ctx.scope, %{slug: unique("page"), name: "Page"})
    page_change = Repo.get_by!(Change, subject_type: "project", subject_id: other.id)
    {:ok, view, _html} = live(ctx.conn, "/configure/setup")
    assert has_element?(view, "#setup-change-#{page_change.id}")
    refute has_element?(view, "#setup-change-plan-#{page_change.id}")
  end

  test "a setting's History marks the plan's change", ctx do
    {plan, {:ok, _}} =
      in_plan(ctx.owner, fn ->
        Settings.put("retention.raw_capture_days", 19, ctx.owner.id, "browser")
      end)

    {:ok, view, _html} = live(ctx.conn, "/configure/data")

    assert has_element?(
             view,
             ~s(.ix-history-who a[href="/configure/mcp-changes/#{plan.id}"]),
             "via MCP plan"
           )
  end

  test "a project's History lists its changes and links the plan", ctx do
    {plan, {:ok, project}} =
      in_plan(ctx.owner, fn ->
        Execution.create_project(ctx.scope, %{slug: unique("hist"), name: unique("History")})
      end)

    {:ok, _} =
      Execution.update_envelope(ctx.scope, project.id, %{"profile_mode" => "build"}, :current)

    {:ok, view, _html} = live(ctx.conn, "/configure/access?tab=projects")
    view |> element("#project-item-#{project.id} button") |> render_click()

    assert has_element?(view, "#project-history-list", "Project · #{project.name} · created")
    assert has_element?(view, "#project-history-list", "profile mode: pick → build")

    assert has_element?(
             view,
             ~s(#project-history-list a[href="/configure/mcp-changes/#{plan.id}"]),
             "via MCP plan"
           )
  end

  test "a key's History on /me/keys lists its changes", ctx do
    name = unique("history-key")
    {:ok, key, token} = Keys.create_key(ctx.scope, %{name: name})
    {:ok, _} = Keys.update_key(ctx.scope, name, %{rpm_limit: 7}, key.credential_version)

    {:ok, view, _html} = live(ctx.conn, "/me/keys")
    view |> element("#key-edit-#{key.id}") |> render_click()

    html = view |> element("#key-history-list") |> render()
    assert html =~ "Key · #{name} · created"
    assert html =~ "rpm limit: none → 7"
    refute html =~ token
  end

  describe "the admin API" do
    setup do
      original = Application.get_env(:ixway, :admin_api_token)
      Application.put_env(:ixway, :admin_api_token, @admin_token)
      on_exit(fn -> Application.put_env(:ixway, :admin_api_token, original) end)
    end

    test "records its writes as admin_api" do
      slug = unique("api")

      %{"data" => %{"id" => id}} =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> @admin_token)
        |> post(~p"/api/admin/projects", %{slug: slug, name: "API"})
        |> json_response(201)

      assert %Change{source: "admin_api", action: "created", changed_by_id: nil} =
               Repo.get_by!(Change, subject_type: "project", subject_id: id)
    end
  end
end
