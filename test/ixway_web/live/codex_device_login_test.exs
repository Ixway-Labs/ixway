defmodule IxwayWeb.CodexDeviceLoginTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Ecto.Query
  alias Ixway.Codex.{Account, Accounts}
  alias Ixway.Gateway.Keys
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    {:ok, key, _} = Keys.create_key(%{name: "device-login-key"})

    attrs =
      Ixway.CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        key.id,
        System.system_time(:second) + 3600
      )

    document =
      put_in(attrs["credentials"], ["tokens", "refresh_token"], "fresh-device-refresh-token")

    Application.put_env(:ixway, :codex_login_adapter, Ixway.CodexLoginAdapter)
    Application.put_env(:ixway, :codex_login_test_owner, self())
    Application.put_env(:ixway, :codex_login_test_document, document)

    on_exit(fn ->
      for key <- [:codex_login_adapter, :codex_login_test_owner, :codex_login_test_document],
          do: Application.delete_env(:ixway, key)
    end)

    %{attrs: attrs, document: document, key: key}
  end

  test "a new account authorizes on-page and requires explicit key/model policy", ctx do
    {:ok, view, _} = live(ctx.conn, "/configure/providers?new=chatgpt")
    view |> element("#codex-device-start") |> render_click()
    assert_receive {:login_helper_started, helper, _}

    Ixway.TestSync.await(view.pid, fn ->
      has_element?(view, "#codex-one-time-code-value", "TEST-CODE")
    end)

    refute has_element?(view, "#codex-login-save")
    finish_helper(helper)

    Ixway.TestSync.await(view.pid, fn ->
      has_element?(view, "#codex-login-save", "Connect account")
    end)

    assert Accounts.list() == []
    refute render(view) =~ "fresh-device-refresh-token"

    view
    |> form("#codex-import-form",
      codex: %{label: "Device account", extra_models: "gpt-test", key_ids: [ctx.key.id]}
    )
    |> render_submit()

    [account] = Accounts.list()
    assert account.policy["key_ids"] == [ctx.key.id]
    assert account.policy["models"] == ["gpt-test"]
    assert account.state == "pending"
    refute render(view) =~ ctx.document["tokens"]["access_token"]
  end

  test "reconnect saves automatically without a file picker or second consent", ctx do
    {:ok, account} = Accounts.import(ctx.attrs)

    Repo.get!(Account, account.id)
    |> Ecto.Changeset.change(state: "reauth_required")
    |> Repo.update!()

    before = Repo.get!(Account, account.id)
    {:ok, view, _} = live(ctx.conn, "/configure/providers?codex_account=" <> account.id)
    view |> element("#codex-device-start") |> render_click()
    assert_receive {:login_helper_started, helper, _}
    finish_helper(helper)

    Ixway.TestSync.await(view.pid, fn ->
      Repo.get!(Account, account.id).revision > before.revision
    end)

    saved = Repo.get!(Account, account.id)
    assert saved.policy == before.policy
    assert saved.label == before.label
    assert saved.credentials != before.credentials
    assert saved.state == "pending"
    refute has_element?(view, "#codex-login-save")
    assert render(view) =~ "ChatGPT sign-in saved"
    refute render(view) =~ "fresh-device-refresh-token"
  end

  test "a different account cannot replace the selected login", ctx do
    {:ok, account} = Accounts.import(ctx.attrs)
    before = Repo.get!(Account, account.id)

    document =
      Ixway.CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        ctx.key.id,
        System.system_time(:second) + 3600
      )["credentials"]

    Application.put_env(:ixway, :codex_login_test_document, document)
    {:ok, view, _} = live(ctx.conn, "/configure/providers?codex_account=" <> account.id)
    view |> element("#codex-device-start") |> render_click()
    assert_receive {:login_helper_started, helper, _}
    finish_helper(helper)
    Ixway.TestSync.await(view.pid, fn -> has_element?(view, "#codex-device-error") end)
    assert Repo.get!(Account, account.id).credentials == before.credentials
    assert Repo.get!(Account, account.id).revision == before.revision
  end

  test "assurance expiry during sign-in cancels the helper and cannot save", ctx do
    {:ok, view, _} = live(ctx.conn, "/configure/providers?new=chatgpt")
    view |> element("#codex-device-start") |> render_click()
    assert_receive {:login_helper_started, helper, directory}
    Ixway.TestSync.await(view.pid, fn -> has_element?(view, "#codex-device-code") end)
    token = get_session(ctx.conn, :user_token)

    Repo.update_all(from(t in Ixway.Accounts.UserToken, where: t.token == ^token),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )

    send(helper, :authorize)
    Ixway.TestSync.await(view.pid, fn -> not has_element?(view, "#codex-device-code") end)
    assert Accounts.list() == []
    refute File.exists?(directory)
    refute render(view) =~ "fresh-device-refresh-token"
    render_hook(view, "start_codex_login", %{})
    assert has_element?(view, "#codex-device-start[disabled]")
    assert Accounts.list() == []
  end

  test "reconnecting a paused account leaves it paused", ctx do
    {:ok, account} = Accounts.import(ctx.attrs)
    {:ok, account} = Accounts.transition(account.id, "pause")
    {:ok, view, _} = live(ctx.conn, "/configure/providers?codex_account=" <> account.id)
    view |> element("#codex-device-start") |> render_click()
    assert_receive {:login_helper_started, helper, _}
    finish_helper(helper)
    Ixway.TestSync.await(view.pid, fn -> render(view) =~ "This account remains paused" end)
    assert Repo.get!(Account, account.id).state == "paused"
    assert Repo.get!(Account, account.id).policy == account.policy
  end

  defp finish_helper(helper) do
    send(helper, :authorize)
    assert_receive {:login_helper_stopping, ^helper}
    send(helper, :exit)
  end
end
