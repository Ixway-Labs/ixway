defmodule IxwayWeb.ProviderOnboardingRecoveryTest do
  @moduledoc """
  Safe provider refusal and server-owned draft retention. Native dialog modality
  and browser focus/patch behavior require the separate rendered browser check.
  """
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, Secret, SecretsCache, Setting, SettingsCache}
  alias Ixway.Repo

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

      for {name, _} <- :ets.tab2list(SecretsCache.table()),
          String.starts_with?(name, "provider."),
          do: SecretsCache.delete(name)
    end)

    :ok
  end

  test "missing credential is actionable, draft is retained and explicit no-auth correction saves",
       %{
         conn: conn
       } do
    endpoint = StubProvider.start()

    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view |> element("#new-provider") |> render_click()

    view |> element("#new-provider-all-fields") |> render_click()

    params = %{
      "id" => "onboarding-local",
      "provider" => "",
      "base_url" => endpoint,
      "dialect" => "openai_chat",
      "engine" => "ollama",
      "models" => "onboarding-chat",
      "location" => "local",
      "auth" => "new_secret",
      "credential" => "",
      "_unused_credential" => ""
    }

    # Submit directly to exercise the server-side refusal even when browser
    # required-field validation would stop an untouched blank password first.
    view |> element("#provider-form") |> render_submit(%{"provider" => params})
    assert has_element?(view, "#provider-editor [data-editor-error]", "choose No authentication")
    assert has_element?(view, "#provider_credential.input-error[value='']")
    assert has_element?(view, "#provider_id[value='onboarding-local']")
    assert has_element?(view, "#provider_base_url[value='#{endpoint}']")
    assert has_element?(view, "#provider_models[value='onboarding-chat']")
    assert has_element?(view, "#provider_dialect option[value=openai_chat][selected]")
    assert Repo.aggregate(Secret, :count) == 0
    assert Repo.aggregate(Setting, :count) == 0
    assert Registry.backends() == []

    view |> form("#provider-form", provider: %{auth: "none"}) |> render_change()
    refute has_element?(view, "#provider_credential")
    view |> form("#provider-form") |> render_submit()
    render_async(view)

    refute has_element?(view, "#provider-editor")
    assert has_element?(view, "#connection-onboarding-local")

    assert {:ok, %{auth: :none, models: ["onboarding-chat"]}} =
             Registry.backend("onboarding-local")

    assert Repo.aggregate(Secret, :count) == 0
    assert Repo.aggregate(Setting, :count) == 1
    assert length(Registry.backends()) == 1

    {:ok, reload, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    assert has_element?(reload, "#connection-onboarding-local")
  end

  test "corrected save clears its refusal and later failures show current validation", %{
    conn: conn
  } do
    endpoint = StubProvider.start()

    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view |> element("#new-provider") |> render_click()

    view |> element("#new-provider-all-fields") |> render_click()

    view |> form("#provider-form", provider: %{auth: "new_secret"}) |> render_change()

    html =
      view
      |> form("#provider-form",
        provider: %{
          id: "bad-credential",
          base_url: endpoint,
          dialect: "openai_chat",
          models: "onboarding-chat",
          credential: "Bearer must-not-render"
        }
      )
      |> render_submit()

    assert has_element?(view, "#provider-editor [data-editor-error]", "without a Bearer prefix")
    assert has_element?(view, "#provider_credential.input-error[value='']")
    refute html =~ "must-not-render"
    assert has_element?(view, "#provider_id[value='bad-credential']")
    assert has_element?(view, "#provider_base_url[value='#{endpoint}']")
    assert has_element?(view, "#provider_models[value='onboarding-chat']")
    assert Repo.aggregate(Secret, :count) == 0
    assert Repo.aggregate(Setting, :count) == 0

    view |> form("#provider-form", provider: %{auth: "none"}) |> render_change()
    view |> form("#provider-form") |> render_submit()
    render_async(view)

    refute has_element?(view, "#provider-editor")
    refute has_element?(view, "#backend-management > [role=alert]")
    assert has_element?(view, "#backend-management > [role=status]", "Provider saved")
    assert has_element?(view, "#connection-bad-credential")
    assert {:ok, %{auth: :none}} = Registry.backend("bad-credential")
    assert length(Registry.backends()) == 1
    assert Repo.aggregate(Setting, :count) == 1
    assert Repo.aggregate(Secret, :count) == 0

    # A later rejected save must retain its own current error and draft, without
    # reintroducing the earlier credential-format refusal or creating a backend.
    view |> element("#new-provider") |> render_click()
    view |> element("#new-provider-all-fields") |> render_click()

    view
    |> form("#provider-form",
      provider: %{
        id: "another-backend",
        base_url: endpoint,
        dialect: "openai_chat",
        models: "onboarding-chat",
        auth: "new_secret"
      }
    )
    |> render_submit()

    assert has_element?(view, "#provider-editor [data-editor-error]", "Enter a provider key")
    assert has_element?(view, "#backend-management > [role=alert]", "Enter a provider key")
    refute has_element?(view, "#backend-management > [role=alert]", "without a Bearer prefix")
    assert has_element?(view, "#provider_id[value='another-backend']")
    assert has_element?(view, "#provider_base_url[value='#{endpoint}']")
    assert has_element?(view, "#provider_models[value='onboarding-chat']")
    assert length(Registry.backends()) == 1
    assert Repo.aggregate(Setting, :count) == 1
    assert Repo.aggregate(Secret, :count) == 0
  end

  test "empty-fleet draft survives periodic refresh and a topology change", %{conn: conn} do
    exercise_draft(conn, false)
  end

  test "populated-fleet draft survives periodic refresh and a topology change", %{conn: conn} do
    exercise_draft(conn, true)
  end

  defp exercise_draft(conn, populated?) do
    endpoint = StubProvider.start()
    if populated?, do: seed_backend("existing-local", endpoint)

    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view |> element("#new-provider") |> render_click()

    view |> element("#new-provider-all-fields") |> render_click()

    draft = %{
      id: "unsaved-draft",
      base_url: endpoint,
      provider: "ollama",
      dialect: "openai_chat",
      engine: "ollama",
      models: "onboarding-chat",
      location: "local",
      resource_group: "draft-resource",
      replica_group: "draft-replica",
      deployment_revision: "draft-revision",
      max_parallel: "3",
      auth: "none"
    }

    view |> form("#provider-form", provider: draft) |> render_change()
    for _ <- 1..3, do: send(view.pid, :refresh)
    assert_draft(view, draft)

    # Force the provider component's load path as well as the ordinary timer:
    # another operator publishes a backend while this editor remains open.
    seed_backend("other-local", endpoint)
    send(view.pid, :refresh)
    assert has_element?(view, "#connection-other-local")
    assert_draft(view, draft)
    assert :error = Registry.backend("unsaved-draft")

    view |> element("#provider-editor-cancel") |> render_click()
    refute has_element?(view, "#provider-editor")
    view |> element("#new-provider") |> render_click()
    view |> element("#new-provider-all-fields") |> render_click()
    assert has_element?(view, "#provider_id")

    # A new form has a nil ID, which Phoenix omits from the value attribute.
    # Both an omitted attribute and value="" represent an empty browser input.
    assert has_element?(view, "#provider_id:not([value]), #provider_id[value='']")
  end

  defp assert_draft(view, draft) do
    for field <-
          ~w(id base_url models resource_group replica_group deployment_revision max_parallel)a do
      assert has_element?(view, "#provider_#{field}[value='#{draft[field]}']")
    end

    for field <- ~w(dialect location auth)a do
      assert has_element?(view, "#provider_#{field} option[value='#{draft[field]}'][selected]")
    end

    # Provider and engine are searchable pickers: their lists outgrow a select.
    for field <- ~w(provider engine)a do
      assert has_element?(view, "#provider_#{field} option[value='#{draft[field]}'][selected]")
    end
  end

  defp seed_backend(id, endpoint) do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => id,
                 "base_url" => endpoint,
                 "dialect" => "openai_chat",
                 "engine" => "ollama",
                 "models" => "onboarding-chat",
                 "auth" => "none"
               },
               nil
             )
  end
end
