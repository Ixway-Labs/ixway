defmodule IxwayWeb.CloudflareOnboardingTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Operator.{Connections, GatewayConfig, SecretsCache, Setting, SettingsCache}
  alias Ixway.Repo
  alias IxwayWeb.Configure.ProvidersWizard

  setup :register_and_log_in_user

  test "account-ID check and save keep a token only in the credential vault", %{user: user} do
    id = "workers-ai-vault"

    params =
      ProvidersWizard.start(ProvidersWizard.kind("cloudflare_workers_ai"), [])
      |> Map.merge(%{
        "id" => id,
        "account_id" => "0123456789abcdef0123456789abcdef",
        "credential_name" => "provider.workers-ai-vault",
        "credential" => "synthetic-workers-ai-token",
        "models" => "@cf/openai/gpt-oss-20b"
      })

    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      SecretsCache.delete("provider.workers-ai-vault")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    assert {:ok, checked} = Connections.check_provider(params)
    refute Jason.encode!(checked) =~ "synthetic-workers-ai-token"
    assert {:ok, document} = Connections.add_provider(params, user.id)
    [backend] = Enum.filter(document["backends"], &(&1["id"] == id))
    assert backend["auth"] == %{"type" => "bearer", "secret" => "provider.workers-ai-vault"}
    assert backend["base_url"] =~ "/accounts/0123456789abcdef0123456789abcdef/ai"

    refute Jason.encode!(Repo.get!(Setting, "gateway.topology").value) =~
             "synthetic-workers-ai-token"

    runtime = backend |> GatewayConfig.runtime_backend!() |> Backend.from_config!()

    assert {:headers, [{"authorization", "Bearer synthetic-workers-ai-token"}]} =
             Backend.resolve_auth(runtime)
  end

  test "Workers AI onboarding validates account ID and retains the corrected draft", %{conn: conn} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost,
        session: Map.put(Plug.Conn.get_session(conn), "tab", "cloud")
      )

    view |> element("#new-provider") |> render_click()
    view |> element("#provider-kind-cloudflare_workers_ai") |> render_click()
    assert has_element?(view, "#provider-wizard-form input[name='provider[account_id]']")
    refute has_element?(view, "#provider-wizard-form input[name='provider[base_url]']")
    assert render(view) =~ "Workers AI Read and Edit"

    params = %{
      "id" => "workers-ai",
      "account_id" => "invalid",
      "auth" => "env",
      "credential_env" => "CLOUDFLARE_API_TOKEN"
    }

    view |> form("#provider-wizard-form", provider: %{"auth" => "env"}) |> render_change()
    view |> form("#provider-wizard-form", provider: params) |> render_submit()
    assert render(view) =~ "32 hexadecimal characters"

    assert has_element?(
             view,
             "#provider-wizard-form input.input-error[name='provider[account_id]']"
           )

    params = Map.put(params, "account_id", "0123456789abcdef0123456789abcdef")
    view |> form("#provider-wizard-form", provider: params) |> render_change()

    assert has_element?(
             view,
             "#provider-wizard-form input[value='0123456789abcdef0123456789abcdef']"
           )

    assert ProvidersWizard.start(ProvidersWizard.kind("cloudflare_workers_ai"), [])["dialect"] ==
             "openai_chat"
  end
end
