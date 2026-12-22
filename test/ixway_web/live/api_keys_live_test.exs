defmodule IxwayWeb.ApiKeysLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Automation, Execution, Repo}
  alias Ixway.Accounts.{AccessGrant, UserToken}
  alias Ixway.Gateway.{Key, Keys}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Phoenix.LiveViewTest.TreeDOM

  setup ctx do
    owner = user_fixture(%{role: "owner", people_read: false, content_read: false})
    {:ok, project} = Execution.create_project(%{name: "Key project", slug: unique_name()})
    member = user_fixture(%{role: "member"})
    Repo.insert!(%AccessGrant{user_id: member.id, project_id: project.id, role: "member"})
    %{owner: owner, project: project, member: member, conn: log_in_user(ctx.conn, owner)}
  end

  test "a member sees only their own contributions and can withdraw without operator authority",
       ctx do
    alias Ixway.Codex.Account
    alias Ixway.Codex.Accounts, as: Contributions

    attrs =
      Ixway.CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        System.system_time(:second) + 3600
      )

    {:ok, own} =
      Contributions.import(Map.put(attrs, "label", "Member subscription"), ctx.member.id)

    other_attrs =
      Ixway.CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        System.system_time(:second) + 3600
      )

    {:ok, other} =
      Contributions.import(
        Map.put(other_attrs, "label", "Private coworker subscription"),
        ctx.owner.id
      )

    {:ok, view, html} = live(log_in_user(build_conn(), ctx.member), ~p"/me/keys")
    assert has_element?(view, "#my-subscription-#{own.id}", "Member subscription")
    refute html =~ other.label
    refute html =~ "synthetic-refresh"
    render_hook(view, "withdraw_subscription", %{"id" => other.id})
    assert Repo.get!(Account, other.id).state == "pending"
    # Ordinary operator revocation is reversible, so it must not hide the
    # contributor's separate, permanent withdrawal control.
    assert {:ok, _} = Contributions.transition(own.id, "revoke")
    assert has_element?(view, "#my-subscription-#{own.id}", "revoked")

    assert has_element?(
             view,
             ~s|#withdraw-subscription-#{own.id}[data-confirm*="permanently removes"]|
           )

    refute has_element?(view, "#my-subscriptions p", "permanently removes")
    view |> element("#withdraw-subscription-#{own.id}") |> render_click()
    assert Repo.get!(Account, own.id).state == "revoked"
    assert Repo.get!(Account, own.id).credentials == nil
    refute has_element?(view, "#withdraw-subscription-#{own.id}")
  end

  test "the contributor sees banked reset coverage, expiry and the weekly refresh", ctx do
    alias Ixway.Codex.{Account, Accounts}
    now = System.system_time(:second)

    attrs =
      Ixway.CodexAccountFixture.attrs(Ecto.UUID.generate(), Ecto.UUID.generate(), now + 3600)

    {:ok, own} = Accounts.import(attrs, ctx.member.id)
    {:ok, view, _html} = live(log_in_user(build_conn(), ctx.member), ~p"/me/keys")
    scope = "#my-subscription-#{own.id}"
    assert has_element?(view, scope, "Banked reset availability unknown")

    quota = %{
      "banked_resets" => %{
        "available_count" => 2,
        "details" => [%{"windows" => ["five_hour", "weekly"], "expires_at" => now + 30}]
      },
      "windows" => [
        %{
          "bucket" => "all-models",
          "limit_window_seconds" => 604_800,
          "used_percent" => 100,
          "reset_at" => now + 900
        }
      ]
    }

    publish = fn checked_at, quota ->
      Repo.get!(Account, own.id)
      |> Ecto.Changeset.change(quota: quota, checked_at: checked_at, state: "active")
      |> Repo.update!()

      send(view.pid, {:codex_accounts_changed, own.id})
    end

    publish.(now, quota)
    assert has_element?(view, "#{scope}-allowance-weekly", "Weekly allowance")
    assert has_element?(view, "#{scope}-allowance-weekly", "100.0% used")
    refute has_element?(view, scope, "remaining")
    assert has_element?(view, scope, "Banked resets available · 2")
    assert has_element?(view, "#{scope} li", "Five-hour and weekly allowance")
    assert has_element?(view, "#{scope} time", "")
    assert has_element?(view, "#{scope} a", "How to redeem in Codex")

    publish.(now - 121, quota)
    assert has_element?(view, scope, "Banked reset information is stale")
    refute has_element?(view, scope, "Banked resets available · 2")

    publish.(now, put_in(quota, ["banked_resets"], %{"available_count" => 0}))
    assert has_element?(view, scope, "Banked resets available · 0")
    refute has_element?(view, "#{scope} a", "How to redeem in Codex")
  end

  test "both key interfaces are discoverable without blanket people/content disclosure", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys")
    assert has_element?(view, "#inference-key-form")
    assert has_element?(view, "#keys-platform-tab", "Platform keys")
    view |> element("#keys-platform-tab") |> render_click()
    assert_patch(view, "/me/keys?type=platform")
    assert has_element?(view, "#platform-create", "cannot submit model requests")
    refute has_element?(view, "#inference-key-form")
    assert has_element?(view, "#platform-scope-query_read")
    assert has_element?(view, "#platform-scope-content_read")
    refute has_element?(view, "input[value='model_dispatch']")
  end

  test "client recipes have a contextual connection entry without requiring app registration",
       _ctx do
    owner = user_fixture(%{role: "owner", people_read: true, content_read: true})
    {:ok, view, _} = live(log_in_user(build_conn(), owner), ~p"/me/keys")

    assert has_element?(
             view,
             "#keys-connect-harness[href='/me/keys/connect']",
             "Connect a harness"
           )

    assert has_element?(view, "#keys-client-setup", "harness's provider login")
    assert has_element?(view, "#inference-key-form")
    assert has_element?(view, "#key-app-form")
  end

  test "Members and Owners without dashboard disclosure do not receive an unauthorized Connect link",
       ctx do
    for user <- [ctx.member, ctx.owner] do
      {:ok, view, _} = live(log_in_user(build_conn(), user), ~p"/me/keys")
      assert has_element?(view, "#inference-key-form")
      refute has_element?(view, "#keys-client-setup")
      refute has_element?(view, "#keys-connect-harness")
    end
  end

  test "reporting preview exposes missing Query without automatically widening aggregate-only issuance",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=platform")
    assert has_element?(view, "#platform-reporting-preview", "Select the projects")
    params = Map.put(platform_params(ctx), :actions, ["aggregate_read"])
    view |> form("#platform-key-form", platform: params) |> render_change()
    assert has_element?(view, "#platform-reporting-preview", ctx.project.name)
    assert has_element?(view, "#platform-reporting-preview", "also need Query data")

    assert has_element?(
             view,
             "#platform-reporting-preview",
             "no permissions will be added automatically"
           )

    refute has_element?(view, "#platform-scope-query_read[checked]")
    view |> form("#platform-key-form", platform: params) |> render_submit()

    scope = Automation.authenticate(minted_token(view))
    assert Access.allowed?(scope, :aggregate_read, ctx.project.id)
    refute Access.allowed?(scope, :query_read, ctx.project.id)
    [key] = Automation.list_keys(Access.scope(ctx.owner))
    assert key.actions == ["aggregate_read"]
    assert key.project_ids == [ctx.project.id]
    refute key.global

    view |> element("#keys-dismiss-token") |> render_click()
    view |> form("#platform-key-form", platform: platform_params(ctx)) |> render_change()

    assert has_element?(
             view,
             "#platform-reporting-preview",
             "Query data and Read aggregates are selected"
           )

    refute has_element?(view, "#platform-reporting-preview", "also need")
  end

  test "person key creation records the selected person and reveals only its one-time token",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys")
    params = inference_params(ctx, ctx.member.id)

    view
    |> form("#inference-key-form", inference: %{project_id: ctx.project.id})
    |> render_change()

    view |> form("#inference-key-form", inference: params) |> render_change()
    view |> form("#inference-key-form", inference: params) |> render_submit()
    assert has_element?(view, "#keys-minted")
    token = minted_token(view)
    assert String.starts_with?(token, "ixk_")
    assert {:ok, key} = Keys.authenticate(token)
    assert key.owner_user_id == ctx.member.id
    assert key.custody_kind == "personal"
    assert key.raw_capture == false
    assert has_element?(view, key_row(key.id), ctx.member.email)
    refute Repo.get!(Key, key.id).key_hash == token
    render_hook(view, "dismiss_token", %{})
    refute render(view) =~ token
    assert has_element?(view, key_row(key.id))
  end

  test "plain inference and platform receipts are focused states and queued minting cannot replace them",
       ctx do
    for type <- ["inference", "platform"] do
      path = if type == "platform", do: "/me/keys?type=platform", else: "/me/keys"
      event = "create_" <> type

      params =
        if type == "platform", do: platform_params(ctx), else: inference_params(ctx, ctx.owner.id)

      selector = if type == "platform", do: "#platform-key-form", else: "#inference-key-form"
      count_module = if type == "platform", do: Automation.Identity, else: Key
      {:ok, view, _} = live(ctx.conn, path)
      view |> form(selector, %{type => params}) |> render_submit()
      token = minted_token(view)
      before = Repo.aggregate(count_module, :count)
      stored = Repo.get_by!(count_module, name: params.name)
      hash_field = if type == "platform", do: :token_hash, else: :key_hash
      assert Map.fetch!(stored, hash_field) == Keys.hash_token(token)
      refute Map.fetch!(stored, hash_field) == token

      assert has_element?(view, "#keys-minted [phx-hook=CredentialReceipt][role=region]")
      assert has_element?(view, "#keys-minted-title[tabindex='-1']", "Your API key is ready")
      assert has_element?(view, "#keys-minted", "It is shown once")
      assert has_element?(view, "#api-key-token-copy[aria-label='Copy API key']")
      refute has_element?(view, selector)

      payload = Map.new(params, fn {key, value} -> {to_string(key), value} end)

      for queued <- [payload, Map.put(payload, "name", unique_name()), %{"name" => ["malformed"]}] do
        render_hook(view, event, %{type => queued})
        assert minted_token(view) == token
        assert Repo.aggregate(count_module, :count) == before
      end

      view |> element("#keys-dismiss-token") |> render_click()
      refute has_element?(view, "#keys-minted")
      refute render(view) =~ token
      assert has_element?(view, selector)
      next_params = Map.put(params, :name, unique_name())
      view |> form(selector, %{type => next_params}) |> render_submit()
      assert Repo.aggregate(count_module, :count) == before + 1
      replacement = minted_token(view)
      refute replacement == token
      refute render(view) =~ token
      view |> element("#keys-dismiss-token") |> render_click()
      {:ok, reloaded, _} = live(ctx.conn, path)
      refute has_element?(reloaded, "#keys-minted")
      refute render(reloaded) =~ token
      refute render(reloaded) =~ replacement
    end
  end

  test "an app can register before telemetry and receive a key with human custody", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys")

    view
    |> form("#inference-key-form", inference: inference_params(ctx, ctx.owner.id))
    |> render_change()

    view
    |> form("#key-app-form", app: %{name: "Release bot", service_namespace: "engineering"})
    |> render_submit()

    assert has_element?(
             view,
             "select[name='inference[application_id]'] option[selected]",
             "engineering/Release bot"
           )

    app = Repo.get_by!(Ixway.Execution.App, project_id: ctx.project.id, name: "Release bot")

    params = %{
      name: unique_name(),
      project_id: ctx.project.id,
      custody_kind: "service",
      application_id: app.id,
      service_custodian_user_id: ctx.member.id,
      raw_capture: "false"
    }

    view |> form("#inference-key-form", inference: params) |> render_submit()
    assert {:ok, key} = Keys.authenticate(minted_token(view))
    assert key.application_id == app.id
    assert key.service_custodian_user_id == ctx.member.id
    assert is_nil(key.owner_user_id)
    assert has_element?(view, key_row(key.id), "Release bot")
    assert has_element?(view, key_row(key.id), ctx.member.email)
  end

  test "platform key editing narrows scopes without widening the custodian's authority", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=platform")
    params = platform_params(ctx)
    view |> form("#platform-key-form", platform: params) |> render_submit()
    token = minted_token(view)
    scope = Automation.authenticate(token)
    assert scope.actor_type == :service
    assert Keys.authenticate(token) == :error
    [key] = Automation.list_keys(Access.scope(ctx.owner))
    assert key.custodian_user_id == ctx.owner.id
    assert Access.allowed?(scope, :query_read, ctx.project.id)
    refute Access.allowed?(scope, :content_read, ctx.project.id)
    render_hook(view, "edit", %{id: key.id})
    assert has_element?(view, "dialog#key-editor[phx-hook=EditDialog]")

    view
    |> form("#key-edit-form", key: %{actions: ["query_read"], project_ids: [ctx.project.id]})
    |> render_submit()

    edited = Repo.get!(Automation.Identity, key.id)
    assert edited.revision == key.revision + 1
    assert edited.actions == ["query_read"]
    assert is_nil(Access.current(scope))
    assert Access.allowed?(Automation.authenticate(token), :query_read, ctx.project.id)
    refute Access.allowed?(Automation.authenticate(token), :aggregate_read, ctx.project.id)
    assert render(view) =~ "Key updated"
  end

  test "app custody can transfer to an eligible person without changing app identity or token",
       ctx do
    scope = Access.scope(ctx.owner)
    {:ok, app} = Keys.create_application(scope, ctx.project.id, %{name: "Custody transfer app"})

    {:ok, key, token} =
      Keys.create_key(scope, %{
        name: unique_name(),
        project_id: ctx.project.id,
        custody_kind: "service",
        application_id: app.id,
        service_custodian_user_id: ctx.member.id
      })

    grant = Repo.get_by!(AccessGrant, user_id: ctx.member.id, project_id: ctx.project.id)
    grant_attrs = %{project_id: ctx.project.id, role: "project_admin"}
    {:ok, admin_grant} = Access.put_grant(scope, ctx.member.id, grant_attrs, grant.lock_version)

    {:ok, unrelated, unrelated_token} =
      Keys.create_key(Access.scope(ctx.member), %{
        name: unique_name(),
        project_id: ctx.project.id,
        custody_kind: "service",
        application_id: app.id,
        service_custodian_user_id: ctx.owner.id
      })

    {:ok, _} =
      Access.put_grant(
        scope,
        ctx.member.id,
        %{grant_attrs | role: "member"},
        admin_grant.lock_version
      )

    {:ok, access, _} = live(ctx.conn, ~p"/configure/access")
    access |> element("#access-offboarding-#{ctx.member.id}") |> render_click()
    path = ~p"/me/keys?#{[handoff: key.id, custodian: ctx.member.id]}"
    assert has_element?(access, "#access-handoff-#{key.id}[href='#{path}']")
    refute has_element?(access, "#access-handoff-#{unrelated.id}")
    assert has_element?(access, "#access-impact-key-#{unrelated.id}", "Issued by this account")
    {:ok, member_page, _} = live(log_in_user(build_conn(), ctx.member), path)
    refute has_element?(member_page, "#key-editor")

    {:ok, forged, _} =
      live(ctx.conn, ~p"/me/keys?#{[handoff: unrelated.id, custodian: ctx.member.id]}")

    refute has_element?(forged, "#key-editor")
    {:ok, view, _} = live(ctx.conn, path)
    assert has_element?(view, "#edit-inference-custodian")

    view
    |> form("#key-edit-form", key: %{service_custodian_user_id: ctx.owner.id})
    |> render_submit()

    updated = Repo.get!(Key, key.id)
    assert updated.service_custodian_user_id == ctx.owner.id
    assert updated.application_id == app.id
    assert updated.key_hash == key.key_hash
    assert updated.credential_version == key.credential_version + 1

    departing = Access.scope(ctx.member)

    {:ok, _} =
      Access.update_user(scope, ctx.member.id, %{status: "suspended"}, departing.access_version)

    assert is_nil(Access.current(departing))
    assert {:ok, _} = Keys.authenticate(token)
    assert {:ok, _} = Keys.authenticate(unrelated_token)
    assert Repo.get!(Key, unrelated.id).service_custodian_user_id == ctx.owner.id
  end

  test "a key edit past the project's ceilings names each one", ctx do
    {:ok, key, _token} =
      Keys.create_key(Access.scope(ctx.owner), %{name: unique_name(), project_id: ctx.project.id})

    {:ok, view, _} = live(ctx.conn, ~p"/me/keys")
    render_hook(view, "edit", %{id: key.id})

    view
    |> form("#key-edit-form", key: %{rpm_limit: "1000", tpm_limit: "10000000"})
    |> render_submit()

    assert has_element?(
             view,
             "#key-editor",
             "requests per minute is 1,000, above the project ceiling of 60"
           )

    assert has_element?(
             view,
             "#key-editor",
             "tokens per minute is 10,000,000, above the project ceiling of 100,000"
           )

    assert Repo.get!(Key, key.id).rpm_limit == 60
  end

  test "a credential review distinguishes similar keys, supports cancel and refuses stale confirmation",
       ctx do
    scope = Access.scope(ctx.owner)

    {:ok, prod, prod_token} =
      Keys.create_key(scope, %{inference_params(ctx, ctx.owner.id) | name: "service-prod"})

    {:ok, other, other_token} =
      Keys.create_key(scope, %{inference_params(ctx, ctx.owner.id) | name: "service-test"})

    {:ok, view, _} = live(ctx.conn, ~p"/me/keys")

    view |> element("#key-revoke-#{prod.id}") |> render_click()
    assert has_element?(view, "#key-lifecycle-review", prod.name)
    assert has_element?(view, "#key-lifecycle-review", ctx.project.name)
    assert has_element?(view, "#key-lifecycle-review", ctx.owner.email)
    refute has_element?(view, "#key-lifecycle-review", other.name)
    view |> element("#key-lifecycle-review-cancel") |> render_click()
    assert {:ok, _} = Keys.authenticate(prod_token)
    assert {:ok, _} = Keys.authenticate(other_token)

    view |> element("#key-rotate-#{prod.id}") |> render_click()
    assert has_element?(view, "#key-lifecycle-review", "one-time receipt")
    # Change the row while the original confirmation is in flight.
    Repo.update!(Ecto.Changeset.change(prod, credential_version: prod.credential_version + 1))
    view |> element("#key-lifecycle-confirm") |> render_click()
    refute has_element?(view, "#key-lifecycle-review")
    assert has_element?(view, "#keys-error", "changed since")
    assert Repo.get!(Key, prod.id).key_hash == Keys.hash_token(prod_token)
    assert {:ok, _} = Keys.authenticate(other_token)
  end

  test "platform token rotation and revoke invalidate the current and retained authorities",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=platform")
    view |> form("#platform-key-form", platform: platform_params(ctx)) |> render_submit()
    old = minted_token(view)
    old_scope = Automation.authenticate(old)
    [key] = Automation.list_keys(Access.scope(ctx.owner))
    render_hook(view, "rotate", %{id: key.id, revision: to_string(key.revision)})
    view |> element("#key-lifecycle-confirm") |> render_click()
    replacement = minted_token(view)

    render_hook(view, "confirm_key_action", %{
      action: "rotate",
      id: key.id,
      revision: to_string(key.revision)
    })

    assert minted_token(view) == replacement
    refute replacement == old
    assert is_nil(Automation.authenticate(old))
    assert is_nil(Access.current(old_scope))
    assert Automation.authenticate(replacement)
    [rotated] = Automation.list_keys(Access.scope(ctx.owner))

    assert has_element?(
             view,
             "#keys-minted-receipt-#{key.id}-#{rotated.revision}[phx-hook=CredentialReceipt]"
           )

    refute has_element?(view, "#keys-minted-receipt-#{key.id}-#{key.revision}")
    render_hook(view, "revoke", %{id: key.id, revision: to_string(rotated.revision)})
    view |> element("#key-lifecycle-confirm") |> render_click()
    assert is_nil(Automation.authenticate(replacement))
    refute has_element?(view, "#keys-minted")
    view |> form("#api-key-filter", filter: %{status: ["revoked"]}) |> render_change()
    assert has_element?(view, key_row(key.id), "Revoked")
  end

  test "the inventory sorts by its headers across the whole list", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=platform")

    for name <- ["bravo key", "alpha key"] do
      params = %{platform_params(ctx) | name: name}
      view |> form("#platform-key-form", platform: params) |> render_submit()
      view |> element("#keys-dismiss-token") |> render_click()
    end

    grid = IxwayWeb.GridHelpers.grid_id(view, "api-key-table")

    names = fn ->
      Enum.map(IxwayWeb.GridHelpers.page_rows(view, "api-key-table"), & &1["name"])
    end

    Masu.Test.sort(view, grid, {"name", :asc})
    assert [first, second] = names.()
    assert first =~ "alpha key"
    assert second =~ "bravo key"

    Masu.Test.sort(view, grid, {"name", :desc})
    assert [first, _second] = names.()
    assert first =~ "bravo key"
  end

  test "never-expiring platform keys show a warning and can return to a dated expiry", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=platform")
    refute has_element?(view, "#platform-expiry-warning")
    assert calendar_config(view, "platform-expiry")["required"] == true
    params = Map.put(platform_params(ctx), :never_expires, "true")
    view |> form("#platform-key-form", platform: params) |> render_change()
    assert has_element?(view, "#platform-expiry-warning[role='status']", "no automatic expiry")
    assert calendar_config(view, "platform-expiry")["disabled"] == true
    assert Map.get(calendar_config(view, "platform-expiry"), "required", false) == false
    view |> form("#platform-key-form", platform: %{never_expires: "true"}) |> render_submit()
    assert scope = Automation.authenticate(minted_token(view))
    key = Repo.get!(Automation.Identity, scope.actor_id)
    assert is_nil(key.expires_at)
    assert has_element?(view, key_row(key.id), "Never expires")
    render_hook(view, "edit", %{id: key.id})
    assert has_element?(view, "#edit-platform-never-expires[checked]")
    assert has_element?(view, "#edit-platform-expiry-warning")

    dated =
      key
      |> Map.take([:name, :actions, :project_ids, :global])
      |> Map.merge(%{never_expires: "false", expires_at: platform_params(ctx).expires_at})

    view |> form("#key-edit-form", key: %{never_expires: "false"}) |> render_change()
    refute has_element?(view, "#edit-platform-expiry-warning")
    assert calendar_config(view, "edit-platform-expiry")["required"] == true
    assert Map.get(calendar_config(view, "edit-platform-expiry"), "disabled", false) == false
    render_submit(view, "save", %{"key" => dated})
    dated_key = Repo.get!(Automation.Identity, key.id)
    assert %DateTime{} = dated_key.expires_at
    assert is_nil(Access.current(scope))
    render_hook(view, "edit", %{id: key.id})
    view |> form("#key-edit-form", key: %{never_expires: "true"}) |> render_change()
    assert has_element?(view, "#edit-platform-expiry-warning")
    view |> form("#key-edit-form", key: %{never_expires: "true"}) |> render_submit()
    assert is_nil(Repo.get!(Automation.Identity, key.id).expires_at)
  end

  test "never-expiring inference keys retain their choice through rotation and editing", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys")
    refute has_element?(view, "#inference-expiry-warning")
    params = Map.put(inference_params(ctx, ctx.owner.id), :never_expires, "true")
    view |> form("#inference-key-form", inference: params) |> render_change()
    assert has_element?(view, "#inference-expiry-warning", "no automatic expiry")
    assert calendar_config(view, "inference-expiry")["disabled"] == true
    view |> form("#inference-key-form", inference: %{never_expires: "true"}) |> render_submit()
    token = minted_token(view)
    assert {:ok, key} = Keys.authenticate(token)
    assert is_nil(key.expires_at)
    assert is_nil(Repo.get!(Key, key.id).expires_at)
    assert has_element?(view, key_row(key.id), "Never expires")
    render_hook(view, "rotate", %{id: key.id, revision: to_string(key.credential_version)})
    view |> element("#key-lifecycle-confirm") |> render_click()
    assert {:ok, rotated} = Keys.authenticate(minted_token(view))
    assert is_nil(rotated.expires_at)
    assert Keys.authenticate(token) == :error
    original_creation = DateTime.utc_now(:second) |> DateTime.add(-31, :day)
    Repo.update_all(from(k in Key, where: k.id == ^key.id), set: [inserted_at: original_creation])
    Keys.refresh_key(key.id)
    render_hook(view, "refresh", %{})
    render_hook(view, "edit", %{id: key.id})
    assert has_element?(view, "#edit-inference-never-expires[checked]")
    assert has_element?(view, "#edit-inference-expiry-warning")

    dated = %{
      never_expires: "false",
      expires_at:
        DateTime.utc_now(:second)
        |> DateTime.add(3_600)
        |> DateTime.to_naive()
        |> NaiveDateTime.to_iso8601()
    }

    view |> form("#key-edit-form", key: %{never_expires: "false"}) |> render_change()
    refute has_element?(view, "#edit-inference-expiry-warning")
    render_submit(view, "save", %{"key" => dated})
    dated_key = Repo.get!(Key, key.id)
    assert %DateTime{} = dated_key.expires_at
    assert dated_key.inserted_at == original_creation
    render_hook(view, "edit", %{id: key.id})
    view |> form("#key-edit-form", key: %{never_expires: "true"}) |> render_submit()
    assert is_nil(Repo.get!(Key, key.id).expires_at)
  end

  test "never-expire selection cannot bypass authority or turn malformed input into a key", ctx do
    {:ok, member_view, _} = live(log_in_user(build_conn(), ctx.member), ~p"/me/keys")
    assert has_element?(member_view, "#inference-never-expires[disabled]")
    before = Repo.aggregate(Key, :count)
    forged = inference_params(ctx, ctx.member.id) |> Map.put(:never_expires, "true")

    render_hook(member_view, "create_inference", %{
      "inference" => Map.new(forged, fn {k, v} -> {to_string(k), v} end)
    })

    assert Repo.aggregate(Key, :count) == before
    refute has_element?(member_view, "#keys-minted")
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=platform")
    before = Repo.aggregate(Automation.Identity, :count)

    for value <- ["sometimes", "", ["true"], %{"checked" => true}] do
      forged = platform_params(ctx) |> Map.put(:never_expires, value)

      render_hook(view, "create_platform", %{
        "platform" => Map.new(forged, fn {k, v} -> {to_string(k), v} end)
      })

      assert Repo.aggregate(Automation.Identity, :count) == before
      refute has_element?(view, "#keys-minted")
    end

    view
    |> form("#platform-key-form", platform: Map.put(platform_params(ctx), :expires_at, ""))
    |> render_submit()

    assert Repo.aggregate(Automation.Identity, :count) == before
  end

  test "expired assurance keeps lists and filters usable but refuses forged writes and clears tokens",
       ctx do
    ctx = %{ctx | conn: log_in_user(ctx.conn, set_password(ctx.owner))}
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=platform")
    view |> form("#platform-key-form", platform: platform_params(ctx)) |> render_submit()
    token = minted_token(view)
    expire_authentication(ctx.conn)
    send(view.pid, :authorization_refresh)
    assert has_element?(view, "#keys-reauthenticate")

    assert has_element?(
             view,
             ~s(#keys-unlock[href="/users/log-in?return_to=%2Fme%2Fkeys%3Ftype%3Dplatform"])
           )

    assert has_element?(view, "#platform-key-form button[disabled]")
    refute has_element?(view, "#keys-minted")
    refute render(view) =~ token
    assert Process.alive?(view.pid)
    before = Repo.aggregate(Automation.Identity, :count)

    render_hook(view, "create_platform", %{
      "platform" => platform_params(ctx) |> Map.new(fn {k, v} -> {to_string(k), v} end)
    })

    assert Repo.aggregate(Automation.Identity, :count) == before
    assert has_element?(view, "#keys-error", "recent authentication")
    view |> form("#api-key-filter", filter: %{query: "missing"}) |> render_change()
    assert has_element?(view, "#api-keys-inventory", "No matching keys")
  end

  test "members can manage their own keys but cannot issue for a neighbor or mint platform credentials",
       ctx do
    {:ok, _neighbor, _} =
      Keys.create_key(Access.scope(ctx.owner), %{name: "Neighbor key", project_id: ctx.project.id})

    {:ok, mine, token} =
      Keys.create_key(Access.scope(ctx.member), %{name: "My key", project_id: ctx.project.id})

    {:ok, view, _} = live(log_in_user(build_conn(), ctx.member), ~p"/me/keys")
    assert has_element?(view, key_row(mine.id))
    refute render(view) =~ "Neighbor key"
    refute has_element?(view, "option[value='service']")
    before = Repo.aggregate(Key, :count)

    render_hook(view, "create_inference", %{
      "inference" => %{
        "name" => unique_name(),
        "project_id" => ctx.project.id,
        "custody_kind" => "personal",
        "owner_user_id" => ctx.owner.id
      }
    })

    assert Repo.aggregate(Key, :count) == before
    render_hook(view, "rotate", %{id: mine.id, revision: to_string(mine.credential_version)})
    view |> element("#key-lifecycle-confirm") |> render_click()
    assert Keys.authenticate(token) == :error
    assert {:ok, _} = Keys.authenticate(minted_token(view))
    view |> element("#keys-platform-tab") |> render_click()
    assert has_element?(view, "#platform-unavailable")
    refute has_element?(view, "#platform-key-form")
    before_platform = Repo.aggregate(Automation.Identity, :count)

    render_hook(view, "create_platform", %{
      "platform" => platform_params(ctx) |> Map.new(fn {k, v} -> {to_string(k), v} end)
    })

    assert Repo.aggregate(Automation.Identity, :count) == before_platform
  end

  test "stale versions and malformed payloads cannot mutate or leak tokens", ctx do
    {:ok, key, _} =
      Keys.create_key(Access.scope(ctx.owner), %{name: unique_name(), project_id: ctx.project.id})

    {:ok, view, _} = live(ctx.conn, ~p"/me/keys")
    render_hook(view, "rotate", %{id: key.id, revision: to_string(key.credential_version - 1)})
    assert has_element?(view, "#keys-error", "changed since")
    refute has_element?(view, "#keys-minted")
    before = Repo.aggregate(Key, :count)

    for payload <- [%{"name" => ["nested"]}, %{"project_id" => %{"id" => ctx.project.id}}] do
      render_hook(view, "create_inference", %{"inference" => payload})
      assert Repo.aggregate(Key, :count) == before
      assert Process.alive?(view.pid)
    end

    assert Repo.get!(Key, key.id).credential_version == key.credential_version
  end

  test "another browser's key rotation or revocation clears an obsolete one-time token", ctx do
    for type <- ["inference", "platform"] do
      path = if type == "platform", do: "/me/keys?type=platform", else: "/me/keys"
      {:ok, view, _} = live(ctx.conn, path)

      if type == "platform" do
        view |> form("#platform-key-form", platform: platform_params(ctx)) |> render_submit()
      else
        view
        |> form("#inference-key-form", inference: inference_params(ctx, ctx.owner.id))
        |> render_submit()
      end

      token = minted_token(view)
      scope = Access.scope(ctx.owner)

      if type == "platform" do
        actor = Automation.authenticate(token)
        key = Enum.find(Automation.list_keys(scope), &(&1.id == actor.actor_id))
        assert {:ok, _, _} = Automation.rotate_key(scope, key.id, key.revision)
        send(view.pid, {:platform_keys_changed, key.id})
      else
        assert {:ok, key} = Keys.authenticate(token)
        assert {:ok, _} = Keys.revoke_key(scope, key.name, key.credential_version)
        send(view.pid, {:key_updated, key.id, key.credential_version + 1})
      end

      refute has_element?(view, "#keys-minted")
      refute render(view) =~ token
      assert Process.alive?(view.pid)
    end
  end

  describe "the capture-off note" do
    # New keys start with capture on. Unticking it in the collapsed
    # section would otherwise mint a key whose traffic never becomes
    # conversations with nothing saying so.
    setup do
      on_exit(fn -> SettingsCache.delete("gateway.raw_capture") end)
    end

    test "names what a no-capture key loses while instance capture is on", ctx do
      {:ok, _} = Settings.put("gateway.raw_capture", true)
      {:ok, view, _} = live(log_in_user(build_conn(), ctx.member), ~p"/me/keys")

      assert has_element?(view, "#inference-capture[checked]")
      refute has_element?(view, "#inference-capture-off-note")
      refute has_element?(view, "#inference-instance-capture-off")

      view
      |> form("#inference-key-form", inference: %{raw_capture: "false"})
      |> render_change()

      assert has_element?(view, "#inference-capture-off-note", "conversations")
      assert has_element?(view, ~s(#inference-capture-off-note a[href$="#capture-off"]))
    end

    # An upgraded installation can keep instance capture off while every key
    # it mints starts ticked; the tick alone reads as "this key captures".
    test "says instance capture is off, ticked or not, since the key flag changes nothing",
         ctx do
      {:ok, _} = Settings.put("gateway.raw_capture", false)
      {:ok, view, _} = live(log_in_user(build_conn(), ctx.member), ~p"/me/keys")

      assert has_element?(view, "#inference-capture[checked]")
      assert has_element?(view, "#inference-instance-capture-off", "Instance capture is off")

      assert has_element?(
               view,
               ~s(#inference-instance-capture-off a[href$="#setting-gateway-raw_capture"])
             )

      view
      |> form("#inference-key-form", inference: %{raw_capture: "false"})
      |> render_change()

      assert has_element?(view, "#inference-instance-capture-off")
      refute has_element?(view, "#inference-capture-off-note")
    end
  end

  defp unique_name, do: "ui-key-#{System.unique_integer([:positive])}"

  defp inference_params(ctx, owner),
    do: %{
      name: unique_name(),
      project_id: ctx.project.id,
      custody_kind: "personal",
      owner_user_id: owner,
      raw_capture: "false"
    }

  defp platform_params(ctx),
    do: %{
      name: unique_name(),
      actions: ["query_read", "aggregate_read"],
      project_ids: [ctx.project.id],
      global: "false",
      expires_at:
        ctx
        |> Map.get(:expiry, DateTime.add(DateTime.utc_now(:second), 30, :day))
        |> DateTime.to_naive()
        |> NaiveDateTime.to_iso8601()
    }

  defp minted_token(view),
    do:
      view
      |> element("#api-key-token-value")
      |> render()
      |> TreeDOM.normalize_to_tree()
      |> TreeDOM.to_text()
      |> String.trim()

  defp expire_authentication(conn) do
    {user, _} = Ixway.Accounts.get_user_by_session_token(get_session(conn, :user_token))

    Repo.update_all(from(t in UserToken, where: t.id == ^user.auth_session_id),
      set: [
        authenticated_method: "magic_link",
        mfa_verified_at: nil
      ]
    )
  end

  # Koyomi's native children are ignored by LiveView; current constraints
  # travel in data-config, then the browser hook updates those children.
  defp calendar_config(view, id) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{id}")
    |> LazyHTML.attribute("data-config")
    |> hd()
    |> Jason.decode!()
  end

  defp key_row(id), do: "#api-key-table .masu-row:has(#api-key-table-row-#{id})"
end
