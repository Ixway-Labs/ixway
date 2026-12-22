defmodule IxwayWeb.RoutingSetupTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview, only: [save_review: 1]
  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Capability, Key, ModelCatalog, Registry}

  alias Ixway.Operator.{
    Connections,
    GatewayConfig,
    Secret,
    SecretsCache,
    SettingPresentation,
    Settings,
    SettingsCache
  }

  alias Ixway.Repo
  alias IxwayWeb.Configure.Review
  alias IxwayWeb.Plugs.Gateway
  alias IxwayWeb.RoutingGlossary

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

  # ADR-0248 decision 6: the UI's routing words; stored names are unchanged.
  test "Gateway › Routing speaks the routing vocabulary", %{conn: conn} do
    assert RoutingGlossary.label(:shadow_mode) == "Shadow"
    assert RoutingGlossary.label(:enforce_mode) == "Enforced"
    assert RoutingGlossary.label(:efficient_tier) == "Starts on"
    assert RoutingGlossary.label(:escalation_tier) == "Escalates to"
    assert RoutingGlossary.label(:minimum_quality) == "Minimum quality"

    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")
    assert has_element?(view, "#routing-profile-models h3", "Models by Quality Class")
    assert has_element?(view, ~s(#profile_mode input[value="enforce"][aria-label^="Enforced"]))
    assert has_element?(view, ~s(#profile_mode input[value="shadow"][aria-label^="Shadow"]))
    assert has_element?(view, "#routing-floor", "Minimum quality")

    assert SettingPresentation.fetch!("routing.unknown_model").label ==
             "Models without a quality class"
  end

  test "credential sources reveal only their required fields and never retain typed secrets", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
    view |> element("#new-provider") |> render_click()
    view |> element("#new-provider-all-fields") |> render_click()
    assert has_element?(view, "#provider_credential")
    refute has_element?(view, "#provider_secret")
    refute has_element?(view, "#provider_credential_env")

    html =
      view
      |> form("#provider-form", provider: %{provider: "ollama", credential: "must-not-render"})
      |> render_change()

    refute html =~ "must-not-render"

    assert has_element?(
             view,
             "#provider_auth_scheme option[value=recommended]",
             "Authorization: Bearer"
           )

    view |> form("#provider-form", provider: %{auth: "secret"}) |> render_change()
    assert has_element?(view, "#provider_secret")
    assert has_element?(view, "#provider-form", "No new credential is created")
    refute has_element?(view, "#provider_credential")
    refute has_element?(view, "#provider_credential_name")

    view |> form("#provider-form", provider: %{auth: "env"}) |> render_change()
    assert has_element?(view, "#provider_credential_env")
    refute has_element?(view, "#provider_secret")

    view |> form("#provider-form", provider: %{auth: "none"}) |> render_change()
    refute has_element?(view, "#provider_auth_scheme")
    refute has_element?(view, "#provider_credential_env")
    assert has_element?(view, "#provider-form", "Ollama Cloud requires a key")

    view |> form("#provider-form", provider: %{auth: "client_passthrough"}) |> render_change()
    assert has_element?(view, "#provider-form", "An Ixway key alone cannot authenticate")
    refute has_element?(view, "#provider_credential")
  end

  test "an existing Ollama credential's scheme can be corrected and reused from Fleet", %{
    conn: conn
  } do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "ollama-auth",
                 "provider" => "ollama",
                 "dialect" => "openai_chat",
                 "engine" => "cloud",
                 "base_url" => StubProvider.start(),
                 "models" => "test-model",
                 "auth" => "new_secret",
                 "auth_scheme" => "api_key",
                 "credential_name" => "ollama-shared",
                 "credential" => "synthetic-ollama-secret"
               },
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
    view |> element("#connection-ollama-auth button[phx-click=edit_provider]") |> render_click()
    assert has_element?(view, "#provider-current-auth", "ollama-shared")
    assert has_element?(view, "#provider_auth_scheme option[value=api_key][selected]")
    refute has_element?(view, "#provider_credential")
    view |> form("#provider-form", provider: %{auth_scheme: "bearer"}) |> render_submit()
    assert {:ok, backend} = Registry.backend("ollama-auth")
    assert {:bearer, {:secret, "ollama-shared"}} = backend.auth
    assert Repo.aggregate(Secret, :count) == 1

    view |> element("#new-provider") |> render_click()

    view |> element("#new-provider-all-fields") |> render_click()
    view |> form("#provider-form", provider: %{auth: "secret"}) |> render_change()
    assert has_element?(view, "#provider_secret option[value=ollama-shared]")

    view
    |> form("#provider-form",
      provider: %{
        id: "reuse-ollama",
        provider: "ollama",
        dialect: "openai_chat",
        base_url: StubProvider.start(),
        models: "test-model",
        secret: "ollama-shared"
      }
    )
    |> render_submit()

    assert {:ok, reused} = Registry.backend("reuse-ollama")
    assert reused.auth == backend.auth
    assert Repo.aggregate(Secret, :count) == 1
  end

  test "subscription setup, observation and pool profile editing persist through Fleet", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/configure/providers")
    view |> element("#new-provider") |> render_click()
    view |> element("#new-provider-all-fields") |> render_click()

    view
    |> form("#provider-form",
      provider: %{
        id: "subscription-ui",
        provider: "",
        dialect: "anthropic",
        base_url: StubProvider.start(always: "happy-json"),
        models: "model-one",
        auth: "new_secret",
        credential: "synthetic-subscription-secret",
        subscription_quota: "required",
        quota_adapter: "push",
        quota_reserve: "15"
      }
    )
    |> render_submit()

    render_async(view)
    assert has_element?(view, "#subscription-subscription-ui", "Unavailable")
    {:ok, backend} = Registry.backend("subscription-ui")
    assert backend.subscription["foreground_reserve_percent"] == 15
    now = System.system_time(:second)

    body =
      Jason.encode!(%{
        observed_at: now,
        source: "provider_feed",
        windows: [
          %{name: "weekly", used_percent: 35, reset_at: now + 3600}
        ]
      })

    view
    |> form("#quota-observation-subscription-ui", observation: %{body: body})
    |> render_submit()

    assert has_element?(view, "#subscription-subscription-ui-quota", "35.0% used")
    key = Jason.encode!(["subscription-ui", "model-one"])
    stage_model(view, "subscription-ui", "model-one", %{class: "standard"})
    save_review(view)
    view |> element("button[phx-click=edit_provider]") |> render_click()

    view
    |> form("#provider-form", provider: %{auth: "keep", subscription_paused: true})
    |> render_submit()

    render_async(view)
    assert has_element?(view, "#subscription-subscription-ui", "Unavailable")
    {:ok, updated} = Registry.backend("subscription-ui")
    assert updated.subscription["paused"]
    assert updated.auth == backend.auth

    stage_new_profile(conn, Ixway.Gateway.Routing.Pool,
      profile: %{
        name_suffix: "subscription-ui",
        targets: [key],
        capability: "standard",
        mode: "enforce",
        pin: "false"
      },
      opts: %{objective: "remaining_quota", window: "weekly"}
    )

    assert {:ok, profile} = Registry.intent("ixway/subscription-ui")
    assert {Ixway.Gateway.Routing.Pool, opts} = profile.strategy
    assert opts[:objective] == "remaining_quota"
    assert opts[:window] == "weekly"
    refute profile.pin
  end

  test "a catalogue-following provider shows concrete models immediately and after a reload", %{
    conn: conn
  } do
    # Declaring nothing follows llm_db, which is what a pattern used to
    # approximate — and unlike a pattern it enumerates.
    patterns = []

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [%{id: "wildcard-openai", provider: :openai, auth: :provider, models: patterns}],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()

    models =
      ModelCatalog.models_by_backend()
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "gpt-5"))
      |> Enum.sort()

    assert models != []
    model = hd(models)

    row =
      "#model-" <> Base.url_encode64(Jason.encode!(["wildcard-openai", model]), padding: false)

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")

    # The catalogue is the provider's whole list now, so narrow to the row
    # under test rather than relying on it being on the first page.
    view |> form("#model-filter", filter: %{query: model}) |> render_change()
    assert has_element?(view, row)
    refute has_element?(view, "#provider-model-table td", "gpt-5*")
    assert {:ok, %{models: ^patterns}} = Registry.backend("wildcard-openai")

    view |> form("#model-filter", filter: %{query: "no-such-model-anywhere"}) |> render_change()
    refute has_element?(view, "#provider-model-table tbody tr")

    {:ok, reloaded, _} = live(conn, ~p"/configure/providers?tab=cloud")
    reloaded |> form("#model-filter", filter: %{query: model}) |> render_change()
    assert has_element?(reloaded, row)

    stage_model(reloaded, "wildcard-openai", model, %{class: "frontier"})
    save_review(reloaded)

    assert Capability.describe("wildcard-openai", model).class == :frontier
  end

  test "editing a fixed OpenAI model list to blank follows newer catalogue models", %{
    conn: conn
  } do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "openai-fixed",
                 "provider" => "openai",
                 "engine" => "cloud",
                 "models" => "gpt-6-astra",
                 "auth" => "provider"
               },
               nil
             )

    refute "gpt-6-luna" in Map.keys(ModelCatalog.models_by_backend())

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
    assert has_element?(view, "#connection-openai-fixed-models", "1 model")
    view |> element("#connection-openai-fixed button[phx-click=edit_provider]") |> render_click()
    assert has_element?(view, "#provider-models-help", "Blank follows the catalogue")
    refute has_element?(view, "#provider_models[required]")

    view
    |> form("#provider-form", provider: %{models: "", auth: "keep"})
    |> render_submit()

    assert {:ok, backend} = Registry.backend("openai-fixed")
    assert backend.models == []
    assert "gpt-6-luna" in Map.keys(ModelCatalog.models_by_backend())
    assert has_element?(view, "#connection-openai-fixed-models", "catalogue")
  end

  test "local resource setup, drain and replica profile controls persist through Fleet", %{
    conn: conn
  } do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "local-fleet-ui",
                 "engine" => "ollama",
                 "dialect" => "openai_chat",
                 "base_url" => StubProvider.start(always: "happy-json"),
                 "auth" => "none",
                 "models" => "local-ui-model",
                 "class" => "standard",
                 "location" => "local",
                 "resource_group" => "gpu-ui"
               },
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")

    view
    |> element("#connection-local-fleet-ui button[phx-click=edit_provider]")
    |> render_click()

    view
    |> form("#provider-form",
      provider: %{
        auth: "keep",
        location: "local",
        resource_group: "gpu-ui",
        replica_group: "replica-ui",
        deployment_revision: "artifact-2",
        max_parallel: "2",
        telemetry_enabled: true,
        telemetry_adapter: "ollama",
        telemetry_interval_ms: "1000",
        telemetry_stale_ms: "5000",
        telemetry_timeout_ms: "2000",
        hardware_cost: true,
        idle_watts: "10",
        peak_watts: "100",
        usd_per_kwh: "0.20",
        capital_usd: "2000",
        amortization_months: "36"
      }
    )
    |> render_submit()

    render_async(view)
    assert {:ok, backend} = Registry.backend("local-fleet-ui")
    assert backend.resource_group == "gpu-ui"
    assert backend.replica_group == "replica-ui"
    assert backend.deployment_revision == "artifact-2"
    assert backend.telemetry["enabled"]
    assert backend.cost_model[:capital_usd] == 2_000

    {:ok, fleet, _} = live(conn, ~p"/fleet")
    assert has_element?(fleet, "#backend-local-fleet-ui-capacity", "Shared resource: gpu-ui")

    view |> element("#connection-local-fleet-ui-drain") |> render_click()
    assert {:ok, %{lifecycle: :draining}} = Registry.backend("local-fleet-ui")
    assert has_element?(view, "#connection-local-fleet-ui-resume")
    view |> element("#connection-local-fleet-ui-resume") |> render_click()
    assert {:ok, %{lifecycle: :ready}} = Registry.backend("local-fleet-ui")

    stage_new_profile(conn, Ixway.Gateway.Routing.Declared,
      profile: %{
        name_suffix: "local-fleet-ui",
        targets: [Jason.encode!(["local-fleet-ui", "local-ui-model"])],
        capability: "standard",
        location: "local_only",
        mode: "enforce",
        placement: "shadow",
        pin: "false"
      }
    )

    assert {:ok, profile} = Registry.intent("ixway/local-fleet-ui")
    assert profile.placement == :shadow
    assert profile.residency == :local_only
  end

  test "an unreferenced connection can be deleted in Backends without deleting its credential", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
    view |> element("#new-provider") |> render_click()
    view |> element("#new-provider-all-fields") |> render_click()

    view
    |> form("#provider-form",
      provider: %{
        id: "removable",
        dialect: "openai_chat",
        base_url: StubProvider.start(),
        models: "model-one",
        auth: "new_secret",
        credential: "synthetic-removable-secret"
      }
    )
    |> render_submit()

    assert {:ok, backend} = Registry.backend("removable")
    assert {:bearer, {:secret, secret_name}} = backend.auth
    assert Repo.get(Secret, secret_name)
    assert has_element?(view, "#connection-removable button[phx-click=delete_provider]")

    view
    |> element("#connection-removable button[phx-click=delete_provider]")
    |> render_click()

    assert :error = Registry.backend("removable")
    refute has_element?(view, "#connection-removable")
    refute Enum.any?(GatewayConfig.editable()["backends"], &(&1["id"] == "removable"))
    assert Repo.get(Secret, secret_name)
  end

  test "model deployment editor preserves quality, renders invalid calibration and round-trips facts",
       %{conn: conn} do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "profile-ui",
                 "engine" => "llamacpp",
                 "dialect" => "openai_chat",
                 "base_url" => StubProvider.start(always: "happy-json"),
                 "auth" => "none",
                 "models" => "profile-model",
                 "class" => "standard",
                 "location" => "local",
                 "replica_group" => "equivalent-ui",
                 "deployment_revision" => "deploy-1"
               },
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    open_specs(view, "profile-ui", "profile-model")
    assert has_element?(view, "#model-specs-readiness", "weights revision")

    topology = GatewayConfig.editable()

    view
    |> form("#model-specs-form",
      specs: %{profile: %{revision: "draft-only", context_tokens: "4096"}}
    )
    |> render_change()

    assert GatewayConfig.editable() == topology
    assert {:ok, %{model_profiles: profiles} = configured} = Registry.backend("profile-ui")
    assert profiles == %{}

    # A refresh and another operator's change keep the staged facts.
    Registry.put_backend(%{configured | max_parallel: 2})
    send(view.pid, :refresh)
    render(view)

    assert has_element?(view, "#model-specs-revision[value='draft-only']")
    assert has_element?(view, "#model-specs-context_tokens[value='4096']")
    assert has_element?(view, "#review-bar-count", "1 unsaved change")
    assert GatewayConfig.editable() == topology

    view
    |> form("#model-specs-form",
      specs: %{
        profile: %{
          revision: "sha256:weights-ui",
          quantization: "Q4_K_M",
          context_tokens: "8192",
          prefill_tps: "300.5",
          decode_tps: "30",
          load_ms: "2000",
          source_ref: "calibration-ui-1"
        }
      }
    )
    |> render_change()

    save_review(view)

    assert {:ok, backend} = Registry.backend("profile-ui")
    assert backend.model_profiles["profile-model"]["prefill_tps"] == 300.5
    assert Capability.describe("profile-ui", "profile-model").class == :standard
    open_specs(view, "profile-ui", "profile-model")
    assert has_element?(view, "#model-specs-readiness", "Replica facts complete")

    view
    |> form("#model-specs-form", specs: %{profile: %{decode_tps: "-1"}})
    |> render_change()

    save_review(view)
    assert has_element?(view, "#review-dialog [data-editor-error]", "decode_tps")
    assert {:ok, unchanged} = Registry.backend("profile-ui")
    assert unchanged.model_profiles == backend.model_profiles
    view |> element("#review-bar-discard") |> render_click()
    view |> element("#connection-profile-ui button[phx-click=edit_provider]") |> render_click()
    assert has_element?(view, "#provider_engine option[value=llamacpp][selected]")
    assert has_element?(view, "#provider_engine option[value=trt_llm]")
  end

  test "drain then edit moves resource identity through the UI and keeps the backend drained", %{
    conn: conn
  } do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "resource-edit-ui",
                 "engine" => "ollama",
                 "dialect" => "openai_chat",
                 "base_url" => StubProvider.start(always: "happy-json"),
                 "auth" => "none",
                 "models" => "m",
                 "location" => "local"
               },
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    view |> element("#connection-resource-edit-ui-drain") |> render_click()

    view
    |> element("#connection-resource-edit-ui button[phx-click=edit_provider]")
    |> render_click()

    view
    |> form("#provider-form", provider: %{resource_group: "moved-ui", auth: "keep"})
    |> render_submit()

    render_async(view)

    assert {:ok, %{resource_group: "moved-ui", lifecycle: :draining}} =
             Registry.backend("resource-edit-ui")

    view |> element("#connection-resource-edit-ui-resume") |> render_click()

    assert {:ok, %{resource_group: "moved-ui", lifecycle: :ready}} =
             Registry.backend("resource-edit-ui")
  end

  test "superseding a handoff refreshes its destination with unchanged backend facts", %{
    conn: conn
  } do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "handoff-ui",
                 "engine" => "ollama",
                 "dialect" => "openai_chat",
                 "base_url" => StubProvider.start(always: "happy-json"),
                 "auth" => "none",
                 "models" => "m",
                 "location" => "local"
               },
               nil
             )

    {:ok, backend} = Registry.backend("handoff-ui")
    Registry.put_backend(%{backend | lifecycle: :draining})
    snapshot = Registry.snapshot()

    handoff = %{backend: "handoff-ui", from: "handoff-ui", to: "resource:first"}
    Registry.restore(%{snapshot | pending_resource_transitions: [handoff]})
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    assert has_element?(view, "#connection-handoff-ui-handoff", "resource:first")

    Registry.restore(%{
      snapshot
      | pending_resource_transitions: [%{handoff | to: "resource:latest"}]
    })

    assert Registry.backends() == snapshot.backend_list
    send(view.pid, :refresh)
    render(view)

    assert has_element?(view, "#connection-handoff-ui-handoff", "resource:latest")
    refute has_element?(view, "#connection-handoff-ui-handoff", "resource:first")
    assert has_element?(view, "#connection-handoff-ui-resume[disabled]")
  end

  test "model strategy preview and enforced placement have separate profile summaries", %{
    conn: conn
  } do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "independent-modes",
                 "engine" => "ollama",
                 "dialect" => "openai_chat",
                 "base_url" => StubProvider.start(always: "happy-json"),
                 "auth" => "none",
                 "models" => "m",
                 "class" => "standard",
                 "location" => "local"
               },
               nil
             )

    stage_new_profile(conn, Ixway.Gateway.Routing.Declared,
      profile: %{
        name_suffix: "independent-modes",
        targets: [Jason.encode!(["independent-modes", "m"])],
        capability: "standard",
        location: "prefer_local",
        mode: "shadow",
        placement: "enforce",
        pin: "true"
      }
    )

    {:ok, view, _} = live(conn, ~p"/configure/routing")
    assert %{"mode" => "Shadow"} = profile_row(view, "ixway/independent-modes")

    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=ixway%2Findependent-modes")
    assert has_element?(view, "#profile_mode input[value=shadow][checked]")
    assert has_element?(view, "#profile_placement input[value=enforce][checked]")
    assert has_element?(view, "#profile_location input[value=prefer_local][checked]")
  end

  test "revoked operator authority cannot save staged deployment facts", %{
    conn: conn,
    user: user
  } do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "profile-revoked",
                 "engine" => "ollama",
                 "dialect" => "openai_chat",
                 "base_url" => StubProvider.start(always: "happy-json"),
                 "auth" => "none",
                 "models" => "m"
               },
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    open_specs(view, "profile-revoked", "m")

    view
    |> form("#model-specs-form", specs: %{profile: %{context_tokens: "8192", revision: "forged"}})
    |> render_change()

    before = GatewayConfig.editable()
    Repo.update!(Ecto.Changeset.change(user, role: "member"))

    # The page re-checks access on the event and leaves; nothing is saved.
    Process.flag(:trap_exit, true)

    try do
      render_hook(view, "save_draft", %{})
    catch
      :exit, _reason -> :left
    end

    assert GatewayConfig.editable() == before
    assert {:ok, %{model_profiles: profiles}} = Registry.backend("profile-revoked")
    assert profiles == %{}
  end

  test "connect, configure, mint, discover and call without giving the provider the client key",
       %{conn: conn} do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")

    view |> element("#new-provider") |> render_click()

    view |> element("#new-provider-all-fields") |> render_click()

    html =
      view
      |> form("#provider-form",
        provider: %{
          id: "onboarding-stub",
          provider: "",
          base_url: stub,
          dialect: "anthropic",
          engine: "cloud",
          models: "model-one",
          auth: "new_secret",
          credential: "onboarding-test-secret"
        }
      )
      |> render_submit()

    refute html =~ "onboarding-test-secret"
    assert Repo.aggregate(Secret, :count) == 1

    render_async(view)
    assert has_element?(view, "#model-filter-provider[multiple]")
    stage_model(view, "onboarding-stub", "model-one", %{class: "standard"})
    save_review(view)
    assert Capability.describe("onboarding-stub", "model-one").class == :standard

    view |> element("button[phx-click=edit_provider]") |> render_click()
    assert has_element?(view, "#provider_id[readonly]")

    view
    |> form("#provider-form", provider: %{models: "model-one, model-two", auth: "keep"})
    |> render_submit()

    render_async(view)
    stage_model(view, "onboarding-stub", "model-two", %{class: "frontier"})
    open_specs(view, "onboarding-stub", "model-two")

    view
    |> form("#model-specs-form", specs: %{capabilities: ["tools", "vision"]})
    |> render_change()

    save_review(view)
    assert Capability.describe("onboarding-stub", "model-two").class == :frontier
    assert Capability.supports?("onboarding-stub", "model-two", :vision)
    refute Capability.supports?("onboarding-stub", "model-two", :audio)

    stage_new_profile(conn, Ixway.Gateway.Routing.Live,
      profile: %{
        name_suffix: "onboarding",
        display_name: "Team assistant",
        capability: "standard",
        location: "any",
        mode: "enforce",
        pin: "true",
        targets: [Jason.encode!(["onboarding-stub", "model-one"])]
      },
      opts: %{objective: "latency"}
    )

    {:ok, view, _} = live(conn, ~p"/configure/routing")
    assert has_element?(view, "#routing-profiles", "ixway/onboarding")
    assert {:ok, %{pin: true}} = Registry.intent("ixway/onboarding")

    view |> element("#routing-profile-ixway-onboarding-edit") |> render_click()
    assert has_element?(view, "#routing-profile-title", "ixway/onboarding")
    refute has_element?(view, "#profile_name")
    {:ok, view, _} = live(conn, ~p"/configure/access?tab=credentials&new=key")

    html =
      view
      |> form("#mint-key-form",
        key: %{
          name: "onboarding-client",
          default_intent: "ixway/onboarding",
          scope: "profiles",
          allowed_intents: ["ixway/onboarding"],
          raw_capture: "false"
        }
      )
      |> render_submit()

    assert has_element?(view, "#client-configuration", "ixway/onboarding")
    [token] = Regex.run(~r/ixk_[A-Za-z0-9_-]+/, html)
    assert Repo.one!(Key).allowed_intents == ["ixway/onboarding"]

    listing =
      Plug.Test.conn(:get, "/v1/models")
      |> put_req_header("x-ixway-key", token)
      |> Gateway.call([])

    assert Enum.map(Jason.decode!(listing.resp_body)["data"], & &1["id"]) == ["ixway/onboarding"]

    body =
      Jason.encode!(%{
        model: "ixway/onboarding",
        max_tokens: 16,
        messages: [%{role: "user", content: "Hi"}]
      })

    response =
      Plug.Test.conn(:post, "/v1/messages", body)
      |> put_req_header("x-ixway-key", token)
      |> Gateway.call([])

    assert response.status == 200
    Ixway.Observe.sync()

    assert_receive {:stub_hit, "happy-json", %{headers: headers, body: forwarded}}
                   when forwarded != ""

    assert {"x-api-key", "onboarding-test-secret"} in headers
    refute Enum.any?(headers, fn {_, value} -> value == token end)
    assert Jason.decode!(forwarded)["model"] == "model-one"
    view |> element("button[phx-click=dismiss_minted]") |> render_click()
    refute render(view) =~ token
  end

  test "the filter and the show control combine with search", %{conn: conn} do
    model_inventory()
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")

    assert has_element?(view, "#provider-models-count", "Showing 4 of 4")

    view |> form("#model-filter", filter: %{query: "SHARED"}) |> render_change()
    assert has_element?(view, model_selector("first", "shared"))
    assert has_element?(view, model_selector("second", "shared"))
    refute has_element?(view, model_selector("first", "small"))

    view |> form("#model-filter", filter: %{query: "second/"}) |> render_change()
    refute has_element?(view, model_selector("first", "shared"))
    assert has_element?(view, model_selector("second", "shared"))

    view |> form("#model-filter", filter: %{query: "", show: "self_hosted"}) |> render_change()
    assert has_element?(view, model_selector("first", "unknown"))

    view |> form("#model-filter", filter: %{query: "no-such-model"}) |> render_change()
    refute has_element?(view, "#provider-model-table tbody tr")
    assert has_element?(view, "#provider-models", "No models match this filter")
    assert has_element?(view, "#model-filter-provider[multiple]")
  end

  test "model cards are imported with models and catalog suggestions can be explicitly restored",
       %{conn: conn} do
    model = "nvidia/nemotron-3.5-lightning-30b-a3b"

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "nvidia-cards",
                 "provider" => "nvidia",
                 "engine" => "cloud",
                 "models" => model,
                 "auth" => "client_passthrough"
               },
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
    open_specs(view, "nvidia-cards", model)
    assert has_element?(view, "#model-specs-card", "Source: llmdb:nvidia:")
    refute has_element?(view, "#model-specs-import-card")

    assert {:ok, _} =
             Connections.save_models(
               [
                 %{
                   "backend" => "nvidia-cards",
                   "model" => model,
                   "class" => "standard",
                   "model_card" => nil
                 }
               ],
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
    open_specs(view, "nvidia-cards", model)
    assert has_element?(view, "#model-specs-card", "Source: llmdb:nvidia:")
    view |> element("#model-specs-import-card") |> render_click()
    assert has_element?(view, "#review-bar-count", "1 unsaved change")
    refute Enum.find(GatewayConfig.editable()["model_cards"], &(&1["model"] == model))["card"]
    save_review(view)
    assert Capability.describe("nvidia-cards", model).class == :standard

    card =
      Enum.find(GatewayConfig.editable()["model_cards"], &(&1["model"] == model))["card"]

    assert card["revision"] =~ "sha256:"
    open_specs(view, "nvidia-cards", model)
    refute has_element?(view, "#model-specs-import-card")
  end

  test "imported model-card text is escaped and ordinary row edits retain operator text", %{
    conn: conn
  } do
    model_inventory()

    card = %{
      "description" => "<script>untrusted model card</script>",
      "evidence_ref" => "operator:reviewed",
      "revision" => "manual-1"
    }

    assert {:ok, _} =
             Connections.save_models(
               [
                 %{
                   "backend" => "first",
                   "model" => "small",
                   "class" => "light",
                   "model_card" => card
                 }
               ],
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    open_specs(view, "first", "small")
    assert has_element?(view, "#model-specs-card", "<script>untrusted model card</script>")
    refute has_element?(view, "#model-specs-card script")
    stage_model(view, "first", "small", %{class: "standard"})
    save_review(view)

    declaration =
      Enum.find(
        GatewayConfig.editable()["model_cards"],
        &(&1["backend"] == "first" and &1["model"] == "small")
      )

    assert declaration["card"] == card
  end

  test "row changes stage, clear the last capability and survive remount once saved", %{
    conn: conn
  } do
    model_inventory()
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    row = model_selector("first", "small")
    refute has_element?(view, row <> "-form button")
    assert has_element?(view, row <> "-form[phx-change=stage_model]")

    stage_model(view, "first", "small", %{class: "standard"})
    assert Capability.describe("first", "small").class == :light
    open_specs(view, "first", "small")

    view
    |> element("#model-specs-form")
    |> render_change(%{
      "specs" => %{"backend" => "first", "model" => "small", "capabilities" => [""]}
    })

    save_review(view)

    assert Capability.describe("first", "small").class == :standard
    refute Capability.supports?("first", "small", :tools)
    {:ok, reloaded, _} = live(conn, ~p"/configure/providers?tab=local")
    assert has_element?(reloaded, row <> "-class input[value=standard][checked]")
    open_specs(reloaded, "first", "small")
    refute has_element?(reloaded, "#model-specs-capabilities-pick option[selected]")
  end

  test "a refused class names its model and a corrected change saves", %{conn: conn} do
    model_inventory()
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    row = model_selector("first", "small")

    view |> form(row <> "-form") |> render_change(%{"model" => %{"class" => "invalid"}})
    save_review(view)
    assert has_element?(view, "#review-dialog [data-editor-error]", "quality class for small")
    assert Capability.describe("first", "small").class == :light

    stage_model(view, "first", "small", %{class: "frontier"})
    view |> element("#review-dialog-save") |> render_click()
    assert Capability.describe("first", "small").class == :frontier
    refute has_element?(view, "#review-bar")
  end

  defp model_selector(backend, model),
    do: "#model-" <> Base.url_encode64(Jason.encode!([backend, model]), padding: false)

  test "Codex capabilities are prefilled and edited in Model specs", %{conn: conn} do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "codex-defaults",
                 "provider" => "openai_codex",
                 "engine" => "cloud",
                 "models" => "gpt-6.1-sol",
                 "auth" => "client_passthrough"
               },
               nil
             )

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
    open_specs(view, "codex-defaults", "gpt-6.1-sol")
    pick = "#model-specs-capabilities-pick"
    assert has_element?(view, pick <> " option[value=tools][selected]")
    assert has_element?(view, pick <> " option[value=vision][selected]")
    refute has_element?(view, pick <> " option[value=audio][selected]")

    view |> form("#model-specs-form", specs: %{capabilities: ["completion"]}) |> render_change()
    stage_model(view, "codex-defaults", "gpt-6.1-sol", %{class: "standard"})
    save_review(view)
    refute Capability.supports?("codex-defaults", "gpt-6.1-sol", :tools)
    assert Capability.describe("codex-defaults", "gpt-6.1-sol").class == :standard
  end

  describe "saving a routing profile" do
    test "a refusal names each model and condition before and at save", %{conn: conn} do
      model_inventory()
      {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")

      view
      |> form("#routing-profile-form",
        profile: %{
          name_suffix: "refused",
          capability: "frontier",
          targets_present: "1",
          targets: [
            Jason.encode!(["first", "small"]),
            Jason.encode!(["first", "unknown"]),
            Jason.encode!(["first", "shared"])
          ]
        }
      )
      |> render_change()

      problem = "#review-bar-problem"
      assert has_element?(view, problem, "first / small: declared Light, below this profile")
      assert has_element?(view, problem, "first / unknown: no quality class is declared for it")
      refute has_element?(view, problem, "first / shared")

      save_review(view)
      assert has_element?(view, "#review-dialog", "first / small")
      assert Registry.intent("ixway/refused") == :error
    end

    @tag token_method: "magic_link"
    test "an operator can draft a new profile and verify at Save", %{conn: conn, user: user} do
      model_inventory()
      {:ok, view, _} = live(conn, ~p"/configure/routing")
      refute has_element?(view, "#settings-reauthenticate")
      view |> element("#routing-profile-new") |> render_click()
      assert_patch(view, ~p"/configure/routing?profile=new")

      view
      |> form("#routing-profile-form",
        profile: %{
          name_suffix: "verify",
          targets_present: "1",
          strategy: inspect(Ixway.Gateway.Routing.Pool),
          capability: "standard",
          targets: [Jason.encode!(["first", "shared"])]
        }
      )
      |> render_change()

      refute has_element?(view, "#review-bar-problem")
      save_review(view)
      assert has_element?(view, "#review-verify")
      assert Registry.intent("ixway/verify") == :error

      login_link =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#review-verify-sign-in")
        |> LazyHTML.attribute("href")
        |> hd()

      %{"return_to" => target} =
        login_link |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      Ixway.AccountsFixtures.set_password(user)

      login =
        post(conn, ~p"/users/log-in",
          user: %{
            email: user.email,
            password: Ixway.AccountsFixtures.valid_user_password(),
            return_to: target
          }
        )

      assert redirected_to(login) == target
      {:ok, resumed, _} = live(login, target)
      assert has_element?(resumed, "#routing-profile-ixway-verify-edit")
      assert {:ok, _profile} = Registry.intent("ixway/verify")
    end

    @tag token_method: "magic_link"
    test "a profile review carries its draft to required authenticator setup", %{conn: conn} do
      key = "security.require_mfa_for_authority_roles"
      on_exit(fn -> SettingsCache.delete(key) end)
      {:ok, _} = Settings.put(key, true)
      model_inventory()

      view =
        stage_new_profile(conn, Ixway.Gateway.Routing.Pool,
          profile: %{
            name_suffix: "enroll",
            capability: "standard",
            targets: [Jason.encode!(["first", "shared"])]
          }
        )

      assert has_element?(view, "#review-verify-enroll", "Account settings")
      refute has_element?(view, "#review-verify-form, #review-verify-sign-in")

      href =
        view
        |> element("#review-verify-enroll")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a")
        |> LazyHTML.attribute("href")
        |> hd()

      assert %URI{path: "/users/security", query: query} = URI.parse(href)
      assert %{"return_to" => target} = URI.decode_query(query)
      assert target == IxwayWeb.UserAuth.safe_return_to(target)
      assert %URI{path: "/configure/routing", query: carried} = URI.parse(target)
      assert %{"draft" => token} = URI.decode_query(carried)
      assert Review.token?(token)
      assert Registry.intent("ixway/enroll") == :error
    end

    test "every profile opens its editor and its decisions", %{conn: conn} do
      model_inventory()

      saved =
        stage_new_profile(conn, Ixway.Gateway.Routing.Pool,
          profile: %{
            name_suffix: "linked",
            capability: "standard",
            targets: [Jason.encode!(["first", "shared"])]
          }
        )

      # Saving a new profile moves the editor to it: its name is the title,
      # the address names it and the chosen strategy stays chosen.
      assert_patch(saved, ~p"/configure/routing?profile=ixway%2Flinked")
      assert has_element?(saved, "#routing-profile-title", "ixway/linked")
      refute has_element?(saved, "#profile_name")
      assert has_element?(saved, "#strategy-pool input[checked]")

      {:ok, view, _} = live(conn, ~p"/configure/routing")
      row = "#routing-profile-ixway-linked"
      menu = row <> "-menu-items[popover=auto][role=menu]"

      # A row click opens the editor: the row link is the profile itself.
      assert has_element?(
               view,
               ~s(#routing-profiles-row-ixway-linked a[data-row-link][href="/configure/routing?profile=ixway%2Flinked"]),
               "ixway/linked"
             )

      # Flow opens directly. The other profile actions live in the row menu.
      decisions = ~s([href="/routing?profile=ixway%2Flinked&via=cfg_routing"])

      assert has_element?(
               view,
               "#{menu} a[role=menuitem]#{row}-decisions" <> decisions,
               "Decisions"
             )

      refute has_element?(view, "#{row}-decisions[data-row-link]")
      assert has_element?(view, "#{menu} [role=menuitem]#{row}-edit", "Edit")
      assert has_element?(view, "#{menu} [role=menuitem]#{row}-replay", "Draft replay")
      assert has_element?(view, "#{row}-flow[aria-label]", "Flow")
      view |> element("#{row}-flow") |> render_click()
      assert_patch(view, "/configure/routing?profile=ixway%2Flinked&view=flow")
      assert has_element?(view, "#routing-flow")
      view |> element("#routing-profile-back") |> render_click()

      # Adding a profile is the panel header's Add button.
      assert has_element?(
               view,
               "#routing-profile-setup button#routing-profile-new",
               "Add routing profile"
             )

      view |> element("#routing-profile-new") |> render_click()
      assert_patch(view, "/configure/routing?profile=new")
    end

    test "a profile on any shipped strategy opens in the editor, not the JSON document", %{
      conn: conn
    } do
      model_inventory()

      staged = %{
        "name" => "ixway/staged",
        "capability" => "standard",
        "mode" => "shadow",
        "targets" => [%{"backend" => "first", "model" => "shared"}],
        "strategy" => %{"module" => "Ixway.Gateway.Routing.Stage", "opts" => %{}}
      }

      document = Map.put(GatewayConfig.editable(), "intents", [staged])
      assert {:ok, _} = Settings.put("gateway.topology", document, nil)

      {:ok, view, _} = live(conn, ~p"/configure/routing")
      assert %{"strategy" => "Stage" <> _} = profile_row(view, "ixway/staged")
      refute has_element?(view, "#routing-profiles a", "Edit (Advanced)")

      view |> element("#routing-profile-ixway-staged-edit") |> render_click()
      assert has_element?(view, "#strategy-stage input[checked]")
      assert has_element?(view, "#routing-strategy-options [data-option=confidence_threshold]")
    end
  end

  # A new routing profile through the editor and the review bar.
  defp stage_new_profile(conn, strategy, params) do
    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")

    view
    |> form("#routing-profile-form",
      profile: Map.merge(%{targets_present: "1", strategy: inspect(strategy)}, params[:profile])
    )
    |> render_change()

    if opts = params[:opts],
      do: view |> form("#routing-profile-form", profile: %{opts: opts}) |> render_change()

    refute has_element?(view, "#review-bar-problem")
    IxwayWeb.ConfigureReview.save_review(view)
    view
  end

  defp model_inventory do
    for {id, models} <- [{"first", "shared, small, unknown"}, {"second", "shared"}] do
      assert {:ok, _} =
               Connections.add_provider(
                 %{
                   "id" => id,
                   "models" => models,
                   "engine" => "local",
                   "dialect" => "openai_chat",
                   "base_url" => "http://localhost:1",
                   "auth" => "none"
                 },
                 nil
               )
    end

    assert {:ok, _} =
             Connections.save_models(
               [
                 %{
                   "backend" => "first",
                   "model" => "shared",
                   "class" => "frontier",
                   "capabilities" => ["tools", "vision"]
                 },
                 %{
                   "backend" => "first",
                   "model" => "small",
                   "class" => "light",
                   "capabilities" => ["tools"]
                 },
                 %{
                   "backend" => "second",
                   "model" => "shared",
                   "class" => "frontier",
                   "capabilities" => ["tools", "vision"]
                 }
               ],
               nil
             )
  end

  test "a failed provider form never echoes submitted credentials", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")

    view |> element("#new-provider") |> render_click()

    view |> element("#new-provider-all-fields") |> render_click()

    html =
      view
      |> form("#provider-form",
        provider: %{
          id: "invalid",
          provider: "",
          engine: "cloud",
          models: "model",
          auth: "new_secret",
          credential: "do-not-render-this"
        }
      )
      |> render_submit()

    refute html =~ "do-not-render-this"
    assert Repo.aggregate(Secret, :count) == 0
  end

  defp stage_model(view, backend, model, fields) do
    view
    |> form(model_selector(backend, model) <> "-form", model: fields)
    |> render_change()
  end

  defp open_specs(view, backend, model),
    do: view |> element(model_selector(backend, model) <> "-specs") |> render_click()

  defp profile_row(view, name),
    do: IxwayWeb.GridHelpers.find_row(view, "routing-profiles", "name", name)
end
