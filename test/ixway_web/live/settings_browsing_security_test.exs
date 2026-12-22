defmodule IxwayWeb.SettingsBrowsingSecurityTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.{AccessAudit, MFA, Scope, User, UserToken}
  alias Ixway.Batches.Cipher
  alias Ixway.Codex.{Account, Event}
  alias Ixway.Gateway.{Key, Keys}

  alias Ixway.Operator.{
    Secret,
    SecretChange,
    Secrets,
    Setting,
    SettingChange,
    SettingRevision,
    Settings,
    SettingsCache
  }

  alias Ixway.Pricing.PriceRow
  alias IxwayWeb.{GridHelpers, UserAuth}
  alias Phoenix.LiveViewTest.TreeDOM

  @setting "query.prose_visible"
  @codex_account "11111111-1111-4111-8111-111111111111"
  @mutation_schemas [
    Key,
    PriceRow,
    Setting,
    SettingRevision,
    SettingChange,
    Secret,
    SecretChange,
    Account,
    Event
  ]

  setup :browser_fixture

  defp browser_fixture(%{managed: true, conn: conn}) do
    {_, _, binding} = Ixway.OIDCFixtures.external_user_fixture()
    {token, _} = Ixway.OIDCFixtures.external_session_fixture(binding)
    %{conn: init_test_session(conn, %{user_token: token})}
  end

  defp browser_fixture(_context) do
    cached = :ets.lookup(SettingsCache.table(), @setting)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), @setting)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    assert {:ok, _} = Settings.put(@setting, true)
    %{owner: user_fixture(%{role: "owner"})}
  end

  test "global configuration warnings follow the originating area's read access", %{conn: conn} do
    invalid_env("IXWAY_TAIL_MAX_EVENTS", "invalid-event-limit")

    finance = log_in_user(conn, user_fixture(%{role: "finance"}))

    for path <- ["/configure/pricing", "/configure/setup"] do
      {:ok, view, html} = live(finance, path)
      refute has_element?(view, "#invalid-tail-max_events")
      refute html =~ "invalid-event-limit"
    end

    operator = log_in_user(conn, user_fixture(%{role: "operator"}))
    {:ok, setup, _} = live(operator, "/configure/setup")
    assert has_element?(setup, "#invalid-tail-max_events", "invalid-event-limit")
  end

  @tag :managed
  test "managed configuration warnings omit host-hidden settings", %{conn: conn} do
    invalid_env("IXWAY_TAIL_MAX_EVENTS", "hidden-event-limit")
    invalid_env("IXWAY_QUERY_PROSE_VISIBLE", "invalid-prose-setting")

    {:ok, view, html} = live(conn, "/configure/setup")
    assert has_element?(view, "#invalid-query-prose_visible", "invalid-prose-setting")
    refute has_element?(view, "#invalid-tail-max_events")
    refute html =~ "hidden-event-limit"
  end

  defp invalid_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  test "a stale owner can browse settings sections and search without being sent to login", ctx do
    conn = stale_login(ctx.conn, ctx.owner)
    {:ok, view, _} = live(conn, ~p"/configure/providers")

    assert has_element?(view, "#settings-reauthenticate", "Sign in again")
    assert has_element?(view, "#settings-reauthenticate", "Authenticator setup is optional")

    assert has_element?(
             view,
             ~s(#settings-reauthenticate a[href="#{UserAuth.login_path("/configure/providers")}"])
           )

    assert has_element?(view, "#search-ask-open")

    for {path, content} <- [
          {"/configure/data", "#setting-query-prose_visible"},
          {"/configure/instance?tab=topology", "#setting-history"},
          {"/configure/instance", "#setting-tail-max_events"}
        ] do
      render_patch(view, path)
      assert has_element?(view, content)
      assert has_element?(view, "#settings-reauthenticate")
    end

    assert "/configure/data#setting-query-prose_visible" in palette_paths(view, "prose")
    assert Process.alive?(view.pid)
  end

  test "a real magic-link owner can browse without gaining strict write assurance", ctx do
    magic = extract_user_token(&Accounts.deliver_login_instructions(ctx.owner, &1))
    conn = post(ctx.conn, ~p"/users/log-in", %{"user" => %{"token" => magic}})
    {current, _} = Accounts.get_user_by_session_token(get_session(conn, :user_token))

    assert current.authenticated_method == "magic_link"
    assert is_nil(current.totp_secret)
    refute Access.allowed?(Scope.for_user(current), :operator_manage)
    {:ok, view, _} = live(conn, ~p"/configure/data")
    assert has_element?(view, "#settings-reauthenticate")
    assert has_element?(view, "#settings-reauthenticate", "Set a password")
    assert has_element?(view, "#settings-reauthenticate", "Authenticator setup is optional")

    assert has_element?(
             view,
             "#settings-account-security[href='/users/security?return_to=%2Fconfigure%2Fdata']"
           )

    assert_disabled(view, "#setting-query-prose_visible")
    before = mutation_snapshot()

    render_hook(view, "save_setting", %{
      "setting" => %{
        "key" => @setting,
        "value" => "false",
        "revision" => to_string(Settings.revision(@setting))
      }
    })

    assert mutation_snapshot() == before
    assert Settings.value!(@setting)
    assert Process.alive?(view.pid)
  end

  test "stale key inventory filters and pagination remain usable while mutations are disabled",
       ctx do
    for index <- 1..26 do
      assert {:ok, _, _} = Keys.create_key(%{name: "browse-key-#{index}"})
    end

    {:ok, archived, _} = Keys.create_key(%{name: "browse-archived"})
    {:ok, _} = Keys.revoke_key(archived.name)
    conn = stale_login(ctx.conn, ctx.owner)
    {:ok, secrets, _} = live(conn, ~p"/configure/access?tab=secrets")
    assert has_element?(secrets, "#secret-add[disabled]")
    {:ok, secrets, _} = live(conn, ~p"/configure/access?tab=secrets&secret=new")
    assert_disabled(secrets, "#secret-form")

    {:ok, minting, _} = live(conn, ~p"/configure/access?tab=credentials&new=key")
    assert_disabled(minting, "#mint-key-form")

    {:ok, view, _} = live(conn, ~p"/configure/access?tab=credentials")

    assert has_element?(view, "#key-add[disabled]")
    refute has_element?(view, "#key-status-filter select[disabled]")
    refute has_element?(view, "#settings-keys-table-pager-size[disabled]")
    assert key_rows(view) == 25

    Masu.Test.page(view, GridHelpers.grid_id(view, "settings-keys"), 2)
    assert length(GridHelpers.page_rows(view, "settings-keys")) == 1

    view |> form("#settings-keys-table-pager-size-form", per_page: "50") |> render_change()
    assert key_rows(view) == 26

    view |> form("#key-status-filter", key_filter: %{status: ["revoked"]}) |> render_change()
    assert_patch(view, "/configure/access?keys=revoked&tab=credentials")
    assert key_rows(view) == 1
    assert has_element?(view, "#settings-keys", archived.name)
    refute has_element?(view, "#key-#{archived.id}-menu-revoke")
    assert Repo.get!(Key, archived.id).status == "revoked"
    assert Process.alive?(view.pid)
  end

  test "forged stale writes cannot mutate checked contexts or legacy price and Codex commands",
       ctx do
    {:ok, key, _} = Keys.create_key(%{name: "unchanged-existing-key"})
    account = codex_account!(key)

    secret_name = "unchanged-existing-secret"

    secret =
      Secrets.encrypt(secret_name, "provider", "synthetic-existing-credential")
      |> Map.merge(%{name: secret_name, purpose: "provider"})
      |> then(&Repo.insert!(struct!(Secret, &1)))

    {:ok, view, _} = live(stale_login(ctx.conn, ctx.owner), ~p"/configure/instance")
    before = mutation_snapshot()
    before_audits = permitted_audits()

    writes = [
      {"mint", %{"key" => %{"name" => "must-not-be-minted", "scope" => "unrestricted"}}},
      {"revoke", %{"name" => key.name}},
      {"save_setting",
       %{
         "setting" => %{
           "key" => @setting,
           "value" => "false",
           "revision" => to_string(Settings.revision(@setting))
         }
       }},
      {"reset_setting",
       %{"key" => @setting, "revision" => to_string(Settings.revision(@setting))}},
      {"add_price",
       %{
         "price" => %{
           "pattern" => "security/unchanged-price",
           "usage_type" => "input",
           "usd_per_million" => "2.50",
           "provenance" => "override",
           "source_ref" => "settings-security-regression"
         }
       }},
      {"save_secret",
       %{
         "secret" => %{
           "name" => "must-not-be-stored",
           "purpose" => "provider",
           "credential" => "synthetic-credential"
         }
       }},
      {"delete_secret", %{"name" => secret.name}},
      {"codex_transition", %{"id" => account.id, "action" => "pause"}},
      {"codex_policy",
       %{
         "account" => %{
           "id" => account.id,
           "models" => ["gpt-6-sol"],
           "key_ids" => [key.id]
         }
       }}
    ]

    for {event, params} <- writes do
      # Hook events reach the server even though the corresponding native
      # control is disabled; the security boundary is the current locked gate.
      render_hook(view, event, params)
      assert mutation_snapshot() == before, "stale #{event} changed stored state"
      assert permitted_audits() == before_audits
      assert has_element?(view, "#settings-reauthenticate")
      refute has_element?(view, "#minted-token")
      assert Process.alive?(view.pid)
    end

    assert Settings.value!(@setting)
    assert Repo.get!(Key, key.id).status == "active"
    assert Repo.get!(Account, account.id).state == "active"
  end

  test "forged stale credential and vault writes on Access are refused by their contexts", ctx do
    {:ok, key, _} = Keys.create_key(%{name: "unchanged-access-key"})
    secret_name = "unchanged-access-secret"

    secret =
      Secrets.encrypt(secret_name, "provider", "synthetic-existing-credential")
      |> Map.merge(%{name: secret_name, purpose: "provider"})
      |> then(&Repo.insert!(struct!(Secret, &1)))

    {:ok, view, _} = live(stale_login(ctx.conn, ctx.owner), ~p"/configure/access?tab=credentials")
    before = mutation_snapshot()
    before_audits = permitted_audits()

    for {event, params} <- [
          {"mint", %{"key" => %{"name" => "must-not-be-minted", "scope" => "unrestricted"}}},
          {"revoke", %{"name" => key.name}},
          {"update_key_routing",
           %{"routing" => %{"name" => key.name, "revision" => "1", "scope" => "unrestricted"}}},
          {"save_secret",
           %{
             "secret" => %{
               "name" => "must-not-be-stored",
               "purpose" => "provider",
               "credential" => "synthetic-credential"
             }
           }},
          {"delete_secret", %{"name" => secret.name}}
        ] do
      render_hook(view, event, params)
      assert mutation_snapshot() == before, "stale #{event} changed stored state"
      assert permitted_audits() == before_audits
      refute has_element?(view, "#minted-token")
      assert Process.alive?(view.pid)
    end

    assert Repo.get!(Key, key.id).status == "active"
  end

  test "authentication expiry clears an issued token on Access without closing it", ctx do
    conn = log_in_user(ctx.conn, ctx.owner)
    {:ok, view, _} = live(conn, ~p"/configure/access?tab=credentials&new=key")

    html =
      view
      |> form("#mint-key-form", key: %{name: "issued-before-expiry", scope: "unrestricted"})
      |> render_submit()

    assert [token] = Regex.run(~r/ixk_[A-Za-z0-9_\-]+/, html)
    assert has_element?(view, "#minted-token-secret-value", token)

    expire_session(get_session(conn, :user_token))
    send(view.pid, :authorization_refresh)

    assert is_nil(:sys.get_state(view.pid).socket.assigns.minted)
    refute has_element?(view, "#minted-token")
    refute render(view) =~ token
    assert Repo.get_by!(Key, name: "issued-before-expiry").status == "active"
    assert Process.alive?(view.pid)
  end

  test "authentication expiry clears an uploaded credential without closing settings",
       ctx do
    conn = log_in_user(ctx.conn, ctx.owner)
    {:ok, view, _} = live(conn, ~p"/configure/providers?new=chatgpt")

    upload =
      file_input(view, "#codex-import-form", :codex_auth, [
        %{name: "auth.json", content: Jason.encode!(codex_login_file()), type: "application/json"}
      ])

    render_upload(upload, "auth.json")
    assert :sys.get_state(view.pid).socket.assigns.codex_import.credentials

    expire_session(get_session(conn, :user_token))
    send(view.pid, :authorization_refresh)
    assigns = :sys.get_state(view.pid).socket.assigns

    assert is_nil(assigns.codex_import)
    assert has_element?(view, "#settings-reauthenticate")
    assert Process.alive?(view.pid)
  end

  test "an upload started before session expiry cannot retain its credential when it finishes",
       ctx do
    conn = log_in_user(ctx.conn, ctx.owner)
    {:ok, view, _} = live(conn, ~p"/configure/providers?new=chatgpt")

    upload =
      file_input(view, "#codex-import-form", :codex_auth, [
        %{name: "auth.json", content: Jason.encode!(codex_login_file()), type: "application/json"}
      ])

    # Establish the real upload channel and transfer the first chunk while
    # authentication is fresh. Completion below uses this existing channel.
    render_upload(upload, "auth.json", 49)
    expire_session(get_session(conn, :user_token))
    send(view.pid, :authorization_refresh)
    assert has_element?(view, "#codex-import-form input[type='file'][disabled]")

    # LiveViewTest normally prevents events from disabled browser controls.
    # Removing only the simulated client's attribute models an attacker using
    # DevTools to finish an in-flight upload. Server state and production
    # markup retain the disabled control and current authentication policy.
    enable_client_upload_control(view)
    render_upload(upload, "auth.json", 51)
    assigns = :sys.get_state(view.pid).socket.assigns

    assert is_nil(assigns.codex_import)
    assert has_element?(view, "#settings-reauthenticate")
    assert render(view) =~ "Sign in again before uploading a login"
    refute Repo.exists?(Account)
    assert Process.alive?(view.pid)
  end

  for {change, attrs} <- [
        {"role", %{role: "member"}},
        {"people disclosure", %{people_read: false}},
        {"content disclosure", %{content_read: false}},
        {"account status", %{status: "suspended"}}
      ] do
    @change change
    @attrs attrs

    test "current #{@change} withdrawal removes an already-open stale settings page", ctx do
      conn = stale_login(ctx.conn, ctx.owner)
      {:ok, view, _} = live(conn, ~p"/configure/data")

      ctx.owner |> Ecto.Changeset.change(@attrs) |> Repo.update!()
      send(view.pid, :authorization_refresh)

      destination =
        cond do
          @attrs[:status] == "suspended" -> "/users/log-in"
          # A member lands on Personal. An owner whose disclosure changed is
          # sent through /configure, which reopens the first area they may use.
          @attrs[:role] == "member" -> "/me"
          true -> "/configure"
        end

      assert_redirect(view, destination, 1_000)

      # A disclosure change closes the held page, but an owner configures on
      # capability (ADR-0214), so a fresh mount is admitted; a member's and a
      # suspended account's is not.
      case live(conn, ~p"/configure/data") do
        {:ok, _view, _html} -> assert destination == "/configure"
        {:error, _} -> assert destination != "/configure"
      end
    end
  end

  test "revoking the current session removes a settings page even though the owner role remains",
       ctx do
    conn = stale_login(ctx.conn, ctx.owner)
    {:ok, view, _} = live(conn, ~p"/configure/data")
    Accounts.delete_user_session_token(get_session(conn, :user_token))
    send(view.pid, :authorization_refresh)

    assert_redirect(view, ~p"/users/log-in")
    assert Repo.get!(User, ctx.owner.id).role == "owner"
    assert {:error, _} = live(conn, ~p"/configure/providers")
  end

  test "real fresh password and authenticator login still saves an ordinary native settings form",
       ctx do
    owner = set_password(ctx.owner)
    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))

    conn =
      post(ctx.conn, ~p"/users/log-in", %{
        "user" => %{
          "email" => owner.email,
          "password" => valid_user_password(),
          "totp_code" => MFA.code(secret)
        }
      })

    {current, _} = Accounts.get_user_by_session_token(get_session(conn, :user_token))
    assert Access.authorize(Scope.for_user(current), :operator_manage) == :ok
    {:ok, view, _} = live(conn, ~p"/configure/data")
    before_revision = Settings.revision(@setting)
    refute has_element?(view, "#settings-reauthenticate")
    refute has_element?(view, "#setting-query-prose_visible button[disabled]")

    view
    |> form("#setting-query-prose_visible", setting: %{value: "false"})
    |> render_submit()

    save_review(view)

    refute Settings.value!(@setting)
    assert Repo.get!(Setting, @setting).value == %{"value" => false}
    assert Settings.revision(@setting) == before_revision + 1

    assert Repo.exists?(
             from change in SettingChange,
               where:
                 change.setting_key == @setting and change.changed_by_id == ^owner.id and
                   change.source == "settings_live"
           )

    assert Process.alive?(view.pid)
  end

  defp stale_login(conn, owner) do
    conn = log_in_user(conn, set_password(owner))
    expire_session(get_session(conn, :user_token))
    conn
  end

  defp expire_session(token) do
    assert {1, _} =
             Repo.update_all(from(t in UserToken, where: t.token == ^token),
               set: [authenticated_method: "magic_link", mfa_verified_at: nil]
             )
  end

  defp assert_disabled(view, form_selector) do
    assert has_element?(view, "#{form_selector} button[disabled]") or
             has_element?(view, "fieldset[disabled] #{form_selector}") or
             has_element?(view, "#{form_selector} fieldset[disabled]")
  end

  defp key_rows(view),
    do:
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#settings-keys .masu-body .masu-row")
      |> Enum.count()

  defp enable_client_upload_control(%{proxy: {_, _, proxy}}) do
    :sys.replace_state(proxy, fn state ->
      tree = TreeDOM.walk(state.html_tree, &enable_client_upload_node/1)

      %{state | html_tree: tree, lazy_cache: %{}}
    end)
  end

  defp enable_client_upload_node({"input", attrs, children} = node) do
    if List.keyfind(attrs, "name", 0) == {"name", "codex_auth"} and
         List.keyfind(attrs, "type", 0) == {"type", "file"},
       do: {"input", List.keydelete(attrs, "disabled", 0), children},
       else: node
  end

  defp enable_client_upload_node(node), do: node

  defp mutation_snapshot,
    do: Map.new(@mutation_schemas, &{&1, &1 |> Repo.all() |> Enum.sort()})

  defp permitted_audits,
    do:
      Repo.aggregate(
        from(a in AccessAudit, where: a.outcome in ["allowed", "authorized"]),
        :count
      )

  defp codex_account!(key) do
    id = Ecto.UUID.generate()

    Repo.insert!(%Account{
      id: id,
      label: "Unchanged Codex account",
      provider_account_id: @codex_account,
      credentials: Cipher.seal(codex_login_file()["tokens"], "ixway/codex/account/" <> id),
      token_expires_at: System.system_time(:second) + 3_600,
      state: "active",
      policy: %{
        "models" => ["gpt-6-astra"],
        "key_ids" => [key.id],
        "foreground_reserve_percent" => 20,
        "scarcity_usd_per_request" => 0,
        "marginal_usd_per_request" => nil,
        "subscription_usd_per_month" => nil
      }
    })
  end

  defp codex_login_file do
    claims =
      Jason.encode!(%{
        "exp" => System.system_time(:second) + 3_600,
        "https://api.openai.com/auth" => %{
          "chatgpt_account_id" => @codex_account,
          "chatgpt_plan_type" => "pro",
          "chatgpt_user_id" => "synthetic-settings-browser-user"
        }
      })

    %{
      "auth_mode" => "chatgpt",
      "tokens" => %{
        "access_token" =>
          "synthetic." <> Base.url_encode64(claims, padding: false) <> ".signature",
        "refresh_token" => "synthetic-settings-refresh-token",
        "account_id" => @codex_account
      }
    }
  end
end
