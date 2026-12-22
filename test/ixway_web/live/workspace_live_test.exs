defmodule IxwayWeb.WorkspaceLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{AccessGrant, UserToken}
  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Keys}
  alias Ixway.Repo

  setup %{conn: conn} do
    alpha = project!("alpha", "Alpha team")
    beta = project!("beta", "Beta team")
    hidden = project!("hidden", "Other team's private project")
    member = user_fixture(%{role: "member", people_read: false, content_read: false})

    for project <- [alpha, beta], do: grant!(member, project, "member")

    %{conn: log_in_user(conn, member), member: member, alpha: alpha, beta: beta, hidden: hidden}
  end

  test "workspace uses the shared dashboard and labeled scoped project forms", ctx do
    {:ok, view, html} = live(ctx.conn, ~p"/workspace")

    assert page_title(view) == "Workspace · ixway"
    assert has_element?(view, "#workspace.max-w-6xl")
    assert has_element?(view, "#workspace-project-panel.rounded-box")
    assert has_element?(view, "#workspace-overview[class*='sm:grid-cols-3']")
    assert has_element?(view, "#workspace-activity", "Spend by model")
    assert has_element?(view, "#workspace-credentials", "Keys & connections")
    assert has_element?(view, "label[for='workspace-project-id']", "Selected project")
    assert has_element?(view, "label[for='workspace-key-name']", "Key name")
    assert has_element?(view, "label[for='workspace-harness-api']", "Tool")

    assert has_element?(
             view,
             "#workspace-project-id option[value='#{ctx.alpha.id}']",
             ctx.alpha.name
           )

    assert has_element?(
             view,
             "#workspace-project-id option[value='#{ctx.beta.id}']",
             ctx.beta.name
           )

    refute html =~ ctx.hidden.name
    refute has_element?(view, "#workspace-project-settings")
    refute has_element?(view, "#workspace-project-setup")
    refute html =~ "custody_kind"
    refute html =~ "access_version"
    refute html =~ "cross-project"
  end

  test "personal key creation refreshes inventory and has a copy and dismiss flow", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/workspace")
    name = "workspace-key-#{System.unique_integer([:positive])}"

    view |> form("#workspace-key", name: name) |> render_submit()

    key = Repo.get_by!(Key, name: name)
    assert key.project_id == ctx.alpha.id
    assert key.owner_user_id == ctx.member.id
    assert key.custody_kind == "personal"
    assert has_element?(view, "#workspace-issued-key", "Copy this key now")
    assert has_element?(view, "#workspace-key-token-copy[aria-label='Copy inference key']")
    assert has_element?(view, "#workspace-key-token-value", "ixk_")
    assert has_element?(view, "#workspace-keys", name)
    assert has_element?(view, "#workspace-issued-key[phx-hook=CredentialReceipt][role=region]")
    refute has_element?(view, "#workspace-key")
    refute has_element?(view, "#workspace-harness")

    view |> element("#workspace-dismiss-key") |> render_click()
    assert has_element?(view, "#workspace-key-name[value='']")
    refute has_element?(view, "#workspace-issued-key")
    assert has_element?(view, "#workspace-keys", name)

    {:ok, reloaded, _html} = live(ctx.conn, ~p"/workspace")
    refute has_element?(reloaded, "#workspace-key-token-value")
    assert has_element?(reloaded, "#workspace-keys", name)

    reloaded
    |> element("#workspace-keys button[aria-label='Revoke #{key.name}'][data-confirm]")
    |> render_click()

    assert Repo.get!(Key, key.id).status == "revoked"

    assert Enum.any?(IxwayWeb.GridHelpers.page_rows(reloaded, "workspace-keys"), fn row ->
             row["name"] == name and row["status"] == "Revoked"
           end)
  end

  test "a tool bundle is copy ready, scoped, and withdrawn when switching projects", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/workspace")
    name = "workspace-tool-#{System.unique_integer([:positive])}"

    view
    |> form("#workspace-harness", harness: %{name: name, dialect: "responses"})
    |> render_submit()

    key = Repo.get_by!(Key, name: name <> "-model")
    assert key.project_id == ctx.alpha.id
    assert key.owner_user_id == ctx.member.id
    assert has_element?(view, "#workspace-bundle[phx-hook=CredentialReceipt]", "shown once")
    refute has_element?(view, "#workspace-harness")

    assert has_element?(
             view,
             "#workspace-bundle-model-token-copy[aria-label='Copy inference key']"
           )

    assert has_element?(
             view,
             "#workspace-bundle-telemetry-token-copy[aria-label='Copy telemetry credential']"
           )

    assert has_element?(view, "#workspace-tool-configuration-value", "IXWAY_API_KEY")
    assert has_element?(view, "#workspace-telemetry-configuration-value", "IXWAY_TELEMETRY_KEY")
    assert has_element?(view, "#workspace-keys", name <> "-model")
    refute has_element?(view, "#workspace-issued-key")

    view |> form("#workspace-project", project_id: ctx.beta.id) |> render_change()
    refute has_element?(view, "#workspace-bundle")
    refute has_element?(view, "#workspace-keys", name <> "-model")
    assert has_element?(view, "#workspace-project-id option[value='#{ctx.beta.id}'][selected]")

    render_submit(view, "issue_key", %{"name" => name <> "-beta", "project_id" => ctx.hidden.id})
    assert Repo.get_by!(Key, name: name <> "-beta").project_id == ctx.beta.id
    assert has_element?(view, "#workspace-issued-key")
  end

  test "a Claude Code bundle shows its settings.json telemetry block and where it goes", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/workspace")
    name = "workspace-claude-#{System.unique_integer([:positive])}"

    view
    |> form("#workspace-harness", harness: %{name: name, dialect: "anthropic"})
    |> render_submit()

    assert has_element?(
             view,
             "#workspace-bundle",
             "Claude Code telemetry (~/.claude/settings.json)"
           )

    assert has_element?(
             view,
             "#workspace-telemetry-configuration-note",
             "Merge this into the env object of ~/.claude/settings.json."
           )

    assert has_element?(
             view,
             "#workspace-telemetry-configuration-value",
             ~s("CLAUDE_CODE_ENABLE_TELEMETRY": "1")
           )

    refute has_element?(view, "#workspace-telemetry-configuration-value", "IXWAY_TELEMETRY_KEY")
  end

  test "retained one-time receipts block queued key and connection creation until dismissed",
       ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/workspace")
    name = "retained-#{System.unique_integer([:positive])}"

    view
    |> form("#workspace-harness", harness: %{name: name, dialect: "responses"})
    |> render_submit()

    original = element(view, "#workspace-bundle-model-token-value") |> render()
    before = Repo.aggregate(Key, :count)

    render_submit(view, "issue_key", %{"name" => name <> "-extra"})

    render_submit(view, "harness", %{
      "harness" => %{"name" => name <> "-extra", "dialect" => "responses"}
    })

    assert Repo.aggregate(Key, :count) == before
    assert element(view, "#workspace-bundle-model-token-value") |> render() == original
    refute has_element?(view, "#workspace-issued-key")

    view |> element("#workspace-dismiss-bundle") |> render_click()
    view |> form("#workspace-key", name: name <> "-extra") |> render_submit()

    # Self-serve keys and connections carry the person's own traffic, so they
    # take the ordinary capture default rather than opting out of it.
    assert Repo.get_by!(Key, name: name <> "-extra").raw_capture
    assert Repo.get_by!(Key, name: name <> "-model").raw_capture
    assert has_element?(view, "#workspace-issued-key")
    refute has_element?(view, "#workspace-bundle")
  end

  test "dashboard Owners have a contextual gateway-login connection path without exposing it to Members",
       ctx do
    {:ok, member_view, _} = live(ctx.conn, ~p"/workspace")
    refute has_element?(member_view, "#workspace-connect-harness")

    owner = user_fixture(%{role: "owner"})
    {:ok, owner_view, _} = live(log_in_user(ctx.conn, owner), ~p"/workspace")

    assert has_element?(
             owner_view,
             "#workspace-connect-harness[href='/me/keys/connect']",
             "gateway-held"
           )
  end

  test "failed key and connection submissions retain the entries and an actionable error", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/workspace")
    name = "duplicate-#{System.unique_integer([:positive])}"
    {:ok, _key, _token} = Keys.create_key(%{name: name, project_id: ctx.alpha.id})

    view |> form("#workspace-key", name: name) |> render_submit()
    assert has_element?(view, "#workspace-key-name[value='#{name}']")
    assert has_element?(view, "#workspace-error[role='alert']", "Could not create this key")
    refute has_element?(view, "#workspace-issued-key")

    render_submit(view, "harness", %{
      "harness" => %{"name" => "my retained name", "dialect" => "invalid"}
    })

    assert has_element?(view, "#workspace-harness-name[value='my retained name']")
    assert has_element?(view, "#workspace-error", "Could not connect this tool")
    refute has_element?(view, "#workspace-bundle")
  end

  test "stale authentication retains discoverable connections without exposing withheld inventory or writes",
       ctx do
    ctx = %{ctx | conn: log_in_user(ctx.conn, set_password(ctx.member))}
    {:ok, _key, _token} = Keys.create_key(%{name: "withheld-key", project_id: ctx.alpha.id})
    token = get_session(ctx.conn, :user_token)

    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )

    {:ok, view, html} = live(ctx.conn, ~p"/workspace")
    assert has_element?(view, "#workspace-credentials")

    assert has_element?(
             view,
             "#workspace-credential-reauthenticate a[href='/users/log-in?return_to=%2Fworkspace']",
             "Sign in again"
           )

    assert has_element?(view, "#workspace-key button[disabled]")
    assert has_element?(view, "#workspace-harness button[disabled]")
    refute has_element?(view, "#workspace-keys")
    refute html =~ "withheld-key"
    refute html =~ "No keys yet"
    before_count = Repo.aggregate(Key, :count)

    render_submit(view, "issue_key", %{"name" => "stale-forged-key"})

    render_submit(view, "harness", %{
      "harness" => %{"name" => "stale-forged-tool", "dialect" => "responses"}
    })

    assert Repo.aggregate(Key, :count) == before_count
    assert Process.alive?(view.pid)
    refute has_element?(view, "#workspace-issued-key")
    refute has_element?(view, "#workspace-bundle")
  end

  test "read-only analysts and unassigned members see clear scoped states", ctx do
    analyst = user_fixture(%{role: "analyst", people_read: false, content_read: false})
    grant!(analyst, ctx.alpha, "analyst")
    {:ok, reader, _html} = live(log_in_user(build_conn(), analyst), ~p"/workspace")
    assert has_element?(reader, "#workspace-activity")
    refute has_element?(reader, "#workspace-credentials")
    refute has_element?(reader, "#workspace-project-id option[value='#{ctx.beta.id}']")

    member = user_fixture(%{role: "member", people_read: false, content_read: false})
    {:ok, empty, _html} = live(log_in_user(build_conn(), member), ~p"/workspace")
    assert has_element?(empty, "#workspace-empty", "No projects yet")
    assert has_element?(empty, "#workspace-empty", "Ask your organization owner")
    refute has_element?(empty, "#workspace-project")
    refute has_element?(empty, "#workspace-key")
  end

  test "malformed forged form payloads are refused without a write or losing the workspace",
       ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/workspace")
    keys = Repo.aggregate(Key, :count)
    projects = Repo.aggregate(Project, :count)

    for {event, params} <- [
          {"project", %{"unexpected" => "missing selection"}},
          {"issue_key", %{"name" => %{"nested" => "name"}}},
          {"revoke_key", %{"name" => ["not", "a", "name"]}},
          {"harness", %{"harness" => "not a form"}},
          {"harness", %{"harness" => %{"name" => [], "dialect" => "responses"}}}
        ] do
      render_submit(view, event, params)
      assert has_element?(view, "#workspace-error[role='alert']", "Reload and try again")
      assert Process.alive?(view.pid)
    end

    assert Repo.aggregate(Key, :count) == keys
    assert Repo.aggregate(Project, :count) == projects
    assert Repo.get!(Project, ctx.alpha.id).status == "active"
    assert has_element?(view, "#workspace-project-id option[value='#{ctx.alpha.id}'][selected]")
  end

  defp project!(slug, name) do
    {:ok, project} =
      Execution.create_project(%{
        name: name,
        slug: "workspace-#{slug}-#{System.unique_integer([:positive])}"
      })

    project
  end

  defp grant!(user, project, role),
    do: Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: role})
end
