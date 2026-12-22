defmodule IxwayWeb.CodexReconnectLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.UserToken
  alias Ixway.Codex.{Account, Accounts, Event}
  alias Ixway.CodexAccountFixture
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Operator.{Connections, Settings, SettingsCache}
  alias Ixway.Repo
  alias IxwayWeb.UserAuth

  setup :register_and_log_in_user

  setup do
    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Registry.reload()
    end)

    {:ok, key, _} = Keys.create_key(%{name: "reconnect-consumer"})
    identity = Ecto.UUID.generate()
    attrs = CodexAccountFixture.attrs(identity, key.id, System.system_time(:second) + 3600)
    {:ok, account} = Accounts.import(attrs)

    Repo.get!(Account, account.id)
    |> Ecto.Changeset.change(state: "reauth_required", checked_at: nil)
    |> Repo.update!()

    %{account: account, attrs: attrs, identity: identity, key: key}
  end

  test "an existing account has guided sign-in and a folded file-import fallback",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/configure/providers")
    view |> element("#codex-account-#{ctx.account.id}-reconnect") |> render_click()
    assert_patch(view, target(ctx.account.id))

    assert has_element?(view, ~s(#managed-subscriptions[open][data-open-key="#{ctx.account.id}"]))
    assert has_element?(view, "#codex-device-start:not([disabled])", "Sign in to ChatGPT")
    assert has_element?(view, "#codex-advanced-import:not([open])")
    assert has_element?(view, "#codex-auth-instructions:not([open])")
    assert has_element?(view, "#codex-reconnect-summary", "same ChatGPT account")
    assert has_element?(view, "#codex-reconnect-summary", ctx.identity)
    assert has_element?(view, "#codex-fresh-login-browser-value", "mktemp -d")
    assert has_element?(view, "#codex-fresh-login-browser-value", "CODEX_HOME=")

    assert has_element?(
             view,
             "#codex-fresh-login-browser-value",
             ~s(cli_auth_credentials_store="file")
           )

    assert has_element?(view, "#codex-fresh-login-device-value", "login --device-auth")
    refute has_element?(view, "#codex-import-form input[name='codex[label]']")
    refute has_element?(view, "#codex-import-form input[name='codex[models][]']")
    refute has_element?(view, "#codex-import-form input[name='codex[key_ids][]']")
    refute has_element?(view, "#codex-login-save")
    assert has_element?(view, "#codex-import-form input[type=file]:not([disabled])")
    refute has_element?(view, "#codex-upload-reauthenticate")

    assert has_element?(
             view,
             "details#codex-advanced-import > summary#codex-auth-help[title]"
           )

    refute has_element?(view, "#codex-next-step-#{ctx.account.id}")
  end

  test "reconnect preserves the actual attached backend, keys and account policy", ctx do
    assert {:ok, _} = Connections.attach_backend(Accounts.backend(ctx.account), ctx.user.id)
    topology = Settings.value!("gateway.topology")
    key = Repo.get!(Ixway.Gateway.Key, ctx.key.id)
    before = Repo.get!(Account, ctx.account.id)
    {:ok, view, _} = live(ctx.conn, target(ctx.account.id))
    fresh = fresh_credentials(ctx.attrs)
    uploaded = upload(view, fresh)
    assert_secret_free(uploaded, fresh)

    html =
      view |> form("#codex-import-form", codex: %{ownership_confirmed: true}) |> render_submit()

    assert html =~ "ChatGPT login replaced"
    assert_secret_free(html, fresh)
    current = Repo.get!(Account, ctx.account.id)
    assert current.id == before.id
    assert current.provider_account_id == before.provider_account_id
    assert current.label == before.label
    assert current.policy == before.policy
    assert current.state == "pending"
    assert current.checked_at == nil
    assert current.revision == before.revision + 1
    assert current.credentials != before.credentials
    assert Settings.value!("gateway.topology") == topology
    assert Repo.get!(Ixway.Gateway.Key, ctx.key.id) == key

    assert has_element?(
             view,
             "#codex-account-#{ctx.account.id}-state",
             "Waiting for a quota check"
           )
  end

  test "forged reconnect parameters cannot rename, broaden policy or select another account",
       ctx do
    {:ok, other} =
      Accounts.import(
        CodexAccountFixture.attrs(
          Ecto.UUID.generate(),
          ctx.key.id,
          System.system_time(:second) + 3600
        )
      )

    other_before = Repo.get!(Account, other.id)
    before = Repo.get!(Account, ctx.account.id)
    {:ok, view, _} = live(ctx.conn, target(ctx.account.id))
    upload(view, fresh_credentials(ctx.attrs))

    render_hook(view, "import_codex", %{
      "codex" => %{
        "id" => other.id,
        "label" => "forged rename",
        "models" => ["new-unauthorized-model"],
        "key_ids" => [Ecto.UUID.generate()],
        "expected_revision" => 999,
        "ownership_confirmed" => true
      }
    })

    current = Repo.get!(Account, ctx.account.id)
    assert current.revision == before.revision + 1
    assert current.label == before.label
    assert current.policy == before.policy
    assert Repo.get!(Account, other.id) == other_before
  end

  test "wrong-account and expired uploads are refused before retaining a usable credential",
       ctx do
    before = Repo.get!(Account, ctx.account.id)
    {:ok, view, _} = live(ctx.conn, target(ctx.account.id))

    for {identity, expiry, message} <- [
          {Ecto.UUID.generate(), System.system_time(:second) + 3600, "different ChatGPT account"},
          {ctx.identity, System.system_time(:second) - 1, "expired or is about to expire"}
        ] do
      file = CodexAccountFixture.attrs(identity, ctx.key.id, expiry)["credentials"]
      html = upload(view, file)
      assert has_element?(view, "#codex-login-preview", message)
      refute has_element?(view, "#codex-login-save")
      assert_secret_free(html, file)
      render_hook(view, "import_codex", %{"codex" => %{"ownership_confirmed" => true}})
      assert Repo.get!(Account, ctx.account.id) == before
    end
  end

  test "an unchanged failed login is refused without replacing stored credentials or events",
       ctx do
    before = Repo.get!(Account, ctx.account.id)
    events = Repo.aggregate(Event, :count)
    {:ok, view, _} = live(ctx.conn, target(ctx.account.id))
    upload(view, ctx.attrs["credentials"])

    html =
      view |> form("#codex-import-form", codex: %{ownership_confirmed: true}) |> render_submit()

    assert html =~ "old login cannot restore"
    assert Repo.get!(Account, ctx.account.id) == before
    assert Repo.aggregate(Event, :count) == events
    refute has_element?(view, "#codex-login-save")
  end

  test "a concurrent account change requires reopening reconnect without overwriting it", ctx do
    {:ok, view, _} = live(ctx.conn, target(ctx.account.id))
    upload(view, fresh_credentials(ctx.attrs))
    policy = Map.put(ctx.account.policy, "foreground_reserve_percent", 37)
    assert {:ok, _} = Accounts.update_policy(ctx.account.id, policy)
    before = Repo.get!(Account, ctx.account.id)

    html =
      view |> form("#codex-import-form", codex: %{ownership_confirmed: true}) |> render_submit()

    assert html =~ "changed while you were reconnecting"
    assert Repo.get!(Account, ctx.account.id) == before
    refute has_element?(view, "#codex-login-save")

    view |> element("#codex-account-#{ctx.account.id}-reconnect") |> render_click()
    upload(view, fresh_credentials(ctx.attrs))
    view |> form("#codex-import-form", codex: %{ownership_confirmed: true}) |> render_submit()
    assert Repo.get!(Account, ctx.account.id).policy == policy
    assert Repo.get!(Account, ctx.account.id).revision == before.revision + 1
  end

  test "an unenrolled password user signed in by magic link can read reconnect but cannot save",
       ctx do
    user = Ixway.AccountsFixtures.set_password(ctx.user)
    conn = log_in_user(ctx.conn, user)
    {:ok, view, _} = live(conn, target(ctx.account.id))
    upload(view, fresh_credentials(ctx.attrs))
    before = Repo.get!(Account, ctx.account.id)
    token = get_session(conn, :user_token)

    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )

    render_hook(view, "import_codex", %{"codex" => %{"ownership_confirmed" => true}})
    assert Repo.get!(Account, ctx.account.id) == before
    assert has_element?(view, "#settings-reauthenticate")
    assert has_element?(view, "#codex-reconnect-summary")
    refute has_element?(view, "#codex-login-save")

    assert has_element?(
             view,
             "#settings-reauthenticate a[href='#{UserAuth.login_path(target(ctx.account.id))}']"
           )

    assert has_element?(
             view,
             "#settings-reauthenticate a[href='#{UserAuth.security_path(target(ctx.account.id))}']"
           )

    refute has_element?(view, "#codex-device-reauthenticate")

    assert has_element?(
             view,
             "#codex-import-form input[type=file][disabled][aria-describedby=settings-reauthenticate]"
           )

    assert has_element?(view, "#codex-device-start[disabled]")
    assert Process.alive?(view.pid)

    {:ok, login, _} = live(conn, UserAuth.login_path(target(ctx.account.id)))
    assert has_element?(login, "#reauth-explanation", "Authenticator setup is optional")
    assert has_element?(login, "#reauth-return", "Continue reconnecting ChatGPT")

    assert has_element?(
             login,
             "#login_form_password_return_to[value='#{target(ctx.account.id)}']"
           )
  end

  test "canceling and selecting an existing import target never carries the old file forward",
       ctx do
    {:ok, view, _} = live(ctx.conn, target(ctx.account.id))
    upload(view, fresh_credentials(ctx.attrs))
    view |> element("#codex-reconnect-cancel") |> render_click()
    assert_patch(view, "/configure/providers")
    refute has_element?(view, "#codex-reconnect-summary")
    refute has_element?(view, "#codex-login-save")

    view |> element("#codex-account-#{ctx.account.id}-reconnect") |> render_click()
    assert_patch(view, target(ctx.account.id))
    assert has_element?(view, "#codex-reconnect-summary")
    refute has_element?(view, "#codex-login-save")
  end

  defp target(id), do: "/configure/providers?codex_account=" <> id

  defp fresh_credentials(attrs),
    do:
      put_in(
        attrs["credentials"],
        ["tokens", "refresh_token"],
        "new-synthetic-" <> Ecto.UUID.generate()
      )

  defp upload(view, credentials) do
    view
    |> file_input("#codex-import-form", :codex_auth, [
      %{name: "auth.json", content: Jason.encode!(credentials), type: "application/json"}
    ])
    |> render_upload("auth.json")
  end

  defp assert_secret_free(html, file) do
    refute html =~ file["tokens"]["access_token"]
    refute html =~ file["tokens"]["refresh_token"]
  end
end
