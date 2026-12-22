defmodule IxwayWeb.AccessAuditTest do
  @moduledoc """
  Access › Audit log (`IxwayWeb.Configure.AccessAudit`): a readable table,
  a detail dialog per row, and filters that need no typed ids — kept in the
  URL, shown as removable chips, and carried by the export link.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Access
  alias Ixway.Access.{AuditCatalogue, AuditEvents}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, Scope}
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.SettingChange
  alias Ixway.Repo
  alias IxwayWeb.Configure.AccessAudit, as: AuditTab

  doctest AuditCatalogue

  setup :register_and_log_in_owner

  setup %{user: user} do
    owner = Repo.update!(Ecto.Changeset.change(user, export_aggregate: true))
    %{owner: owner, scope: Scope.for_user(owner)}
  end

  defp actor(role \\ "security_admin"), do: user_fixture(%{role: role})

  defp record(scope, action, resource, outcome, metadata \\ %{}) do
    {:ok, row} = Access.audit(scope, action, resource, outcome, metadata)
    row
  end

  defp row?(view, row), do: has_element?(view, "#access-audit-#{row.id}")

  defp change(view, params),
    do: view |> element("#audit-filters") |> render_change(%{"audit" => params})

  defp href(view, selector) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("href")
    |> List.first()
  end

  describe "the table" do
    test "a row reads in words: who, what, on what, and how it ended", %{conn: conn, scope: scope} do
      {:ok, key, _token} = Keys.create_key(%{name: "ci-runner"})
      row = record(scope, :credential_revoke, key.id, :denied)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")

      assert has_element?(view, "#access-audit-#{row.id}", "Revoked a key")
      assert has_element?(view, "#access-audit-#{row.id} .font-mono", "credential_revoke")
      assert has_element?(view, "#access-audit-#{row.id}", "ci-runner")
      assert has_element?(view, "#access-audit-#{row.id}", "Key")
      assert has_element?(view, "#audit-#{row.id}-result.badge-error", "Denied")
      assert has_element?(view, "#access-audit-#{row.id} time[title]")
    end

    test "a system actor is labelled as one", %{conn: conn} do
      row = record(Access.deployment_operator(), :maintenance_request, nil, :allowed)
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")
      assert has_element?(view, "#audit-#{row.id}-actor-name", "Deployment operator")
      assert has_element?(view, "#audit-#{row.id}-actor-type", "System")
    end

    test "rows come back after a visit to another tab", %{conn: conn, scope: scope} do
      row = record(scope, :grant_put, nil, :allowed)
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")
      assert row?(view, row)

      view |> element("#access-tab-accounts") |> render_click()
      refute row?(view, row)
      view |> element("#access-tab-audit") |> render_click()
      assert row?(view, row)
    end
  end

  describe "the detail dialog" do
    test "a row's click opens every field, its metadata and its related changes", %{
      conn: conn,
      scope: scope,
      owner: owner
    } do
      correlation = Ecto.UUID.generate()

      row =
        record(scope, :configuration_save, "configure/gateway", :authorized, %{
          reason: "save reviewed changes",
          correlation_id: correlation
        })

      Repo.insert!(%SettingChange{
        setting_key: "gateway.stream_keepalive_ms",
        old_value: %{"value" => 15_000},
        new_value: %{"value" => 5_000},
        source: "ui",
        correlation_id: correlation,
        changed_by_id: owner.id
      })

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")
      assert has_element?(view, "#audit-#{row.id}-open[data-row-link]")
      refute has_element?(view, "#audit-details-#{row.id}")
      refute has_element?(view, "#audit-entry")

      view |> element("#audit-#{row.id}-open") |> render_click()
      assert_patch(view, "/configure/access?tab=audit&entry=#{row.id}")

      assert has_element?(view, "#audit-entry", "Saved configuration")
      assert has_element?(view, "#audit-entry-fields", correlation)
      assert has_element?(view, "#audit-entry-metadata", "save reviewed changes")
      assert has_element?(view, "#audit-entry-changes", "gateway.stream_keepalive_ms")
      assert has_element?(view, "#audit-entry-cancel", "Close")
      assert has_element?(view, "#audit-entry-changes", "15000")
      assert has_element?(view, "#audit-entry-changes", "5000")
    end

    test "an entry in the URL opens on load, and closing it keeps the filters", %{
      conn: conn,
      scope: scope
    } do
      row = record(scope, :grant_put, nil, :allowed, %{reason: "dialog-reason"})

      {:ok, view, _html} =
        live(conn, ~p"/configure/access?tab=audit&result=allowed&entry=#{row.id}")

      assert has_element?(view, "#audit-entry-metadata", "dialog-reason")
      view |> element("#audit-entry-cancel") |> render_click()
      assert_patch(view, "/configure/access?tab=audit&result=allowed")
      refute has_element?(view, "#audit-entry")
    end
  end

  describe "the row menu" do
    test "Show this actor's activity filters to that actor", %{conn: conn, scope: scope} do
      other = actor()
      mine = record(scope, :grant_put, nil, :allowed)
      theirs = record(Scope.for_user(other), :grant_put, nil, :allowed)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")
      assert row?(view, mine) and row?(view, theirs)

      view |> element("#audit-#{theirs.id}-actor") |> render_click()
      assert_patch(view, "/configure/access?tab=audit&actor_id=#{other.id}")
      assert row?(view, theirs)
      refute row?(view, mine)
      assert has_element?(view, "#audit-chip-actor_id", other.email)
    end

    test "Show activity on this target and Show this correlation filter", %{
      conn: conn,
      scope: scope
    } do
      correlation = Ecto.UUID.generate()
      a = record(scope, :secret_put, "vault-a", :allowed, %{correlation_id: correlation})
      b = record(scope, :secret_put, "vault-b", :allowed)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")
      view |> element("#audit-#{a.id}-target") |> render_click()
      assert row?(view, a)
      refute row?(view, b)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")
      view |> element("#audit-#{a.id}-correlation") |> render_click()
      assert_patch(view, "/configure/access?tab=audit&correlation_id=#{correlation}")
      assert row?(view, a)
      refute row?(view, b)
    end
  end

  describe "filters" do
    setup %{scope: scope} do
      other = actor()
      {:ok, key, _token} = Keys.create_key(%{name: "nightly-batch"})

      rows = %{
        revoke: record(scope, :credential_revoke, key.id, :allowed),
        denied: record(Scope.for_user(other), :secret_put, "vault-x", :denied),
        grant: record(scope, :grant_put, nil, :allowed)
      }

      old =
        Repo.insert!(%AccessAudit{
          actor_type: "human",
          actor_id: scope.user.id,
          action: "secret_delete",
          resource_id: "vault-old",
          resource_type: "secret",
          outcome: "allowed",
          inserted_at: DateTime.add(DateTime.utc_now(:second), -40 * 86_400, :second)
        })

      %{rows: Map.put(rows, :old, old), other: other}
    end

    test "each filter narrows the list", %{conn: conn, rows: rows, other: other} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")
      assert Enum.all?(Map.values(rows), &row?(view, &1))

      change(view, %{"actor_role" => "security_admin"})
      assert_patch(view, "/configure/access?tab=audit&actor_role=security_admin")
      assert row?(view, rows.denied)
      refute row?(view, rows.revoke)
      assert has_element?(view, "#audit-chip-actor_role", "Security administrator")

      change(view, %{"actor_role" => "", "action" => "credential_revoke"})
      assert row?(view, rows.revoke)
      refute row?(view, rows.denied) or row?(view, rows.grant)

      change(view, %{"action" => "", "result" => "denied"})
      assert row?(view, rows.denied)
      refute row?(view, rows.revoke)

      change(view, %{"result" => "", "actor_id" => other.id})
      assert row?(view, rows.denied)
      refute row?(view, rows.grant)

      change(view, %{"actor_id" => "", "target_type" => "secret"})
      assert row?(view, rows.denied) and row?(view, rows.old)
      refute row?(view, rows.revoke)

      change(view, %{"target_type" => "", "range" => "30d"})
      assert row?(view, rows.revoke)
      refute row?(view, rows.old)

      today = Date.to_iso8601(Date.utc_today())
      old_day = rows.old.inserted_at |> DateTime.to_date() |> Date.to_iso8601()
      change(view, %{"range" => "custom", "from" => old_day, "to" => old_day})
      assert row?(view, rows.old)
      refute row?(view, rows.revoke)

      change(view, %{"range" => "custom", "from" => today, "to" => today})
      refute row?(view, rows.old)
    end

    test "search matches a key's name, an action's words and an email", %{
      conn: conn,
      rows: rows,
      other: other
    } do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=audit")

      change(view, %{"q" => "nightly"})
      assert row?(view, rows.revoke)
      refute row?(view, rows.denied)

      change(view, %{"q" => "revoked a key"})
      assert row?(view, rows.revoke)
      refute row?(view, rows.grant)

      change(view, %{"q" => other.email})
      assert row?(view, rows.denied)
      refute row?(view, rows.revoke)
    end

    test "the URL restores filters, and chips remove them", %{conn: conn, rows: rows} do
      {:ok, view, _html} =
        live(conn, ~p"/configure/access?tab=audit&result=denied&target_type=secret&range=7d")

      assert row?(view, rows.denied)
      refute row?(view, rows.revoke) or row?(view, rows.old)
      assert has_element?(view, "#audit-result option[value=denied][selected]")
      assert has_element?(view, "#audit-range option[value='7d'][selected]")
      assert has_element?(view, "#audit-chip-result", "Denied")
      assert has_element?(view, "#audit-chip-target_type", "Secret")
      assert has_element?(view, "#audit-chip-range", "Last 7 days")

      view |> element("#audit-chip-result-remove") |> render_click()
      assert_patch(view, "/configure/access?tab=audit&range=7d&target_type=secret")
      refute has_element?(view, "#audit-chip-result")
      assert has_element?(view, "#audit-chip-target_type")

      view |> element("#audit-clear") |> render_click()
      assert_patch(view, "/configure/access?tab=audit")
      refute has_element?(view, "#audit-chips")
      assert row?(view, rows.revoke) and row?(view, rows.old)
    end

    test "the export link carries the filters, and the export honours them", %{
      conn: conn,
      rows: rows
    } do
      {:ok, view, _html} =
        live(
          conn,
          ~p"/configure/access?tab=audit&q=nightly&range=30d&target_type=key&actor_role=owner"
        )

      href = href(view, "#audit-export")
      assert "/configure/access/audit.json?" <> query = href

      assert URI.decode_query(query) == %{
               "q" => "nightly",
               "actor_role" => "owner",
               "range" => "30d",
               "target_type" => "key"
             }

      page = conn |> get(href) |> json_response(200)
      assert [%{"id" => id, "target" => %{"name" => "nightly-batch"}}] = page["entries"]
      assert id == rows.revoke.id
    end
  end

  describe "forged events" do
    test "a project administrator loads no entries through the audit events", %{conn: conn} do
      {:ok, project} =
        Ixway.Execution.create_project(%{slug: "aud-#{Ecto.UUID.generate()}", name: "Aud"})

      manager = user_fixture(%{role: "member"})

      Repo.insert!(%AccessGrant{
        user_id: manager.id,
        project_id: project.id,
        role: "project_admin"
      })

      owner_row = record(Access.deployment_operator(), :grant_put, nil, :allowed)

      {:ok, view, _html} =
        live(log_in_user(conn, manager), ~p"/configure/access?tab=audit&entry=#{owner_row.id}")

      refute has_element?(view, "#audit-entry")

      render_hook(view, "audit_filter", %{"audit" => %{"result" => "allowed"}})
      render_hook(view, "audit_more", %{})
      render_hook(view, "audit_show", %{"filter" => "actor_id", "value" => Ecto.UUID.generate()})
      render_hook(view, "audit_drop", %{"filter" => "result"})
      render_hook(view, "audit_clear", %{})

      refute has_element?(view, "#access-audit-log")
      refute has_element?(view, "#access-audit-#{owner_row.id}")
      refute has_element?(view, "#audit-entry")
      assert has_element?(view, "#access-accounts-tab")
    end
  end

  test "Access routes every Audit log event to its module" do
    source = File.read!("lib/ixway_web/live/access_live.ex")
    [_, list] = Regex.run(~r/@audit_events ~w\(([^)]*)\)/, source)
    assert Enum.sort(String.split(list)) == Enum.sort(AuditTab.events())
  end

  test "every catalogued action has a target type" do
    for {_group, actions} <- AuditCatalogue.groups(), {_label, code} <- actions do
      type = AuditEvents.resource_type(code)
      assert AuditCatalogue.target_type_label(type) != type, code
    end
  end
end
