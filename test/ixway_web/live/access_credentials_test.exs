defmodule IxwayWeb.AccessCredentialsTest do
  @moduledoc """
  Access › Credentials and Access › Secrets: key issuance, the inventory and
  the vault moved off Instance, gated on `credential_issue` and
  `secret_manage`, so a security administrator reaches the vault; and each
  key shows what the gateway enforces for it.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.AccessGrant
  alias Ixway.Admin
  alias Ixway.Execution
  alias Ixway.Gateway.{Key, Keys, RoutingPolicy}
  alias Ixway.Operator.{Secret, Secrets, Settings, SettingsCache}
  alias Ixway.Org
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.Configure.AccessCredentials
  alias IxwayWeb.Drill

  defp login(conn, role), do: log_in_user(conn, user_fixture(%{role: role}))

  describe "where they live" do
    test "an owner finds both tabs on Access, and Instance no longer holds them", %{conn: conn} do
      conn = login(conn, "owner")
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      assert has_element?(view, "#access-tab-credentials")
      assert has_element?(view, "#access-tab-secrets")
      assert has_element?(view, "#access-tab-accounts")
      assert has_element?(view, "#key-add", "Add key")
      assert has_element?(view, "#settings-keys")

      {:ok, secrets, _html} = live(conn, ~p"/configure/access?tab=secrets")
      assert has_element?(secrets, "#operator-secrets")
      assert has_element?(secrets, "#secret-add", "Add credential")
      refute has_element?(secrets, "#key-add")

      {:ok, instance, _html} = live(conn, ~p"/configure/instance")
      refute has_element?(instance, "#mint-key-form")
      refute has_element?(instance, "#operator-secrets")

      # An address minted before the move opens the tab on Access.
      assert {:error, {:live_redirect, %{to: "/configure/access?tab=credentials"}}} =
               live(conn, ~p"/configure/instance?section=access")
    end

    test "a security administrator reaches the vault and stores a credential", %{conn: conn} do
      conn = login(conn, "security_admin")
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=secrets")

      assert has_element?(view, "#access-tab-secrets")
      refute has_element?(view, "#access-tab-credentials")

      view |> element("#secret-add") |> render_click()

      view
      |> form("#secret-form",
        secret: %{name: "security-admin-provider", purpose: "provider", credential: "synthetic"}
      )
      |> render_submit()

      assert Repo.get!(Secret, "security-admin-provider").purpose == "provider"
    end

    test "an operator, who manages no accounts, opens Access on Credentials", %{conn: conn} do
      conn = login(conn, "operator")
      {:ok, view, _html} = live(conn, ~p"/configure/access")

      assert has_element?(view, "#access-credentials-tab")
      refute has_element?(view, "#access-tab-accounts")
      assert has_element?(view, "#access-tab-secrets")

      view |> element("#key-add") |> render_click()

      view
      |> form("#mint-key-form", key: %{name: "operator-minted", scope: "unrestricted"})
      |> render_submit()

      assert has_element?(view, "#minted-token")
      assert Repo.get_by!(Key, name: "operator-minted")
    end

    test "a reader with neither capability is not admitted", %{conn: conn} do
      conn = login(conn, "finance")
      assert {:error, {:redirect, _}} = live(conn, ~p"/configure/access?tab=credentials")
    end

    test "a project administrator sees their project's keys, not another's", %{conn: conn} do
      admin = user_fixture(%{role: "project_admin", people_read: false, content_read: false})
      mine = project!("mine")
      theirs = project!("theirs")
      Repo.insert!(%AccessGrant{user_id: admin.id, project_id: mine.id, role: "project_admin"})

      {:ok, own, _} = Keys.create_key(%{name: "in-my-project", project_id: mine.id})
      {:ok, other, _} = Keys.create_key(%{name: "in-their-project", project_id: theirs.id})

      {:ok, view, _html} = live(log_in_user(conn, admin), ~p"/configure/access?tab=credentials")

      assert has_element?(view, "#key-#{own.id}")
      refute has_element?(view, "#key-#{other.id}")
      refute has_element?(view, "#access-tab-secrets")
    end
  end

  test "Access routes every Credentials and Secrets event to its module" do
    source = File.read!("lib/ixway_web/live/access_live.ex")
    [_, list] = Regex.run(~r/@credential_events ~w\(([^)]*)\)/, source)

    assert Enum.sort(String.split(list)) ==
             Enum.sort(AccessCredentials.events())
  end

  describe "forged events" do
    test "a security administrator cannot mint or revoke through the Credentials events", %{
      conn: conn
    } do
      {:ok, key, _} = Keys.create_key(%{name: "kept-active"})
      conn = login(conn, "security_admin")
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=secrets")

      render_hook(view, "mint", %{"key" => %{"name" => "forged-mint", "scope" => "unrestricted"}})
      render_hook(view, "revoke", %{"name" => key.name})

      refute Repo.get_by(Key, name: "forged-mint")
      assert Repo.get!(Key, key.id).status == "active"
      refute has_element?(view, "#minted-token")
    end

    test "a project administrator cannot write the vault through the Secrets events", %{
      conn: conn
    } do
      admin = user_fixture(%{role: "project_admin", people_read: false, content_read: false})
      project = project!("forged")
      Repo.insert!(%AccessGrant{user_id: admin.id, project_id: project.id, role: "project_admin"})

      {:ok, view, _html} = live(log_in_user(conn, admin), ~p"/configure/access?tab=credentials")

      render_hook(view, "save_secret", %{
        "secret" => %{"name" => "forged-secret", "purpose" => "provider", "credential" => "x"}
      })

      refute Repo.get(Secret, "forged-secret")
    end
  end

  describe "the effective view on a key" do
    setup %{conn: conn}, do: %{conn: login(conn, "owner")}

    test "names the default profile and the level that supplied it", %{conn: conn} do
      {:ok, own, _} = Keys.create_key(%{name: "own-default", default_intent: "ixway/own"})
      {:ok, inherited, _} = Keys.create_key(%{name: "inherits"})
      {:ok, plain, _} = Keys.create_key(%{name: "plain"})
      {:ok, projected, _} = Keys.create_key(%{name: "project-default"})

      previous = RoutingPolicy.all()
      on_exit(fn -> RoutingPolicy.replace_all(previous) end)

      RoutingPolicy.replace_all([
        {inherited.id,
         %{
           intent: "ixway/team",
           level: :unit,
           principal_id: Ecto.UUID.generate(),
           unit_id: Ecto.UUID.generate(),
           unit_path: "acme/platform",
           override: false
         }},
        {projected.id,
         %{
           intent: "ixway/project",
           level: :project,
           principal_id: nil,
           project_id: Ecto.UUID.generate(),
           unit_id: nil,
           unit_path: nil,
           override: false
         }}
      ])

      shows = fn key, text ->
        {:ok, view, _html} =
          live(conn, ~p"/configure/access?tab=credentials&keys=all&edit=#{key.id}")

        has_element?(view, "#key-editor #key-#{key.id}-effective-profile", text)
      end

      assert shows.(own, "ixway/own")
      assert shows.(own, "set on this key")
      assert shows.(inherited, "ixway/team")
      assert shows.(inherited, "unit acme/platform")
      assert shows.(plain, "The client’s own model")
      assert shows.(projected, "its project's default")
    end

    test "keeps a default profile that no longer exists, marked missing, with what happens now",
         %{conn: conn} do
      {:ok, key, _} = Keys.create_key(%{name: "dangling", default_intent: "ixway/renamed-away"})

      {:ok, view, _html} =
        live(conn, ~p"/configure/access?tab=credentials&keys=all&edit=#{key.id}")

      # The stored name stays chosen, so saving the dialog does not clear it.
      assert has_element?(
               view,
               ~s(#key_edit_default_intent option[value="ixway/renamed-away"][selected])
             )

      assert has_element?(view, "#key_edit_default_intent", "ixway/renamed-away (missing)")

      assert has_element?(
               view,
               "#key-#{key.id}-default-missing",
               "This profile no longer exists; requests fall back to the client’s own model."
             )

      view |> form("#key-edit-form", key_edit: %{rpm_limit: "30"}) |> render_submit()
      assert %Key{default_intent: "ixway/renamed-away", rpm_limit: 30} = Repo.get!(Key, key.id)
    end

    test "states the rate limits the project ceiling clamps", %{conn: conn} do
      owner = user_fixture(%{role: "owner"})
      project = project!("ceiling")

      {:ok, key, _} =
        Keys.create_key(Ixway.Access.scope(owner), %{
          name: "over-ceiling",
          project_id: project.id,
          rpm_limit: 30
        })

      # A personal key whose project narrowed below it after issue.
      Repo.update!(Ecto.Changeset.change(key, rpm_limit: 500))

      {:ok, view, _html} =
        live(log_in_user(conn, owner), ~p"/configure/access?tab=credentials&edit=#{key.id}")

      assert has_element?(
               view,
               "#key-#{key.id}-effective-limits",
               "#{project.credential_rpm_limit} RPM, clamped from 500 by the project ceiling"
             )
    end

    test "says whether bodies are stored", %{conn: conn} do
      {:ok, opted_out, _} = Keys.create_key(%{name: "no-capture", raw_capture: false})

      {:ok, view, _html} =
        live(conn, ~p"/configure/access?tab=credentials&edit=#{opted_out.id}")

      assert has_element?(view, "#key-#{opted_out.id}-effective-capture", "Not stored")
    end

    # The key's box can read ticked on an installation whose instance switch
    # is off, so both dialogs say the box changes nothing until it is on.
    test "both capture boxes name the instance switch while it is off", %{conn: conn} do
      on_exit(fn -> SettingsCache.delete("gateway.raw_capture") end)
      {:ok, key, _} = Keys.create_key(%{name: "captures", raw_capture: true})
      {:ok, _} = Settings.put("gateway.raw_capture", false)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&edit=#{key.id}")

      assert has_element?(view, "#key-edit-instance-capture-off", "Instance capture is off")

      assert has_element?(
               view,
               ~s(#key-edit-instance-capture-off a[href$="#setting-gateway-raw_capture"])
             )

      assert has_element?(
               view,
               "#key-#{key.id}-effective-capture",
               "Not stored: instance capture is off"
             )

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")
      view |> element("#key-add") |> render_click()
      assert has_element?(view, "#mint-instance-capture-off", "Instance capture is off")

      {:ok, _} = Settings.put("gateway.raw_capture", true)

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&edit=#{key.id}")
      refute has_element?(view, "#key-edit-instance-capture-off")
      assert has_element?(view, "#key-#{key.id}-effective-capture", "Bodies stored")

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")
      view |> element("#key-add") |> render_click()
      refute has_element?(view, "#mint-instance-capture-off")
    end
  end

  describe "the routing profile column" do
    setup %{conn: conn}, do: %{conn: login(conn, "owner")}

    test "names the key's own profile, an inherited one with its source, or the requested model",
         %{conn: conn} do
      {:ok, platform} = Org.create_unit(%{name: "Platform", kind: "team"})
      {:ok, own, _} = Keys.create_key(%{name: "col-own", default_intent: "ixway/own"})
      {:ok, team, _} = Keys.create_key(%{name: "col-team"})
      {:ok, pathed, _} = Keys.create_key(%{name: "col-pathed"})
      {:ok, plain, _} = Keys.create_key(%{name: "col-plain"})

      # Declared profiles change under a key, so set the list beneath the check.
      {:ok, limited, _} = Keys.create_key(%{name: "col-limited"})
      Repo.update!(Ecto.Changeset.change(limited, allowed_intents: ["ixway/a", "ixway/b"]))

      previous = RoutingPolicy.all()
      on_exit(fn -> RoutingPolicy.replace_all(previous) end)

      unit = fn unit_id, path ->
        %{
          intent: "auto-standard",
          level: :unit,
          principal_id: Ecto.UUID.generate(),
          unit_id: unit_id,
          unit_path: path,
          override: false
        }
      end

      RoutingPolicy.replace_all([
        {team.id, unit.(platform.id, platform.path)},
        {pathed.id, unit.(Ecto.UUID.generate(), "acme/research")}
      ])

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      assert has_element?(view, "#settings-keys [role=columnheader]", "Routing profile")
      assert has_element?(view, "#key-#{own.id}-profile", "ixway/own")
      refute has_element?(view, "#key-#{own.id}-profile", "from")
      assert has_element?(view, "#key-#{team.id}-profile", "auto-standard")
      assert has_element?(view, "#key-#{team.id}-profile", "from team Platform")
      assert has_element?(view, "#key-#{pathed.id}-profile", "from unit acme/research")
      assert has_element?(view, "#key-#{plain.id}-profile", "Requested model")
      assert has_element?(view, "#key-#{limited.id}-profile-limit", "limited to 2 profiles")
      refute has_element?(view, "#key-#{plain.id}-profile-limit")
    end
  end

  describe "a key row" do
    setup %{conn: conn}, do: %{conn: login(conn, "owner")}

    test "has no expanders, and its click opens the Edit key dialog", %{conn: conn} do
      {:ok, key, _} = Keys.create_key(%{name: "row-edit"})
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      refute has_element?(view, "#settings-keys details")
      refute has_element?(view, "#key-editor")
      row_link = "#settings-keys-table-row-#{key.id} a[data-row-link]"
      assert has_element?(view, row_link, key.name)

      view |> element(row_link) |> render_click()
      assert_patch(view, "/configure/access?edit=#{key.id}&keys=active&tab=credentials")

      assert has_element?(view, "#key-editor", "Edit Key row-edit")
      assert has_element?(view, "#key-editor #key-edit-form")
      assert has_element?(view, "#key-editor #key-#{key.id}-effective")
      assert has_element?(view, "#key-editor #key-#{key.id}-id-value", key.id)

      view |> element("#key-editor-cancel") |> render_click()
      assert_patch(view, "/configure/access?keys=active&tab=credentials")
      refute has_element?(view, "#key-editor")
    end

    test "the dialog saves routing access and limits through the key's update", %{conn: conn} do
      {:ok, key, _} = Keys.create_key(%{name: "row-save", rpm_limit: 40})
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&edit=#{key.id}")

      view
      |> form("#key-edit-form",
        key_edit: %{
          scope: "unrestricted",
          rpm_limit: "20",
          budget_usd: "12.50",
          budget_window: "weekly",
          raw_capture: "false"
        }
      )
      |> render_submit()

      saved = Repo.get!(Key, key.id)
      assert saved.rpm_limit == 20
      assert Decimal.equal?(saved.budget_usd, Decimal.new("12.50"))
      assert saved.budget_window == "weekly"
      refute saved.raw_capture
      refute has_element?(view, "#key-editor")
    end

    test "revocation names the exact credential and refuses an older confirmed revision", %{
      conn: conn
    } do
      {:ok, key, _token} = Admin.create_key(%{name: "review-revocation"})
      {:ok, view, _} = live(conn, ~p"/configure/access?tab=credentials")
      button = "#key-#{key.id}-menu-revoke"
      assert has_element?(view, button <> "[data-confirm*='#{key.id}']")
      assert has_element?(view, button <> "[data-confirm*='#{key.name}']")
      Repo.update!(Ecto.Changeset.change(key, credential_version: key.credential_version + 1))
      view |> element(button) |> render_click()
      assert Repo.get!(Key, key.id).status == "active"
      assert render(view) =~ "Review it again"
    end

    test "its ⋯ menu edits, opens requests and Workforce, and revokes", %{conn: conn} do
      # Through Admin, which seeds the key's principal (ADR-0065).
      {:ok, key, _} = Admin.create_key(%{name: "row-menu"})
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      assert has_element?(view, "#key-#{key.id}-menu-button")
      assert has_element?(view, "#key-#{key.id}-menu-edit", "Edit")
      assert has_element?(view, "#key-#{key.id}-menu-workforce", "Open on Workforce")
      assert has_element?(view, "#key-#{key.id}-menu-revoke", "Revoke key")

      requests =
        Drill.to(
          {:requests, Filter.put(Filter.new(:requests), {:key, :eq, key.name})},
          %{via: :settings}
        )

      assert has_element?(view, "#key-#{key.id}-menu-requests", "View requests")

      assert {:error, {_kind, %{to: ^requests}}} =
               view |> element("#key-#{key.id}-menu-requests") |> render_click()

      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")
      view |> element("#key-#{key.id}-menu-edit") |> render_click()
      assert has_element?(view, "#key-editor", "Edit Key row-menu")

      view |> element("#key-#{key.id}-menu-revoke") |> render_click()
      assert Repo.get!(Key, key.id).status == "revoked"
    end

    test "Add key mints in a dialog and reveals the token once", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      refute has_element?(view, "#mint-key-form")
      refute has_element?(view, "details#mint-key")

      view |> element("#key-add") |> render_click()
      assert_patch(view, "/configure/access?keys=active&new=key&tab=credentials")
      assert has_element?(view, "#mint-key-dialog #mint-key-form")

      view
      |> form("#mint-key-form", key: %{name: "dialog-minted", scope: "unrestricted"})
      |> render_submit()

      assert has_element?(view, "#minted-token")
      assert has_element?(view, "#minted-token-secret")
      refute has_element?(view, "#mint-key-dialog")
      assert Repo.get_by!(Key, name: "dialog-minted")

      view |> element("#dismiss-minted-token") |> render_click()
      refute has_element?(view, "#minted-token")

      {:ok, again, _html} = live(conn, ~p"/configure/access?tab=credentials")
      refute has_element?(again, "#minted-token")
    end

    test "a refused mint keeps the dialog open with its errors", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials&new=key")

      view
      |> form("#mint-key-form",
        key: %{name: "half-budget", scope: "unrestricted", budget_usd: "5"}
      )
      |> render_submit()

      assert has_element?(view, "#mint-key-dialog #mint-key-form")
      refute Repo.get_by(Key, name: "half-budget")
    end
  end

  describe "a secret row" do
    setup %{conn: conn}, do: %{conn: login(conn, "security_admin")}

    test "Add credential stores through a dialog", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=secrets")

      refute has_element?(view, "#secret-form")
      refute has_element?(view, "#access-secrets-tab details")

      view |> element("#secret-add") |> render_click()
      assert_patch(view, "/configure/access?secret=new&tab=secrets")
      assert has_element?(view, "#secret-editor #secret-form")

      view
      |> form("#secret-form",
        secret: %{
          name: "dialog-secret",
          purpose: "webhook",
          credential: "plaintext-7731-never-shown"
        }
      )
      |> render_submit()

      assert Repo.get!(Secret, "dialog-secret").purpose == "webhook"
      refute has_element?(view, "#secret-editor")
      refute render(view) =~ "plaintext-7731-never-shown"
    end

    test "Replace keeps the name and purpose and asks only for the value", %{conn: conn} do
      store!("replace-me", "export", "old-value")
      before = Repo.get!(Secret, "replace-me")
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=secrets")

      assert has_element?(view, "#secret-replace-me-menu-replace", "Replace")
      view |> element("#secret-replace-me-menu-replace") |> render_click()

      assert has_element?(view, "#secret-editor", "Replace replace-me")
      refute has_element?(view, "#secret-form select")
      refute has_element?(view, "#secret-form input[type=text][name='secret[name]']")

      view |> form("#secret-form", secret: %{credential: "new-value"}) |> render_submit()

      after_replace = Repo.get!(Secret, "replace-me")
      assert after_replace.purpose == "export"
      refute after_replace.ciphertext == before.ciphertext
      refute has_element?(view, "#secret-editor")
    end

    test "Delete removes the credential from its menu", %{conn: conn} do
      store!("delete-me", "webhook", "gone")
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=secrets")

      assert has_element?(view, "#secret-delete-me-menu-delete", "Delete credential")
      view |> element("#secret-delete-me-menu-delete") |> render_click()

      refute Repo.get(Secret, "delete-me")
    end
  end

  describe "forged events on the new surfaces" do
    test "a security administrator cannot change a key through the edit event", %{conn: conn} do
      {:ok, key, _} = Keys.create_key(%{name: "forged-edit", rpm_limit: 30})
      {:ok, view, _html} = live(login(conn, "security_admin"), ~p"/configure/access?tab=secrets")

      render_hook(view, "update_key", %{
        "key_edit" => %{
          "name" => key.name,
          "revision" => to_string(key.credential_version),
          "scope" => "unrestricted",
          "rpm_limit" => "5"
        }
      })

      assert Repo.get!(Key, key.id).rpm_limit == 30
    end

    test "a project administrator cannot delete a vault credential", %{conn: conn} do
      store!("forged-delete", "provider", "kept")
      admin = user_fixture(%{role: "project_admin", people_read: false, content_read: false})
      project = project!("forged-delete")
      Repo.insert!(%AccessGrant{user_id: admin.id, project_id: project.id, role: "project_admin"})

      {:ok, view, _html} = live(log_in_user(conn, admin), ~p"/configure/access?tab=credentials")
      render_hook(view, "delete_secret", %{"name" => "forged-delete"})

      assert Repo.get(Secret, "forged-delete")
    end

    test "a project administrator cannot open another project's key editor", %{conn: conn} do
      admin = user_fixture(%{role: "project_admin", people_read: false, content_read: false})
      mine = project!("editor-mine")
      Repo.insert!(%AccessGrant{user_id: admin.id, project_id: mine.id, role: "project_admin"})
      {:ok, other, _} = Keys.create_key(%{name: "elsewhere", project_id: project!("other").id})

      {:ok, view, _html} =
        live(log_in_user(conn, admin), ~p"/configure/access?tab=credentials&edit=#{other.id}")

      refute has_element?(view, "#key-editor")
    end
  end

  defp store!(name, purpose, value) do
    {:ok, _secret} =
      Secrets.put(%{name: name, purpose: purpose, credential: value})
  end

  defp project!(slug) do
    {:ok, project} =
      Execution.create_project(%{
        name: "Project #{slug}",
        slug: "credentials-#{slug}-#{System.unique_integer([:positive])}"
      })

    project
  end
end
