defmodule IxwayWeb.ConfigureProvidersTest do
  @moduledoc """
  Gateway › Providers & Models end to end on an empty topology: the
  Add-provider wizard for an Anthropic key and a local Ollama engine, against
  stub upstreams on loopback (no real network, no real credential), the
  wizard's refusals and draft survival, and the models table and Model
  specs staging into the review bar.
  """
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  use Oban.Testing, repo: Ixway.Repo

  alias Ixway.Accounts.Scope
  alias Ixway.Capabilities
  alias Ixway.Capabilities.{Aliases, Current, SeedWorker}
  alias Ixway.Capabilities.Source.EpochAI
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Operator.{Connections, Secret, Secrets, SecretsCache, Setting, Settings}
  alias Ixway.Operator.SettingsCache
  alias Ixway.Pricing.Table
  alias Ixway.Repo
  alias IxwayWeb.Configure.ProvidersModels

  @key "sk-ant-wizard-test-0123456789"

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    :ets.delete(SettingsCache.table(), "routing.profiles")
    Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      :ets.delete(SettingsCache.table(), "routing.profiles")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()

      for {name, _} <- :ets.tab2list(SecretsCache.table()),
          String.starts_with?(name, "provider."),
          do: SecretsCache.delete(name)
    end)

    owner = self()

    plug = fn conn, opts ->
      IxwayWeb.ProvidersUpstreamStub.call(Plug.Conn.put_private(conn, :test_pid, owner), opts)
    end

    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    {:ok, upstream: "http://127.0.0.1:#{port}"}
  end

  test "an empty local or cloud tab leads directly into the provider wizard", %{conn: conn} do
    for tab <- ~w(local cloud) do
      {:ok, view, _} = live(conn, IxwayWeb.Configure.tab_path("providers", tab))
      assert has_element?(view, "#empty-provider-tab", "No #{tab} providers yet")
      refute has_element?(view, "#provider-summary")
      refute has_element?(view, "#fleet-imports")
      refute has_element?(view, "#topology-catalogue-status")
      view |> element("#empty-provider-tab #new-provider") |> render_click()
      assert has_element?(view, "#provider-wizard-step-1.is-current")
      assert has_element?(view, "#provider-wizard", "Add a #{String.capitalize(tab)} Provider")
      refute has_element?(view, "#provider-wizard-kinds a", "Connect a subscription")
      refute has_element?(view, "#provider-wizard-kinds a", "Connect a local engine")
    end
  end

  test "an empty subscription tab offers enrollment and opens ChatGPT only when chosen", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/configure/providers")
    assert has_element?(view, "#empty-provider-tab", "No subscriptions connected")

    for hidden <-
          ~w(managed-subscriptions subscription-owner-management individual-subscription-allowances provider-summary fleet-imports) do
      refute has_element?(view, "##{hidden}")
    end

    assert_no_page_diff(view, backends_refresh?: false)
    view |> element("#new-provider", "Add subscription") |> render_click()

    assert has_element?(
             view,
             "#provider-kind-chatgpt[data-phx-link=patch][href='/configure/providers?new=chatgpt']"
           )

    render_patch(view, "/configure/providers?new=chatgpt")
    assert has_element?(view, "#managed-subscriptions #codex-device-start")
    refute has_element?(view, "#provider-wizard")
    refute has_element?(view, "#empty-provider-tab")
    render_patch(view, "/configure/providers")
    assert has_element?(view, "#empty-provider-tab")
    refute has_element?(view, "#managed-subscriptions")
  end

  defp open_wizard(conn, kind) do
    {:ok, view, _} =
      live(
        conn,
        IxwayWeb.Configure.tab_path("providers", if(kind == "ollama", do: "local", else: "cloud"))
      )

    view |> element("#new-provider") |> render_click()
    assert has_element?(view, "#provider-wizard-step-1.is-current")
    view |> element("#provider-kind-#{kind}") |> render_click()
    assert has_element?(view, "#provider-wizard-step-2.is-current")
    view
  end

  defp check(view, params) do
    view |> form("#provider-wizard-form", provider: params) |> render_change()
    html = view |> form("#provider-wizard-form") |> render_submit()
    render_async(view)
    html
  end

  describe "the Add-provider wizard" do
    test "adds an Anthropic key provider end to end", %{conn: conn, upstream: upstream} do
      view = open_wizard(conn, "anthropic")
      refute has_element?(view, "#provider-wizard-compose-host")

      html = check(view, %{id: "anthropic-prod", base_url: upstream, credential: @key})
      refute html =~ @key
      assert_received {:models_read, [@key]}

      # Step 3: the discovered models, the older snapshot left off.
      assert has_element?(view, "#provider-wizard-step-2.is-done", "connection ✓ · 3 models")
      assert has_element?(view, "#provider-wizard-step-3.is-current")
      assert has_element?(view, "#provider-wizard-models", "Discovered Models · 3")
      refute has_element?(view, "#provider-wizard-model-2")
      assert has_element?(view, "#provider-wizard-will-write", "2 enabled models, 1 left off")
      assert has_element?(view, "#provider-wizard-will-write", "No routing profile changes")
      refute render(view) =~ @key

      view
      |> form("#provider-wizard-model-form",
        models: %{
          "0" => %{enabled: "true", class: "frontier"},
          "1" => %{enabled: "true", class: "standard"}
        }
      )
      |> render_change()

      # Step 4: the seed's own reading of these catalogue models. It loads
      # their standard request's rates (ADR-0277), so the preview shows them.
      view |> element("#provider-wizard-continue") |> render_click()
      assert has_element?(view, "#provider-wizard-step-4.is-current")
      assert has_element?(view, "#provider-wizard-price-claude-sonnet-5-5", "$2.00 / $10.00")
      refute has_element?(view, "#provider-wizard-price-claude-opus-5-5", "unpriced")
      assert Repo.aggregate(Setting, :count) == 0
      assert Repo.aggregate(Secret, :count) == 0

      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)

      refute has_element?(view, "#provider-wizard")
      assert has_element?(view, "#connection-anthropic-prod", "Anthropic · API key · cloud")
      assert has_element?(view, "#connection-anthropic-prod-models", "2 models")

      assert {:ok, backend} = Registry.backend("anthropic-prod")
      assert backend.models == ["claude-opus-5-5", "claude-sonnet-5-5"]
      assert {:api_key, {:secret, secret}} = backend.auth
      assert {:ok, @key} = Secrets.fetch(secret)
      assert Repo.aggregate(Secret, :count) == 1

      declared = Settings.value!("gateway.topology")["declared_capabilities"]

      assert %{"class" => "frontier"} =
               Enum.find(declared, &(&1["model"] == "claude-opus-5-5"))

      refute render(view) =~ @key
    end

    test "adds a local Ollama engine with no credential", %{conn: conn, upstream: upstream} do
      view = open_wizard(conn, "ollama")
      assert has_element?(view, "#provider-wizard-auth option[value=none][selected]")
      assert has_element?(view, "#provider-wizard-compose-host", "host.docker.internal")
      check(view, %{id: "gpu-box", base_url: upstream})

      assert has_element?(view, "#provider-wizard-models", "Discovered Models · 2")
      assert has_element?(view, "#provider-wizard-will-write", "self-hosted")
      assert has_element?(view, "#provider-wizard-will-write", "No credential")

      view
      |> form("#provider-wizard-model-form",
        models: %{"0" => %{enabled: "true", class: "standard"}, "1" => %{enabled: "false"}}
      )
      |> render_change()

      view |> element("#provider-wizard-continue") |> render_click()
      assert has_element?(view, "#provider-wizard-price-qwen3-coder\\:30b", "$0.00 / $0.00")
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)

      assert {:ok, %{auth: :none, models: ["qwen3-coder:30b"]} = backend} =
               Registry.backend("gpu-box")

      assert backend.location == :local
      assert Repo.aggregate(Secret, :count) == 0
      assert has_element?(view, "#connection-gpu-box", "self-hosted")

      # The table lists both, the second off, and the default local rates are explicit.
      qwen = row("gpu-box", "qwen3-coder:30b")
      assert has_element?(view, qwen, "$0.00 / $0.00")
      assert has_element?(view, qwen <> "-enabled[checked]")
      refute has_element?(view, row("gpu-box", "gpt-oss:120b") <> "-enabled[checked]")
    end

    test "a local model the pricing policy leaves unpriced previews as unpriced", %{
      conn: conn,
      upstream: upstream
    } do
      {:ok, _} = Settings.put("pricing.local_tokens", "unpriced")
      on_exit(fn -> :ets.delete(SettingsCache.table(), "pricing.local_tokens") end)

      view = open_wizard(conn, "ollama")
      check(view, %{id: "gpu-box", base_url: upstream})

      view
      |> form("#provider-wizard-model-form",
        models: %{"0" => %{enabled: "true", class: "standard"}, "1" => %{enabled: "false"}}
      )
      |> render_change()

      # Before ADR-0300 the preview assumed every local model had a rate and
      # raised on one without.
      view |> element("#provider-wizard-continue") |> render_click()

      assert has_element?(
               view,
               "#provider-wizard-price-qwen3-coder\\:30b",
               "unpriced · no local token rate declared"
             )

      assert has_element?(view, "#provider-wizard-prices", "unpriced until you declare a rate")
    end
  end

  describe "the OpenAI model picker" do
    @astra "gpt-6.2-astra"
    @fine_tune "ft:gpt-4.1:acme-research-laboratory:customer-support-triage-v3:AbCdEf12"

    defp open_openai(conn, upstream) do
      view = open_wizard(conn, "openai")

      check(view, %{
        id: "openai-prod",
        base_url: upstream <> "/openai",
        credential: "sk-openai-wizard-0123456789"
      })

      if has_element?(view, "#provider-wizard-model-selection") do
        view
        |> form("#provider-wizard-model-selection", provider: %{follow_catalogue: "false"})
        |> render_change()
      end

      assert has_element?(view, "#provider-wizard-models", "Discovered Models · 4")
      view
    end

    defp enabled?(view, index),
      do: has_element?(view, "#provider-wizard-model-#{index}-enabled[checked]")

    test "each row shows labeled input and output prices from the review's lookup", %{
      conn: conn,
      upstream: upstream
    } do
      view = open_openai(conn, upstream)

      # Flat catalogue rates, labeled with currency, unit and what they are.
      flat = "#provider-wizard-model-1-price"
      assert has_element?(view, flat, "Input $2.00 / 1M tokens")
      assert has_element?(view, flat, "Output $8.00 / 1M tokens")
      assert has_element?(view, flat, "USD, catalogue reference")

      # Both published length bands, not "conditional".
      banded = "#provider-wizard-model-0-price"
      assert has_element?(view, banded, "≤ 272,000 input tokens: Input $8.00 / 1M tokens")
      assert has_element?(view, banded, "Output $40.00 / 1M tokens")
      assert has_element?(view, banded, "> 272,000 input tokens: Input $16.00 / 1M tokens")
      assert has_element?(view, banded, "Output $60.00 / 1M tokens")
      assert has_element?(view, banded, "unpriced until you add a route tariff")

      # A model the catalogue does not list says so, and its full ID is on the page.
      assert has_element?(
               view,
               "#provider-wizard-model-2-price",
               "Unpriced · not in the catalogue"
             )

      assert has_element?(view, "#provider-wizard-model-2 label", @fine_tune)

      # Prices never change the selection or write anything.
      assert enabled?(view, 0) and enabled?(view, 1) and enabled?(view, 2)
      assert Repo.aggregate(Setting, :count) == 0

      # The Prices step shows the same rates, the bands with their cache meters.
      view |> element("#provider-wizard-continue") |> render_click()
      assert has_element?(view, "#provider-wizard-price-gpt-4\\.1", "$2.00 / $8.00")
      bands = "#provider-wizard-bands-gpt-6\\.2-astra"
      assert has_element?(view, bands, "≤ 272,000")
      assert has_element?(view, bands, "> 272,000")
      assert has_element?(view, bands, "$16.00")
      assert has_element?(view, bands, "$60.00")
      assert has_element?(view, bands, "Cache read")
      assert has_element?(view, bands, "Standard processing · USD per 1M tokens")
      assert has_element?(view, bands <> " a[href$='#route-tariffs']", "add a route tariff")
      refute has_element?(view, "#provider-wizard-price-gpt-6\\.2-astra", "conditional")

      assert has_element?(
               view,
               "#provider-wizard-will-write",
               "Length-banded prices for 1 model are shown, not loaded"
             )

      # Save loads the flat rate only; the banded reference produces no price.
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)
      now = DateTime.utc_now()
      assert {:ok, _} = Table.resolve("gpt-4.1", "input", now, "openai-prod")
      assert :unpriced = Table.resolve(@astra, "input", now, "openai-prod")
    end

    test "Disable all clears the list, hidden snapshots too, and keeps quality choices", %{
      conn: conn,
      upstream: upstream
    } do
      view = open_openai(conn, upstream)

      # Starts fully selected, with the older snapshot hidden and off.
      refute has_element?(view, "#provider-wizard-model-3")
      assert has_element?(view, "#provider-wizard-hidden-note", "Disable all clears them too")
      assert has_element?(view, "#provider-wizard-disable-all", "Disable all")
      refute has_element?(view, "#provider-wizard-enable-all")

      view
      |> form("#provider-wizard-model-form",
        models: %{"1" => %{enabled: "true", class: "frontier"}}
      )
      |> render_change()

      view |> element("#provider-wizard-disable-all") |> render_click()
      refute enabled?(view, 0) or enabled?(view, 1) or enabled?(view, 2)
      refute has_element?(view, "#provider-wizard-disable-all")
      # Enabling says which rows it covers while snapshots are hidden.
      assert has_element?(view, "#provider-wizard-enable-all", "Enable 3 shown")
      assert has_element?(view, "#provider-wizard-model-1-class-3[checked]")
      assert has_element?(view, "#provider-wizard-will-write", "0 enabled models, 4 left off")

      # Clearing touches only the rows: the picker stays on specific models.
      assert has_element?(view, "#provider-wizard-model-form")

      # One model on: a mixed selection offers both actions.
      view
      |> form("#provider-wizard-model-form",
        models: %{"1" => %{enabled: "true", class: "frontier"}}
      )
      |> render_change()

      assert has_element?(view, "#provider-wizard-disable-all")
      assert has_element?(view, "#provider-wizard-enable-all")

      # Enable shown leaves the hidden snapshot off.
      view |> element("#provider-wizard-enable-all") |> render_click()
      assert enabled?(view, 0) and enabled?(view, 1) and enabled?(view, 2)
      view |> element("#provider-wizard-show-all") |> render_click()
      refute enabled?(view, 3)
      assert has_element?(view, "#provider-wizard-enable-all", "Enable all")

      # With everything shown, Enable all reaches the snapshot.
      view |> element("#provider-wizard-enable-all") |> render_click()
      assert enabled?(view, 3)
      refute has_element?(view, "#provider-wizard-enable-all")

      # Clear the long list, keep one model, save just that one.
      view |> element("#provider-wizard-disable-all") |> render_click()

      view
      |> form("#provider-wizard-model-form",
        models: %{"1" => %{enabled: "true", class: "frontier"}}
      )
      |> render_change()

      assert has_element?(view, "#provider-wizard-will-write", "1 enabled model, 3 left off")
      view |> element("#provider-wizard-continue") |> render_click()
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)

      assert {:ok, backend} = Registry.backend("openai-prod")
      assert backend.models == ["gpt-4.1"]
      declared = Settings.value!("gateway.topology")["declared_capabilities"]
      assert %{"class" => "frontier"} = Enum.find(declared, &(&1["model"] == "gpt-4.1"))
    end

    test "every row keeps its toggle, ID and quality selector in the same grid", %{
      conn: conn,
      upstream: upstream
    } do
      view = open_openai(conn, upstream)
      view |> element("#provider-wizard-show-all") |> render_click()

      for index <- 0..3 do
        row = "#provider-wizard-model-#{index}"
        assert has_element?(view, ".\\@container > " <> row <> ".grid")

        assert has_element?(
                 view,
                 row <> " > div.\\@lg\\:col-\\[3\\/4\\] #provider-wizard-model-#{index}-class"
               )

        assert has_element?(
                 view,
                 row <> " > div.\\@lg\\:col-\\[2\\/4\\] #provider-wizard-model-#{index}-price"
               )
      end

      # The full ID wraps instead of truncating, and names its toggle.
      assert has_element?(
               view,
               "#provider-wizard-model-2 label[for=provider-wizard-model-2-enabled]",
               @fine_tune
             )

      refute has_element?(view, "#provider-wizard-model-2 .truncate")
      assert has_element?(view, "#provider-wizard-model-3 label", "older snapshot")
    end
  end

  describe "subscription presets" do
    test "a Go key saves only the selected chat models as a subscription", %{
      conn: conn,
      upstream: upstream
    } do
      {:ok, view, _} = live(conn, "/configure/providers?new=backend&tab=subscriptions")
      view |> element("#provider-kind-opencode-go") |> render_click()
      check(view, %{base_url: upstream, credential: "synthetic-go-plan-key"})

      assert has_element?(view, "#provider-wizard-models", "Discovered Models · 2")
      refute has_element?(view, "#provider-wizard-model-selection")
      assert has_element?(view, "#provider-wizard-will-write", "1 enabled model, 1 left off")
      view |> element("#provider-wizard-continue") |> render_click()
      assert has_element?(view, "#subscription-review", "remaining quota is unknown")
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)

      refute has_element?(view, "#empty-provider-tab")
      assert has_element?(view, "#subscription-owner-management")
      assert {:ok, backend} = Registry.backend("opencode-go")
      assert backend.models == ["glm-5.3"]
      assert backend.provider == :opencode_go
      assert backend.subscription["model_selection"] == "selected"
      assert backend.subscription["quota"] == "optional"
    end

    test "a coding plan can save reviewed IDs when the model list is unavailable", %{
      conn: conn,
      upstream: upstream
    } do
      {:ok, view, _} = live(conn, "/configure/providers?new=backend&tab=subscriptions")
      view |> element("#provider-kind-zai-coding-plan") |> render_click()
      check(view, %{base_url: upstream, credential: "synthetic-coding-plan-key"})
      view |> element("#provider-wizard-skip-check") |> render_click()
      assert has_element?(view, "#provider_models[value='glm-5.4']")
      view |> form("#provider-wizard-typed-models", provider: %{models: ""}) |> render_change()
      view |> element("#provider-wizard-continue") |> render_click()

      assert has_element?(
               view,
               "#provider-wizard",
               "Choose a model available on your subscription."
             )

      view
      |> form("#provider-wizard-typed-models", provider: %{models: "my-allowed-glm"})
      |> render_change()

      view |> element("#provider-wizard-continue") |> render_click()
      assert has_element?(view, "#subscription-review", "fresh quota reading from Z.AI")
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)
      assert {:ok, backend} = Registry.backend("zai-coding-plan")
      assert backend.models == ["my-allowed-glm"]
      assert backend.subscription["adapter"] == "zai"
      assert backend.subscription["quota"] == "required"
    end
  end

  describe "More providers" do
    defp open_more(conn, kind) do
      {:ok, view, _} = live(conn, IxwayWeb.Configure.tab_path("providers", "cloud"))
      view |> element("#new-provider") |> render_click()
      assert has_element?(view, "#provider-kind-more option[value=groq]", "Groq")
      refute has_element?(view, "#provider-kind-groq")
      view |> form("#provider-wizard-more", %{kind: kind}) |> render_change()
      assert has_element?(view, "#provider-wizard-step-2.is-current")
      view
    end

    test "a hosted preset keeps its provider identity and Bearer key", %{
      conn: conn,
      upstream: upstream
    } do
      view = open_more(conn, "xai")
      assert has_element?(view, "#provider_base_url[value='https://api.x.ai']")
      check(view, %{id: "xai-prod", base_url: upstream, credential: "xai-wizard-0123456789"})
      assert_received {:models_read, ["xai-wizard-0123456789"]}

      view
      |> form("#provider-wizard-model-form",
        models: %{"0" => %{enabled: "true", class: "standard"}, "1" => %{enabled: "false"}}
      )
      |> render_change()

      view |> element("#provider-wizard-continue") |> render_click()
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)

      assert {:ok, backend} = Registry.backend("xai-prod")
      assert backend.provider == :xai
      assert backend.dialect == :openai_chat
      assert {:bearer, {:secret, _name}} = backend.auth
    end

    test "a preset's API prefix is kept and a pasted API base is not doubled", %{
      conn: conn,
      upstream: upstream
    } do
      view = open_more(conn, "zai")
      assert has_element?(view, "#provider-wizard-api-prefix", "/api/paas/v4")

      check(view, %{
        id: "zai-prod",
        base_url: upstream <> "/api/paas/v4",
        credential: "zai-wizard-0123456789"
      })

      view |> element("#provider-wizard-skip-check") |> render_click()

      view
      |> form("#provider-wizard-typed-models", provider: %{models: "glm-5.3"})
      |> render_change()

      view |> element("#provider-wizard-continue") |> render_click()
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)

      assert {:ok, backend} = Registry.backend("zai-prod")
      assert backend.provider == :zai
      assert backend.api_prefix == "/api/paas/v4"
      assert backend.base_url == upstream
      assert Backend.api_base_url(backend) == upstream <> "/api/paas/v4"
    end
  end

  describe "the wizard's Label field" do
    test "a label set while adding names the provider beside its id", %{
      conn: conn,
      upstream: upstream
    } do
      view = open_wizard(conn, "ollama")
      check(view, %{id: "gpu-box", label: "Studio GPU", base_url: upstream})

      view
      |> form("#provider-wizard-model-form",
        models: %{"0" => %{enabled: "true", class: "standard"}, "1" => %{enabled: "false"}}
      )
      |> render_change()

      view |> element("#provider-wizard-continue") |> render_click()
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)

      assert {:ok, %{label: "Studio GPU"}} = Registry.backend("gpu-box")
      assert has_element?(view, "#connection-gpu-box-name [data-provider-label]", "Studio GPU")
      assert has_element?(view, "#connection-gpu-box-name", "gpu-box")
    end

    test "a label over 80 characters is refused on its field and saves nothing", %{
      conn: conn,
      upstream: upstream
    } do
      view = open_wizard(conn, "ollama")
      html = check(view, %{id: "gpu-box", label: String.duplicate("x", 81), base_url: upstream})

      assert html =~ "label must be at most 80 characters"
      assert has_element?(view, "#provider-wizard-form [name='provider[label]'].input-error")
      assert has_element?(view, "#provider-wizard-step-2.is-current")
      assert Registry.backend("gpu-box") == :error
    end
  end

  # A refusal names the field to fix, keeps the draft and writes nothing; the
  # corrected submission writes exactly one provider.
  describe "a refused wizard submission" do
    test "a missing or malformed key is refused on its field and saves nothing", %{
      conn: conn,
      upstream: upstream
    } do
      view = open_wizard(conn, "compatible")
      # An endpoint that lists no models.
      upstream = upstream <> "/unlisted"
      check(view, %{id: "onboarding-local", base_url: upstream})

      assert has_element?(
               view,
               "#provider-wizard [data-editor-error]",
               "choose No authentication"
             )

      assert has_element?(view, "#provider_credential.input-error[value='']")
      assert has_element?(view, "#provider_id[value='onboarding-local']")
      assert has_element?(view, "#provider_base_url[value='#{upstream}']")
      assert has_element?(view, "#provider-wizard-step-2.is-current")

      html = check(view, %{credential: "Bearer must-not-render"})
      assert has_element?(view, "#provider-wizard [data-editor-error]", "without a Bearer prefix")
      refute html =~ "must-not-render"
      refute render(view) =~ "must-not-render"

      assert Repo.aggregate(Secret, :count) == 0
      assert Repo.aggregate(Setting, :count) == 0
      assert Registry.backends() == []

      # Corrected: no credential for this endpoint, which lists no models, so
      # the IDs are typed. Exactly one provider is written.
      check(view, %{auth: "none"})
      view |> element("#provider-wizard-skip-check") |> render_click()

      view
      |> form("#provider-wizard-typed-models", provider: %{models: "onboarding-chat"})
      |> render_change()

      view |> element("#provider-wizard-continue") |> render_click()
      view |> form("#provider-wizard-save-form") |> render_submit()
      render_async(view)

      assert {:ok, %{auth: :none, models: ["onboarding-chat"]}} =
               Registry.backend("onboarding-local")

      assert length(Registry.backends()) == 1
      assert Repo.aggregate(Setting, :count) == 1
      assert Repo.aggregate(Secret, :count) == 0

      {:ok, reload, _} = live(conn, ~p"/configure/providers?tab=cloud")
      assert has_element?(reload, "#connection-onboarding-local")
    end

    test "a refusal at Save returns to the field it names", %{conn: conn, upstream: upstream} do
      view = open_wizard(conn, "ollama")
      check(view, %{id: "taken", base_url: upstream})
      view |> element("#provider-wizard-continue") |> render_click()

      # Another operator saves the same name meanwhile.
      seed_backend("taken", upstream)

      view |> form("#provider-wizard-save-form") |> render_submit()
      assert has_element?(view, "#provider-wizard-step-2.is-current")
      assert has_element?(view, "#provider-wizard [data-editor-error]", "already exists")
      assert has_element?(view, "#provider_id.input-error")
      assert length(Registry.backends()) == 1
    end
  end

  # A draft survives refresh ticks and another operator's topology change,
  # on an empty and a populated topology.
  describe "a wizard draft across refreshes and topology changes" do
    test "on an empty topology", %{conn: conn, upstream: upstream} do
      draft_survives(conn, upstream, false)
    end

    test "on a populated topology", %{conn: conn, upstream: upstream} do
      draft_survives(conn, upstream, true)
    end
  end

  defp draft_survives(conn, upstream, populated?) do
    if populated?, do: seed_backend("existing-local", upstream)
    view = open_wizard(conn, "compatible")

    view
    |> form("#provider-wizard-form",
      provider: %{
        id: "unsaved-draft",
        base_url: upstream,
        credential_name: "draft-cred",
        credential: @key
      }
    )
    |> render_change()

    for _ <- 1..3, do: send(view.pid, :refresh)
    seed_backend("other-local", upstream)
    send(view.pid, :refresh)

    assert has_element?(view, "#connection-other-local")
    assert has_element?(view, "#provider_id[value='unsaved-draft']")
    assert has_element?(view, "#provider_base_url[value='#{upstream}']")
    assert has_element?(view, "#provider_credential_name[value='draft-cred']")
    assert has_element?(view, "#provider-wizard-auth option[value=new_secret][selected]")
    refute render(view) =~ @key
    assert :error = Registry.backend("unsaved-draft")

    # The held key survives too: checking now uses it.
    check(view, %{})
    assert_received {:models_read, [@key]}

    view |> element("#provider-wizard-cancel") |> render_click()
    refute has_element?(view, "#provider-wizard")
    view |> element("#new-provider") |> render_click()
    assert has_element?(view, "#provider-wizard-step-1.is-current")
  end

  describe "the models table and Model specs" do
    setup %{upstream: upstream} do
      seed_backend("gpu-box", upstream, "qwen3-coder:30b, gpt-oss:120b", "local")
      :ok
    end

    test "the models list filters by provider and ignores an unknown one", %{
      conn: conn,
      upstream: upstream
    } do
      seed_backend("alpha-box", upstream, "alpha-model", "local")
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      gpu = row("gpu-box", "qwen3-coder:30b")
      alpha = row("alpha-box", "alpha-model")

      assert has_element?(view, ~s(#model-filter-provider option[value=""]), "All providers")
      assert has_element?(view, "#model-filter-provider option[value=gpu-box]")
      assert has_element?(view, "#model-filter-provider option[value=alpha-box]")

      view |> form("#model-filter", filter: %{provider: ["gpu-box"]}) |> render_change()
      assert has_element?(view, gpu)
      refute has_element?(view, alpha)

      view
      |> element("#model-filter")
      |> render_change(%{"filter" => %{"query" => "", "show" => "all", "provider" => "nope"}})

      assert has_element?(view, gpu)
      assert has_element?(view, alpha)
    end

    test "providers are a sortable table whose rows open the editor", %{
      conn: conn,
      upstream: upstream
    } do
      seed_backend("alpha-box", upstream, "alpha-model", "local")

      assert {:ok, _} =
               Connections.save_model_specs(
                 [
                   %{
                     "backend" => "gpu-box",
                     "model" => "qwen3-coder:30b",
                     "capabilities" => ["vision", "tools"]
                   }
                 ],
                 nil
               )

      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")

      assert has_element?(view, "table#provider-connections tr#connection-gpu-box")
      assert has_element?(view, "#connection-gpu-box-state", "Ready")
      assert has_element?(view, "#connection-gpu-box-capabilities", "tools")
      assert has_element?(view, "#connection-gpu-box-capabilities", "vision")
      refute has_element?(view, "#connection-alpha-box-capabilities", "tools")
      assert provider_order(view) == ["alpha-box", "gpu-box"]

      view |> element("#sort-provider-connections-id") |> render_click()
      assert provider_order(view) == ["gpu-box", "alpha-box"]

      view |> element("#connection-gpu-box a[data-row-link]") |> render_click()
      assert has_element?(view, "#provider-editor", "Edit gpu-box")
    end

    test "a provider row's other actions are named in its ⋯ menu, not inline", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      menu = "#connection-gpu-box-more-items[popover=auto][role=menu]"

      assert has_element?(view, "#connection-gpu-box-more-button[popovertarget]")

      for id <- ~w(edit discover drain disable delete) do
        assert has_element?(view, "#{menu} [role=menuitem]#connection-gpu-box-#{id}")
      end

      # The ⋯ button is the row's only inline button.
      refute has_element?(
               view,
               "#connection-gpu-box button:not([role=menuitem]):not(#connection-gpu-box-more-button)"
             )

      view |> element("#connection-gpu-box-edit") |> render_click()
      assert has_element?(view, "#provider-editor", "Edit gpu-box")

      # Adding a provider is the list's header button, opening the wizard dialog.
      assert has_element?(view, "button#new-provider.btn", "Add provider")
      view |> element("#new-provider") |> render_click()
      assert has_element?(view, "dialog#provider-wizard")
    end

    test "a model row opens its Model specs; its other acts are in its ⋯ menu", %{conn: conn} do
      gpu = row("gpu-box", "qwen3-coder:30b")
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")

      assert has_element?(view, "#{gpu} a[data-row-link]#{gpu}-specs")
      assert has_element?(view, "#{gpu}-menu-items [role=menuitem]#{gpu}-menu-specs")

      view |> element("#{gpu} a[data-row-link]") |> render_click()
      assert has_element?(view, "#model-specs", "qwen3-coder:30b")
    end

    test "empty upload form recovery preserves the current provider page", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      render_hook(view, "validate_codex", %{"_target" => ["codex_auth"]})
      assert has_element?(view, "#connection-gpu-box")
    end

    test "a toggle and a quality class stage into the review bar and save together", %{
      conn: conn
    } do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      qwen = row("gpu-box", "qwen3-coder:30b")
      before = Settings.revision("gateway.topology")

      view |> form(qwen <> "-form", model: %{enabled: "false"}) |> render_change()

      view
      |> form(qwen <> "-form", model: %{enabled: "false", class: "standard"})
      |> render_change()

      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert has_element?(view, qwen <> "-staged", "changed")
      assert Settings.revision("gateway.topology") == before
      assert {:ok, %{models: ["qwen3-coder:30b", "gpt-oss:120b"]}} = Registry.backend("gpu-box")

      view |> element("#review-bar-review") |> render_click()
      entry = "#review-model-gpu-box-qwen3-coder-30b"
      assert has_element?(view, entry, "qwen3-coder:30b on gpu-box")
      assert has_element?(view, entry <> " .ix-review-before", "On · No class")
      assert has_element?(view, entry <> " .ix-review-after", "Off · Standard")

      view |> element("#review-dialog-save") |> render_click()
      refute has_element?(view, "#review-bar")
      assert {:ok, %{models: ["gpt-oss:120b"]}} = Registry.backend("gpu-box")

      assert %{"class" => "standard"} =
               Enum.find(
                 Settings.value!("gateway.topology")["declared_capabilities"],
                 &(&1["model"] == "qwen3-coder:30b")
               )
    end

    test "turning a change back unstages it", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      qwen = row("gpu-box", "qwen3-coder:30b")
      view |> form(qwen <> "-form", model: %{enabled: "false"}) |> render_change()
      assert has_element?(view, "#review-bar")
      view |> form(qwen <> "-form", model: %{enabled: "true"}) |> render_change()
      refute has_element?(view, "#review-bar")
    end

    test "a model changed since it was staged is refused and nothing is saved", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      qwen = row("gpu-box", "qwen3-coder:30b")
      view |> form(qwen <> "-form", model: %{class: "frontier"}) |> render_change()

      assert {:ok, _} =
               Connections.save_model_specs(
                 [%{"backend" => "gpu-box", "model" => "qwen3-coder:30b", "class" => "light"}],
                 nil
               )

      view |> element("#review-bar-save") |> render_click()

      assert has_element?(
               view,
               "#review-dialog [data-editor-error]",
               "changed after you staged it"
             )

      assert %{"class" => "light"} =
               Enum.find(
                 Settings.value!("gateway.topology")["declared_capabilities"],
                 &(&1["model"] == "qwen3-coder:30b")
               )
    end

    test "the last enabled model cannot be turned off", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")

      view
      |> form(row("gpu-box", "qwen3-coder:30b") <> "-form", model: %{enabled: "false"})
      |> render_change()

      view
      |> form(row("gpu-box", "gpt-oss:120b") <> "-form", model: %{enabled: "false"})
      |> render_change()

      view |> element("#review-bar-save") |> render_click()

      assert has_element?(view, "#review-dialog [data-editor-error]", "Disable the provider")
      assert {:ok, %{models: ["qwen3-coder:30b", "gpt-oss:120b"]}} = Registry.backend("gpu-box")
    end

    test "Model specs shows hardware only for a self-hosted model and stages its facts", %{
      conn: conn
    } do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      qwen = row("gpu-box", "qwen3-coder:30b")
      view |> element(qwen <> "-specs") |> render_click()

      assert has_element?(view, "#model-specs", "gpu-box / qwen3-coder:30b")
      assert has_element?(view, "#model-specs-hardware")
      assert has_element?(view, "#model-specs-ttft", "—")

      view
      |> form("#model-specs-form",
        specs: %{
          profile: %{quantization: "Q4_K_M", context_tokens: "131072"},
          declared: %{ttft_ms: "380", output_tps: "92", source_ref: "bench 2026-10-20"}
        }
      )
      |> render_change()

      assert has_element?(view, "#review-bar-count", "2 unsaved changes")
      assert has_element?(view, "#model-specs-ttft [data-source=declared]")

      view |> element("#review-bar-save") |> render_click()

      assert {:ok, backend} = Registry.backend("gpu-box")

      assert %{"quantization" => "Q4_K_M", "context_tokens" => 131_072} =
               backend.model_profiles["qwen3-coder:30b"]

      assert %{"ttft_ms" => 380, "output_tps" => 92, "source_ref" => "bench 2026-10-20"} =
               Settings.value!("routing.profiles")["gpu-box/qwen3-coder:30b"]
    end

    test "local inspection stages a small observation and refreshes after checked Review", %{
      conn: conn
    } do
      owner = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})
      {:ok, view, _} = live(log_in_user(conn, owner), ~p"/configure/providers?tab=local")
      view |> element(row("gpu-box", "qwen3-coder:30b") <> "-specs") |> render_click()

      assert has_element?(
               view,
               "#model-specs-qualification:not([open])",
               "Local Trials (Optional)"
             )

      html = render(view)
      {basics, _} = :binary.match(html, "id=\"model-specs-form\"")
      {optional, _} = :binary.match(html, "id=\"model-specs-qualification\"")
      assert basics < optional
      view |> element("#model-specs-inspect-local") |> render_click()
      assert has_element?(view, "#review-bar")
      assert has_element?(view, "#local-deployment-state", "unreviewed")
      assert has_element?(view, "#model-specs-qualification", "—")
      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-dialog", "No inference or automatic routing")
      view |> element("#review-dialog-save") |> render_click()
      refute has_element?(view, "#review-bar")
      assert has_element?(view, "#local-deployment-state", "current")
      assert has_element?(view, "#local-workflow", "Attach/observe only")
      refute has_element?(view, "#local-trial-form")
      assert has_element?(view, "#model-specs-qualification", "Reviewed: Yes")
    end

    test "model review revision includes endpoint and credential dependencies" do
      document = Connections.stored_document()
      fields = %{"class" => "frontier"}
      {:ok, initial} = ProvidersModels.change(document, "gpu-box", "qwen3-coder:30b", %{}, fields)

      changed =
        update_in(document["backends"], fn rows ->
          Enum.map(rows, &Map.put(&1, "base_url", "http://127.0.0.1:1"))
        end)

      {:ok, edited} = ProvidersModels.change(changed, "gpu-box", "qwen3-coder:30b", %{}, fields)
      refute initial.revision == edited.revision
    end

    test "Model specs shows the catalogue's facts and flags a deprecated model", %{conn: conn} do
      assert {:ok, _} =
               Connections.add_provider(
                 %{
                   "id" => "anthropic-prod",
                   "provider" => "anthropic",
                   "dialect" => "anthropic",
                   "engine" => "cloud",
                   "base_url" => "https://api.anthropic.com",
                   "models" => "claude-sonnet-4-5, claude-sonnet-5-5",
                   "auth" => "env",
                   "credential_env" => "ANTHROPIC_TEST_KEY"
                 },
                 nil
               )

      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
      view |> form("#model-filter", filter: %{show: "all"}) |> render_change()
      old = row("anthropic-prod", "claude-sonnet-4-5")

      # The bundled catalogue deprecates 4.5 for 5.5; the row says so in a word.
      assert has_element?(view, old <> "-lifecycle[data-status]")
      refute has_element?(view, row("anthropic-prod", "claude-sonnet-5-5") <> "-lifecycle")
      refute has_element?(view, row("gpu-box", "qwen3-coder:30b") <> "-lifecycle")

      view |> element(old <> "-specs") |> render_click()
      assert has_element?(view, "#model-specs-catalogue")
      assert has_element?(view, "#model-specs-catalogue-knowledge", "2025-07-31")
      assert has_element?(view, "#model-specs-catalogue-input", "image")
      assert has_element?(view, "#model-specs-catalogue-tools", "yes")
      assert has_element?(view, "#model-specs-catalogue-cache_read", "$0.30")
      assert has_element?(view, "#model-specs-catalogue-reasoning_price", "—")
      assert has_element?(view, "#model-specs-catalogue-replacement", "claude-sonnet-5-5")
    end

    test "Model specs stages serving and quality class like the row does", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      qwen = row("gpu-box", "qwen3-coder:30b")
      view |> element(qwen <> "-specs") |> render_click()

      assert has_element?(view, "#model-specs-catalogue", "not in the active catalogue")

      view
      |> form("#model-specs-serving-form", model: %{enabled: "false", class: "frontier"})
      |> render_change()

      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert has_element?(view, qwen <> "-staged", "changed")
      refute has_element?(view, "#model-specs-enabled[checked]")
    end

    test "benchmarks suggest a class one click stages, and never declare it", %{conn: conn} do
      seed_benchmark("gpt-oss:120b", 0.9)
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      gpt = row("gpu-box", "gpt-oss:120b")

      assert has_element?(view, gpt <> "-benchmark", "Benchmarks suggest Frontier")
      refute has_element?(view, "#review-bar")

      view |> element(gpt <> "-benchmark") |> render_click()
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert has_element?(view, gpt <> "-benchmark", "Benchmarks agree")

      view |> element(gpt <> "-specs") |> render_click()
      assert has_element?(view, "#model-specs-benchmark-class", "Frontier")
      assert has_element?(view, "#model-specs-benchmarks", "Epoch AI")
      refute has_element?(view, "#model-specs-benchmark-use")
    end

    test "benchmark data says when it was fetched and refreshes only on request", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      refute has_element?(view, "#benchmark-freshness")

      seed_benchmark("gpt-oss:120b", 0.9)
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      assert has_element?(view, "#benchmark-freshness", "never fetched")
      refute_enqueued(worker: SeedWorker)

      view |> element("#refresh-benchmarks") |> render_click()
      assert_enqueued(worker: SeedWorker, args: %{"source" => "epoch_ai"})
      assert has_element?(view, "#refresh-benchmarks[disabled]", "Refreshing…")

      # A second click while one is pending joins it.
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      assert has_element?(view, "#refresh-benchmarks[disabled]")
      assert {:ok, ["epoch_ai"]} = Capabilities.refresh_enabled()
      assert length(all_enqueued(worker: SeedWorker)) == 1
    end

    test "a proposed benchmark name is confirmed through review and re-fetched", %{conn: conn} do
      Capabilities.ensure_source(EpochAI.descriptor())

      {:ok, _} =
        Aliases.upsert("epoch_ai", "Qwen3-Coder-30B", %{
          model_ref: "qwen3-coder:30b",
          match_method: "proposed_fuzzy",
          confidence: 0.8,
          variant: ""
        })

      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      qwen = row("gpu-box", "qwen3-coder:30b")
      assert has_element?(view, qwen <> "-benchmark", "Benchmark name to confirm")

      view |> element(qwen <> "-benchmark") |> render_click()
      assert has_element?(view, "#model-specs-benchmarks", "Qwen3-Coder-30B")
      view |> element("#model-specs-benchmarks button", "Confirm match") |> render_click()
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert Aliases.get("epoch_ai", "Qwen3-Coder-30B").match_method == "proposed_fuzzy"

      view |> element("#review-bar-review") |> render_click()
      view |> element("#review-dialog-save") |> render_click()

      assert %{match_method: "operator_mapped", model_ref: "qwen3-coder:30b"} =
               Aliases.get("epoch_ai", "Qwen3-Coder-30B")

      assert_enqueued(worker: SeedWorker, args: %{"source" => "epoch_ai"})
    end

    test "a cloud model shows the provider's specs read-only", %{conn: conn} do
      assert {:ok, _} =
               Connections.add_provider(
                 %{
                   "id" => "anthropic-prod",
                   "provider" => "anthropic",
                   "dialect" => "anthropic",
                   "engine" => "cloud",
                   "base_url" => "https://api.anthropic.com",
                   "models" => "claude-sonnet-5-5",
                   "auth" => "env",
                   "credential_env" => "ANTHROPIC_TEST_KEY"
                 },
                 nil
               )

      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
      view |> element(row("anthropic-prod", "claude-sonnet-5-5") <> "-specs") |> render_click()
      refute has_element?(view, "#model-specs-hardware")
      assert has_element?(view, "#model-specs-context [data-source=provider]")
    end

    test "a staged change re-checks authority at commit, whoever staged it" do
      document = Connections.stored_document()

      {:ok, change} =
        ProvidersModels.change(document, "gpu-box", "qwen3-coder:30b", %{}, %{
          "enabled" => false
        })

      finance = Ixway.AccountsFixtures.user_fixture(%{role: "finance"})
      scope = Scope.for_user(finance)

      assert {:error, :forbidden} = ProvidersModels.commit(scope, change)
      assert {:ok, %{models: ["qwen3-coder:30b", "gpt-oss:120b"]}} = Registry.backend("gpu-box")
    end

    test "a role without Providers & models configuration cannot stage a model", %{conn: conn} do
      finance = Ixway.AccountsFixtures.user_fixture(%{role: "finance"})
      {:ok, view, _} = live(log_in_user(conn, finance), ~p"/configure/pricing")

      render_hook(view, "stage_model", %{
        "model" => %{"backend" => "gpu-box", "model" => "qwen3-coder:30b", "enabled" => "false"}
      })

      refute has_element?(view, "#review-bar")
      assert {:ok, %{models: ["qwen3-coder:30b", "gpt-oss:120b"]}} = Registry.backend("gpu-box")
    end
  end

  defp seed_benchmark(model, score) do
    {:ok, _} = Capabilities.ensure_source(EpochAI.descriptor())
    {:ok, _} = Capabilities.enable_source("epoch_ai", true)
    now = DateTime.utc_now()

    Repo.insert_all(Current, [
      %{
        id: Ecto.UUID.generate(),
        model_ref: model,
        task_class: "code_repair",
        complexity_level: "unstratified",
        score: score,
        n_sources: 1,
        sources: ["epoch_ai"],
        confidence: "medium",
        stratified: false,
        inserted_at: now,
        updated_at: now
      }
    ])
  end

  defp row(backend, model),
    do: "#model-" <> Base.url_encode64(Jason.encode!([backend, model]), padding: false)

  defp provider_order(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#provider-connections tbody tr")
    |> LazyHTML.attribute("id")
    |> Enum.map(&String.replace_prefix(&1, "connection-", ""))
  end

  defp seed_backend(id, endpoint, models \\ "onboarding-chat", location \\ "unknown") do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => id,
                 "base_url" => endpoint,
                 "dialect" => "openai_chat",
                 "engine" => "ollama",
                 "location" => location,
                 "models" => models,
                 "auth" => "none"
               },
               nil
             )
  end
end
