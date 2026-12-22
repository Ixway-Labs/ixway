defmodule IxwayWeb.FleetBackendsDisclosureTest do
  @moduledoc """
  What Fleet → Backends tells an operator about its own connections: where
  the backend list is read from, why a discovery failed, when there is
  nothing to verify, what blocks a delete, and which rows another screen owns.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Gateway.{Capability, CodexAccounts, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  test "backend editor opens in a dialog and cancel returns to the empty tab", %{conn: conn} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view |> element("#new-provider") |> render_click()

    view |> element("#new-provider-all-fields") |> render_click()
    assert has_element?(view, "dialog#provider-editor[phx-hook=EditDialog]")
    view |> element("#provider-editor-cancel") |> render_click()
    refute has_element?(view, "#provider-editor")
    assert has_element?(view, "#empty-provider-tab #new-provider")
  end

  test "the backend list shows the stored topology notice after the first save", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    refute has_element?(view, "#topology-source")

    add_connection(view, %{
      id: "takes-over",
      dialect: "openai_chat",
      engine: "local",
      base_url: closed_url(),
      models: "local-model",
      auth: "none"
    })

    assert has_element?(view, "#topology-source[data-source=store]", "Saved in this instance")
    assert has_element?(view, "#topology-source", "providers in config files are no longer read")
  end

  test "a failed discovery is a warning on its own row that names the cause", %{conn: conn} do
    url = closed_url()

    {:ok, view, _html} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    add_connection(view, %{
      id: "wrong-port",
      dialect: "openai_chat",
      engine: "ollama",
      base_url: url,
      models: "qwen3:8b",
      auth: "none"
    })

    render_async(view)

    assert has_element?(
             view,
             "#discovery-notice-wrong-port [role=alert].alert-warning",
             "Nothing answered at #{url}/api/tags (connection refused)."
           )

    refute has_element?(view, "#discovery-notice-wrong-port", "suggestions")
  end

  test "a connection whose clients bring their own login has nothing to verify", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    add_connection(view, %{
      id: "bring-your-own",
      dialect: "openai_chat",
      engine: "local",
      base_url: closed_url(),
      models: "local-model",
      auth: "client_passthrough"
    })

    render_async(view)

    assert has_element?(
             view,
             "#discovery-notice-bring-your-own [role=status]",
             "nothing to verify"
           )

    refute has_element?(view, "#discovery-notice-bring-your-own [role=alert]")
  end

  test "a connection a routing profile uses names that profile instead of offering a delete", %{
    conn: conn
  } do
    assert {:ok, _} =
             Settings.put("gateway.topology", %{
               "backends" => [
                 %{
                   "id" => "held",
                   "dialect" => "openai_chat",
                   "engine" => "local",
                   "base_url" => "http://127.0.0.1:1",
                   "auth" => "none",
                   "models" => ["held-model"]
                 },
                 %{
                   "id" => "free",
                   "dialect" => "openai_chat",
                   "engine" => "local",
                   "base_url" => "http://127.0.0.1:1",
                   "auth" => "none",
                   "models" => ["free-model"]
                 }
               ],
               "aliases" => [
                 %{
                   "name" => "team-default",
                   "targets" => [%{"backend" => "held", "model" => "held-model"}]
                 }
               ]
             })

    {:ok, view, _html} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    assert has_element?(view, "#connection-held button[phx-click=delete_provider][disabled]")

    assert has_element?(
             view,
             "#connection-held-references[role=menuitem]",
             "Used by team-default"
           )

    refute has_element?(view, "#connection-free button[phx-click=delete_provider][disabled]")
    refute has_element?(view, "#connection-free-references")

    # The one delete that can be confirmed says nothing routes to it and what
    # leaves with it.
    assert has_element?(
             view,
             ~s(#connection-free button[data-confirm*="No routing profile sends traffic to it"])
           )

    assert has_element?(view, ~s(#connection-free button[data-confirm*="declared capabilities"]))
  end

  test "a refused delete says it could not delete, not that it could not save", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    html =
      view
      |> with_target("#backend-management")
      |> render_click("delete_provider", %{"id" => "gone"})

    assert html =~ "Could not delete gone: Backend gone no longer exists."
    refute html =~ "Could not save"
  end

  test "a Codex account's backend points at its account and edits only its label", %{
    conn: conn
  } do
    account = Ecto.UUID.generate()
    id = "codex-" <> account

    assert {:ok, _} =
             Settings.put("gateway.topology", %{
               "backends" => [
                 %{
                   "id" => id,
                   "codex_account_id" => account,
                   "provider" => "openai_codex",
                   "auth" => "none",
                   "models" => ["gpt-5.1-codex"]
                 }
               ]
             })

    {:ok, view, _html} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost,
        session: Map.put(Plug.Conn.get_session(conn), "tab", "subscriptions")
      )

    row = "#connection-" <> id

    assert has_element?(
             view,
             ~s(#{row}-codex[href="/configure/providers#codex-account-#{account}"]),
             "Manage account"
           )

    assert has_element?(view, row <> "-edit[phx-click=edit_provider]", "Edit label")
    assert has_element?(view, row <> "-account-state", "Account status unavailable")
    refute has_element?(view, row <> "-reconnect")
    assert has_element?(view, row <> " button[phx-click=delete_provider]", "Stop routing")
    assert has_element?(view, row <> ~s( button[data-confirm*="its login is not revoked"]))

    view
    |> with_target("#backend-management")
    |> render_click("edit_provider", %{"id" => id})

    assert has_element?(view, "#provider-form-account-note", "ChatGPT account manages")
    assert has_element?(view, "#provider-form [name='provider[label]']")
    refute has_element?(view, "#provider-form [name='provider[models]']")
    refute has_element?(view, "#provider-form [name='provider[base_url]']")
  end

  test "a managed account needing ChatGPT sign-in offers a targeted reconnect without changing routing",
       %{conn: conn, user: user} do
    {account, backend, topology} = managed_connection()

    assert :ok =
             CodexAccounts.put(account, %{
               revision: 1,
               state: "reauth_required",
               access_token: "synthetic-secret-that-must-not-render"
             })

    conn = log_in_user(conn, user, token_method: "magic_link")

    {:ok, view, html} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost,
        session: Map.put(Plug.Conn.get_session(conn), "tab", "subscriptions")
      )

    row = "#connection-" <> backend
    path = "/configure/providers?codex_account=#{account}#codex-device-login"

    assert has_element?(view, row <> "-account-state", "ChatGPT sign-in needed")
    assert has_element?(view, ~s(#{row}-reconnect[href="#{path}"]), "Reconnect ChatGPT")

    assert has_element?(
             view,
             "#codex-reconnect-notice-" <> backend,
             "its routes and policy are kept"
           )

    assert has_element?(
             view,
             ~s(#codex-reconnect-notice-#{backend}-action[href="#{path}"]),
             "Reconnect ChatGPT"
           )

    refute html =~ "synthetic-secret-that-must-not-render"

    assert {:error, {:live_redirect, %{to: ^path}}} =
             view |> element(row <> "-reconnect") |> render_click()

    assert Settings.value!("gateway.topology") == topology
    assert %{revision: 1, state: "reauth_required"} = CodexAccounts.get(account)
  end

  test "Fleet updates the sign-in warning when only the account state changes", %{conn: conn} do
    {account, backend, topology} = managed_connection()
    :ok = CodexAccounts.put(account, %{revision: 1, state: "reauth_required"})

    {:ok, view, _html} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost,
        session: Map.put(Plug.Conn.get_session(conn), "tab", "subscriptions")
      )

    row = "#connection-" <> backend
    assert has_element?(view, row <> "-reconnect")
    assert has_element?(view, "#codex-reconnect-notice-" <> backend)

    :ok = CodexAccounts.put(account, %{revision: 2, state: "pending"})
    send(view.pid, :refresh)
    render(view)
    assert has_element?(view, row <> "-account-state", "Waiting for an account check")
    refute has_element?(view, row <> "-reconnect")
    refute has_element?(view, "#codex-reconnect-notice-" <> backend)

    :ok = CodexAccounts.put(account, %{revision: 3, state: "active"})
    send(view.pid, :refresh)
    render(view)
    refute has_element?(view, row <> "-account-state")
    refute has_element?(view, row <> "-reconnect")
    assert has_element?(view, row <> "-codex", "Manage account")
    assert Settings.value!("gateway.topology") == topology
  end

  defp managed_connection do
    account = Ecto.UUID.generate()
    backend = "codex-" <> account

    topology = %{
      "backends" => [
        %{
          "id" => backend,
          "codex_account_id" => account,
          "provider" => "openai_codex",
          "auth" => "none",
          "models" => ["gpt-5.1-codex"]
        }
      ]
    }

    assert {:ok, _} = Settings.put("gateway.topology", topology)
    {account, backend, Settings.value!("gateway.topology")}
  end

  test "capabilities in effect use the Models table's words for where they came from", %{
    conn: conn
  } do
    assert {:ok, _} =
             Settings.put("gateway.topology", %{
               "backends" => [
                 %{
                   "id" => "probed",
                   "dialect" => "openai_chat",
                   "engine" => "ollama",
                   "base_url" => "http://127.0.0.1:1",
                   "auth" => "none",
                   "models" => ["probed-model"]
                 }
               ]
             })

    Capability.put("probed", "probed-model", [:tools], :verified)

    {:ok, view, _html} =
      live(conn, ~p"/fleet")

    assert has_element?(
             view,
             ".masu-row:has(#fleet-capabilities-row-probed-probed-model)",
             "Checked with the engine"
           )
  end

  defp add_connection(view, params) do
    view |> element("#new-provider") |> render_click()
    view |> element("#new-provider-all-fields") |> render_click()
    view |> form("#provider-form", provider: params) |> render_submit()
  end

  defp closed_url do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    "http://127.0.0.1:#{port}"
  end
end
