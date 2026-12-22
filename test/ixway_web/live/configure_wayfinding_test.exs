defmodule IxwayWeb.ConfigureWayfindingTest do
  @moduledoc """
  Links into Configure land on the area that holds the thing, under the name
  that area carries today; wide Configure tables keep their actions reachable;
  and deployment tuning sits behind Advanced.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, GatewayConfig, Settings, SettingsCache}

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

  defp backend!(id \\ "wayfinding-box") do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => id,
                 "engine" => "ollama",
                 "dialect" => "openai_chat",
                 "base_url" => "http://127.0.0.1:1/v1",
                 "auth" => "none",
                 "models" => "wayfinding-model",
                 "class" => "standard",
                 "location" => "local"
               },
               nil
             )

    id
  end

  describe "Add a provider" do
    test "?new=backend opens the backend editor", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers?new=backend")

      assert has_element?(view, "#provider-wizard #provider-wizard-step-1.is-current")
      assert has_element?(view, "#provider-wizard", "Add a Cloud Provider")
    end

    test "first-time setup opens a choice and returns to the selected wizard after sign-in", %{
      conn: conn
    } do
      {:ok, view, _} = live(conn, "/configure/providers?new=provider&tab=cloud")

      for tab <- ~w(local cloud subscriptions) do
        path = IxwayWeb.Configure.tab_path("providers", tab, new: "backend")
        assert has_element?(view, "#provider-wizard a[href='#{path}']")
        assert IxwayWeb.UserAuth.safe_return_to(path) == path
        nested = IxwayWeb.UserAuth.security_path(path)
        assert IxwayWeb.UserAuth.safe_return_to(nested) == nested
      end
    end

    test "choosing Subscription opens the plan picker, including on a fresh visit", %{conn: conn} do
      {:ok, chooser, _} = live(conn, "/configure/providers?new=provider&tab=cloud")
      subscribed = "/configure/providers?new=backend&tab=subscriptions"

      assert {:error, {:live_redirect, %{to: ^subscribed}}} =
               chooser |> element("#provider-wizard a", "Subscription") |> render_click()

      {:ok, plans, _} = live(conn, subscribed)
      assert has_element?(plans, "#provider-wizard", "Add a Subscription")
      assert has_element?(plans, "#provider-kind-chatgpt")
      assert has_element?(plans, "#provider-kind-ollama-cloud")
      refute has_element?(plans, "#provider-kind-anthropic")
    end

    test "the plain address leaves the editor closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers")

      refute has_element?(view, "#provider-editor")
      refute has_element?(view, "#provider-wizard")
    end

    test "a search hit for adding a backend opens the editor", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/routing")
      href = "/configure/providers?new=backend&tab=cloud"
      assert href in palette_paths(view, "add backend")
      {:ok, view, _} = live(conn, href)
      assert has_element?(view, "#provider-wizard #provider-wizard-step-1.is-current")
    end
  end

  describe "links inside Configure" do
    test "key access help sends model changes to Providers & Models", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")

      assert has_element?(
               view,
               ~s(#key-model-access-help a[href="/configure/providers"]),
               "Providers & Models"
             )

      refute has_element?(view, ~s(#key-model-access-help a[href="/fleet"]))
    end

    test "the routing rollout guide sends Economic to the profile editor, not the JSON document",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=advanced")

      refute has_element?(view, "#routing-guide-topology")

      assert has_element?(
               view,
               "#economic-intent-status a[href='/configure/routing']",
               "Routing profiles"
             )

      assert has_element?(
               view,
               ~s(#routing-guide-batch-workers[href="/configure/instance#setting-jobs-inference_batch_concurrency"]),
               "Set how many batch requests run at once"
             )
    end

    test "the routing profiles panel links its guide, and no profile needs the JSON document",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=profiles")

      assert has_element?(
               view,
               ~s(#routing-profiles-docs[href="/docs/routing-profiles#what-a-profile-is"])
             )

      assert has_element?(view, "button#routing-profile-new", "Add routing profile")
      refute has_element?(view, "#routing-profile-setup a[href*='setting-gateway-topology']")
      refute has_element?(view, "#routing-profile-setup a[href='/fleet']")
    end

    test "searching for a budget finds minting a key", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers")
      assert "/configure/access?tab=credentials#mint-key" in palette_paths(view, "rate limit")
    end
  end

  describe "setting search synonyms" do
    test "price finds route prices and price feeds", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers")
      paths = palette_paths(view, "price")
      assert "/configure/pricing#setting-pricing-tariffs" in paths
      assert "/configure/pricing#setting-routing-tariff_sources" in paths
    end

    test "budget finds Ask's spending stop", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/providers")

      assert "/configure/intelligence?tab=ask#setting-ask-max_cost_usd_per_question" in palette_paths(
               view,
               "budget"
             )
    end
  end

  describe "Providers & Models" do
    test "switching provider subpages keeps connections and unfinished editors on their own page",
         %{conn: conn} do
      id = backend!()
      {:ok, view, _} = live(conn, "/configure/providers")
      assert has_element?(view, "#settings-tab-subscriptions[aria-current=page]")
      refute has_element?(view, "#connection-#{id}")

      view |> element("#settings-tab-local") |> render_click()
      assert has_element?(view, "#connection-#{id}")
      view |> element("#new-provider") |> render_click()
      assert has_element?(view, "#provider-kind-ollama")

      view |> element("#settings-tab-cloud") |> render_click()
      refute has_element?(view, "#provider-wizard")
      refute has_element?(view, "#connection-#{id}")
      assert has_element?(view, "#empty-provider-tab", "No cloud providers yet")
      refute has_element?(view, "#topology-catalogue-status")
      view |> element("#new-provider") |> render_click()
      assert has_element?(view, "#provider-kind-anthropic")
      refute has_element?(view, "#provider-kind-ollama")
    end

    test "a model's measurement reference is a styled input", %{conn: conn} do
      id = backend!()
      {:ok, view, _html} = live(conn, ~p"/configure/providers?tab=local")

      row =
        "#model-" <> Base.url_encode64(Jason.encode!([id, "wayfinding-model"]), padding: false)

      view |> element(row <> "-specs") |> render_click()

      # A layout class on the input itself would replace its own classes and
      # render a bare, borderless box; layout goes on the label.
      assert has_element?(view, ~s(input[name="specs[profile][source_ref]"].input))
      refute has_element?(view, ~s(input[name="specs[profile][source_ref]"].col-span-2))
    end

    test "the providers table scrolls inside its panel rather than widen the page", %{
      conn: conn
    } do
      id = backend!()
      {:ok, view, _html} = live(conn, ~p"/configure/providers?tab=local")

      assert has_element?(view, ".ix-scroll-x.overflow-x-auto > table#provider-connections")
      assert has_element?(view, "#connection-#{id}-actions #connection-#{id}-more-button")
    end
  end

  describe "Routing profiles" do
    test "the Actions column stays in view while the table scrolls", %{conn: conn} do
      backend!()

      profile = %{
        "name" => "ixway/wayfinding",
        "capability" => "standard",
        "mode" => "shadow",
        "targets" => [%{"backend" => "wayfinding-box", "model" => "wayfinding-model"}]
      }

      document = Map.put(GatewayConfig.editable(), "intents", [profile])
      assert {:ok, _} = Settings.put("gateway.topology", document, nil)

      {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=profiles")

      # The table scrolls sideways under a pinned Actions column.
      [config] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#routing-profiles [data-masu]")
        |> LazyHTML.attribute("data-masu")

      assert %{"label" => "Actions", "pinned" => "end"} =
               config |> Jason.decode!() |> Map.fetch!("columns") |> List.last()

      assert has_element?(view, "#routing-profiles #routing-profile-ixway-wayfinding-menu-button")
    end
  end

  describe "placement" do
    @tuning ~w(jobs.default_concurrency jobs.derive_concurrency jobs.extract_concurrency
               jobs.intel_concurrency jobs.inference_batch_concurrency)

    # ADR-0252 decision 2: deployment tuning sits under Instance's Expert
    # section on a standalone installation.
    test "job concurrency is deployment tuning, under Expert", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=system")

      for key <- @tuning do
        assert has_element?(
                 view,
                 "#instance-expert-system #setting-#{String.replace(key, ".", "-")}"
               ),
               key
      end
    end
  end
end
