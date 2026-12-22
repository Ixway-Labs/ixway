defmodule IxwayWeb.ConfigureLocalWorkflowTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.{Key, Registry}
  alias Ixway.Gateway.Qualification.Authority
  alias Ixway.LocalInference.Control
  alias Ixway.Repo

  setup :register_and_log_in_owner

  setup do
    Ixway.GlobalState.isolate()
    original = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], intents: [])
    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  test "a local workflow key stays visible, explains its scope and can be revoked", %{conn: conn} do
    {:ok, view, _} =
      live(conn, "/configure/access?tab=credentials&keys=qualified&credential=qualified")

    assert has_element?(view, "#mint-key-dialog #mint-key-form")
    assert has_element?(view, "#mint-local-authority[open]")

    view
    |> form("#mint-key-form",
      key: %{name: "finite-local", status: "qualified", scope: "unrestricted"}
    )
    |> render_submit()

    assert_patch(view, "/configure/access?keys=qualified&tab=credentials")
    key = Repo.get_by!(Key, name: "finite-local")
    assert key.status == "qualified"
    assert has_element?(view, ".masu-row:has(#key-#{key.id})", "Local workflow only")
    assert has_element?(view, "#minted-local-scope", "buffered OpenAI Chat")
    refute has_element?(view, "#client-configuration")
    refute has_element?(view, "#minted-dialect-anthropic")
    refute has_element?(view, "#minted-login-toggle")
    view |> element("#key-#{key.id}-menu-revoke") |> render_click()
    assert Repo.get!(Key, key.id).status == "revoked"
  end

  test "unsupported authority is refused rather than minting a standard key", %{conn: conn} do
    operator = user_fixture(%{role: "operator"})

    {:ok, view, _} =
      live(log_in_user(conn, operator), "/configure/access?tab=credentials&new=key")

    assert has_element?(view, "#mint-key-form")
    refute has_element?(view, "#mint-local-authority")

    render_submit(view, "mint", %{
      "key" => %{"name" => "refused-local", "status" => "qualified", "scope" => "unrestricted"}
    })

    refute Repo.get_by(Key, name: "refused-local")
    assert render(view) =~ "that authority is unavailable"

    {:ok, owner_view, _} = live(conn, "/configure/access?tab=credentials")

    render_submit(owner_view, "mint", %{
      "key" => %{"name" => "refused-invalid", "status" => "unknown"}
    })

    refute Repo.get_by(Key, name: "refused-invalid")
  end

  test "ordinary key creation keeps the local restriction collapsed", %{conn: conn} do
    {:ok, view, _} = live(conn, "/configure/access?tab=credentials&new=key")
    assert has_element?(view, "#mint-local-authority:not([open])")

    view
    |> form("#mint-key-form", key: %{name: "ordinary", scope: "unrestricted"})
    |> render_submit()

    assert Repo.get_by!(Key, name: "ordinary").status == "active"
    assert has_element?(view, "#client-configuration")
    assert has_element?(view, "#minted-dialect-anthropic")
  end

  test "optional local evidence never becomes a priced-request prerequisite", %{conn: conn} do
    {:ok, empty, _} = live(conn, "/configure/setup")
    refute has_element?(empty, "#setup-local-qualification")

    local = %{
      id: "optional-local",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:1",
      auth: :none,
      models: ["tiny"]
    }

    Application.put_env(:ixway, Ixway.Gateway, backends: [local], aliases: [], intents: [])
    Registry.reload()
    {:ok, configured, _} = live(conn, "/configure/setup")

    refute has_element?(configured, "#setup-local-qualification")
    refute has_element?(configured, "#settings-docs")
    assert has_element?(configured, ".sr-only h1", "Setup")
    assert has_element?(configured, "#setup-step-provider")
    assert has_element?(configured, "#setup-step-first_request")
  end

  test "a protected provider follows live admission even with unchanged topology", %{
    conn: conn,
    user: user
  } do
    backend = %{
      id: "closed-local",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:1",
      auth: :none,
      models: ["tiny"],
      location: :local,
      resource_group: "ui-closed-resource",
      resource_authority: :qualified_v1
    }

    Application.put_env(:ixway, Ixway.Gateway, backends: [backend], aliases: [], intents: [])
    Registry.reload()
    {:ok, view, _} = live(conn, "/configure/providers?tab=local")
    assert has_element?(view, "#connection-closed-local-state", "Admission closed")
    refute has_element?(view, "#connection-closed-local-state", "Ready")
    assert has_element?(view, "#connection-closed-local", "An owner must review")

    view |> element("#provider-models button[phx-click=select]") |> render_click()

    view
    |> form("#local-resource-form", local: %{proof_ref: "fixture:unfinished-evidence"})
    |> render_change()

    Phoenix.LiveView.send_update(view.pid, IxwayWeb.ProviderManagerComponent,
      id: "backend-management",
      local_observation_changed: true
    )

    assert has_element?(
             view,
             "input[name='local[proof_ref]'][value='fixture:unfinished-evidence']"
           )

    scope = Scope.for_user(user)

    fields = %{
      "resource_key" => "resource:ui-closed-resource",
      "capacity" => 1,
      "direct_work" => "exclusive",
      "cancellation" => "retain_uncertain",
      "proof_ref" => "fixture:closed-unused-engine",
      "gateway_fence_ref" => "fixture:no-other-gateways",
      "engine_fence_ref" => "fixture:no-engine-work",
      "max_request_bytes" => 4096,
      "max_output_tokens" => 256,
      "context_tokens" => 4096,
      "template_reserve_tokens" => 512,
      "dialects" => ["openai_chat"]
    }

    assert {:ok, resource} = Control.reserve_resource(scope, fields)
    assert :ok = Authority.refresh_sync()
    send(view.pid, :refresh)

    Ixway.TestSync.await(view.pid, fn ->
      has_element?(view, "#connection-closed-local-state", "Ready")
    end)

    assert {:ok, _} =
             Control.close_resource(scope, resource.key, resource.generation, "fixture:close")

    assert :ok = Authority.refresh_sync()
    send(view.pid, :refresh)

    Ixway.TestSync.await(view.pid, fn ->
      has_element?(view, "#connection-closed-local-state", "Admission closed")
    end)

    assert has_element?(
             view,
             "input[name='local[proof_ref]'][value='fixture:unfinished-evidence']"
           )
  end

  test "the cache UI names the supported exact response lane", %{conn: conn} do
    {:ok, view, _} = live(conn, "/configure/optimization?tab=semantic_cache")
    assert has_element?(view, "#settings-tab-caching[aria-current=page]", "Caching")
    assert has_element?(view, "#setting-semantic_cache-enabled", "Response cache")
    assert render(view) =~ "exact repeat"
  end
end
