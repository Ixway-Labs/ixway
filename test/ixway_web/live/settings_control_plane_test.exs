defmodule IxwayWeb.SettingsControlPlaneTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Efficiency.Purge
  alias Ixway.Operator.GatewayConfig

  alias Ixway.Operator.{
    Operation,
    Secret,
    SecretsCache,
    SettingChange,
    SettingPresentation,
    Settings,
    SettingsCache
  }

  alias Ixway.Repo
  alias IxwayWeb.Configure.LabelingSetup

  setup :register_and_log_in_owner

  defp owner(conn),
    do: log_in_user(conn, Ixway.AccountsFixtures.user_fixture(%{role: "owner"}))

  setup do
    on_exit(fn ->
      Enum.each(
        [
          "extract.call_top_n",
          "gateway.topology",
          "routing.profiles",
          "routing.dispatch",
          "routing.tariff_sources",
          "routing.batch_scheduling",
          "routing.batches_enabled",
          "jobs.inference_batch_concurrency"
        ],
        &:ets.delete(SettingsCache.table(), &1)
      )

      SecretsCache.delete("live-provider")
    end)

    :ok
  end

  test "opening System loads its settings without fetching other areas' records", %{conn: conn} do
    handler = make_ref()
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:ixway, :repo, :query],
        fn _, _, metadata, _ ->
          if self() == owner and String.starts_with?(metadata.query, "SELECT") do
            send(owner, {handler, metadata.source})
          end
        end,
        nil
      )

    try do
      assert html_response(get(conn, ~p"/configure/instance?tab=system"), 200) =~
               "settings-workspace"

      assert_received {^handler, "operator_setting_changes"}

      for source <-
            ~w(org_units price_rows platform_usage_rollups operator_secret_changes codex_accounts operator_operations) do
        refute_received {^handler, ^source}
      end
    after
      :telemetry.detach(handler)
    end
  end

  test "system limits and data privacy put gateway and audit controls directly in their groups",
       %{
         conn: conn
       } do
    for {path, groups} <- [
          {~p"/configure/instance?tab=system", ["gateway"]},
          {~p"/configure/data", ["audit", "gateway"]}
        ] do
      {:ok, view, _html} = live(conn, path)

      for group <- groups do
        assert has_element?(view, "#settings-group-#{group} .settings-row")
        refute has_element?(view, "#settings-advanced-#{group}")
      end
    end
  end

  test "every routing control is visible, with conservative rollout defaults", %{conn: conn} do
    Ixway.SettingsFixtures.local_provider!()
    {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=advanced")
    assert has_element?(view, "#settings-tab-advanced[aria-current=page]")
    assert has_element?(view, "#settings-group-routing[open]")

    for %{key: key, area: "routing", tab: "advanced"} <- Settings.definitions() do
      assert has_element?(view, "#setting-#{String.replace(key, ".", "-")}")
    end

    assert has_element?(
             view,
             "#routing-readiness",
             "Automatic acceptance is waiting for a provider"
           )

    assert has_element?(
             view,
             "#routing-readiness",
             "Eligible batches can wait for a cheaper price window"
           )

    assert has_element?(view, "#consent-routing-batches_enabled", "billable")
    assert has_element?(view, "#consent-routing-dispatch", "draining")
    refute has_element?(view, "#setting-gateway-topology")

    for {path, anchor} <- [
          {"/configure/providers?tab=local", "setting-routing-profiles"},
          {"/configure/pricing", "setting-routing-tariff_sources"}
        ] do
      assert has_element?(view, ~s(#routing-rollout-guide a[href="#{path}##{anchor}"]))
      {:ok, destination, _html} = live(conn, path)
      assert has_element?(destination, "##{anchor}")
    end

    {:ok, system, _html} = live(conn, ~p"/configure/instance?tab=system")
    assert has_element?(system, "#setting-jobs-inference_batch_concurrency")
  end

  # One test per Configure page (a single test mounting every page runs past
  # the timeout on a loaded box), plus one that every generic setting has a
  # page: together they say no generic setting silently disappears.
  # Pricing's two document settings have typed editors on Pricing › Prices
  # rather than generic rows.
  @specialized ~w(intelligence.connections shaping.enabled shaping.families shaping.retrieval extract.decisions
                  pricing.tariffs routing.tariff_sources aibom.document aibom.suppliers)
  # Access › Security is the one page outside `SettingsLive` that renders rows.
  @pages for(
           %{view: :settings} = area <- IxwayWeb.Configure.areas(),
           tab <-
             if(area.tabs == [],
               do: [nil],
               else: Enum.map(area.tabs ++ Map.get(area, :details, []), & &1.id)
             ),
           do: {area.slug, tab}
         ) ++ [{"access", "security"}]

  test "every generic setting belongs to a Configure page" do
    for setting <- Settings.definitions(), setting.key not in @specialized do
      assert Enum.any?(@pages, fn {slug, tab} ->
               setting.area == slug and (is_nil(tab) or setting.tab == tab)
             end),
             "#{setting.key} (#{setting.area}/#{setting.tab}) has no Configure page"
    end
  end

  for {slug, tab} <- @pages do
    @tag page: {slug, tab}
    test "each generic setting of #{slug}/#{tab} renders there with its label and help",
         %{conn: conn, page: {slug, tab}} do
      if {slug, tab} == {"providers", "local"}, do: Ixway.SettingsFixtures.local_provider!()
      conn = owner(conn)
      {:ok, view, html} = live(conn, IxwayWeb.Configure.tab_path(slug, tab))

      expected =
        for setting <- Settings.definitions(),
            setting.area == slug,
            is_nil(tab) or setting.tab == tab,
            setting.key not in @specialized,
            # Settings › Intelligence › Labeling's setup draws these, each only
            # under the way of labeling that uses it (ConfigureIntelligenceTest).
            setting.key not in LabelingSetup.keys(),
            do: setting.key

      for key <- expected do
        dom = String.replace(key, ".", "-")
        id = "value-#{dom}"

        # A single input is a <label for>; a group of inputs (segmented, a
        # picker) is named by the label's id instead.
        assert has_element?(view, "label[for='#{id}']") or
                 has_element?(view, "##{id}[aria-labelledby='label-#{dom}']") or
                 has_element?(view, "##{id} [aria-labelledby='label-#{dom}']"),
               key

        assert has_element?(view, "##{id}[aria-describedby]") or
                 has_element?(view, "##{id} [aria-describedby]"),
               key
      end

      # ADR-0248 decision 3, on the rendered page: no on/off choice and no
      # list longer than seven is a <select>, in a row or in an editor.
      for select <-
            html |> LazyHTML.from_document() |> LazyHTML.query("#settings-workspace select") do
        values = select |> LazyHTML.query("option") |> LazyHTML.attribute("value")
        name = select |> LazyHTML.attribute("name") |> List.first()

        [id] = LazyHTML.attribute(select, "id")

        assert has_element?(view, "[phx-hook=IxwayPicker] > select##{id}") or
                 has_element?(view, "[phx-hook=Erabi] select##{id}"),
               "#{slug}/#{tab}: #{name} needs the shared picker bridge"

        refute Enum.sort(values -- [""]) == ["false", "true"],
               "#{slug}/#{tab}: select #{name} is an on/off choice"
      end

      if {slug, tab} == {"intelligence", "categories"},
        do: assert(has_element?(view, "#intelligence-categories #categories-form"))

      if {slug, tab} == {"intelligence", "labeling"},
        do: assert(has_element?(view, "#labeling-setup #value-extract-backend[aria-describedby]"))

      rendered =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query(
          "form[data-setting-row]:not([data-settings-panel][hidden] *) input[name='setting[key]']"
        )
        |> LazyHTML.attribute("value")

      assert Enum.sort(rendered) == Enum.sort(expected)
    end
  end

  test "Economic status distinguishes absent and current local artifacts and links to its editor",
       %{conn: conn} do
    alias Ixway.Gateway.Registry
    alias Ixway.Gateway.Routing.{Economic, PlanCache}
    alias Ixway.Routing.Compiler

    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "settings-cloud",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["model"]
        }
      ],
      aliases: [],
      baseline: nil,
      intents: [
        %{
          name: "ixway/settings-economy",
          capability: :standard,
          targets: [%{backend: "settings-cloud", model: "model"}],
          strategy: {Economic, []}
        }
      ]
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      PlanCache.reset()
    end)

    {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=advanced")
    assert has_element?(view, "#economic-intent-status", "Using the profile’s fallback")

    assert has_element?(
             view,
             "#economic-intent-status a[href='/configure/routing?profile=ixway%2Fsettings-economy']",
             "ixway/settings-economy"
           )

    {:ok, intent} = Registry.intent("ixway/settings-economy")
    now = System.system_time(:second)

    {:ok, plan} =
      Compiler.compile(
        intent,
        [
          %{
            "target" => %{"backend" => "settings-cloud", "model" => "model"},
            "ttft_ms" => 100,
            "output_tps" => 100,
            "queue_wait_ms" => 0,
            "input_per_mtok" => 1,
            "output_per_mtok" => 2
          }
        ],
        now,
        now + 600
      )

    PlanCache.put(intent.name, plan)
    send(view.pid, {SettingsCache, node(), {:changed, "routing.profiles"}})
    assert has_element?(view, "#economic-intent-status", "Ready")
    assert has_element?(view, "#economic-intent-status", "Shadow")
    refute has_element?(view, "#economic-intent-status", "Using the profile’s fallback")
  end

  test "batch worker concurrency is editable without starting a stopped queue", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=system")
    runtime = Process.whereis(Ixway.Operator.RuntimeSettings)

    view
    |> form("#setting-jobs-inference_batch_concurrency",
      setting: %{key: "jobs.inference_batch_concurrency", value: "3"}
    )
    |> render_submit()

    save_review(view)

    assert Settings.value!("jobs.inference_batch_concurrency") == 3
    assert :sys.get_state(runtime) == %{}
    assert Process.whereis(Ixway.Operator.RuntimeSettings) == runtime
    # Oban's manual test mode owns no producers. Saving a setting is not
    # authority to start one, including on production queues:false nodes.
    assert Oban.Registry.whereis(Oban, {:producer, "inference_batch"}) == nil
  end

  test "routing documents save and reset through the audited runtime settings seam", %{
    conn: conn,
    user: user
  } do
    Ixway.SettingsFixtures.local_provider!()
    {:ok, view, _html} = live(conn, ~p"/configure/providers?tab=local")

    assert SettingPresentation.fetch!("routing.profiles").label ==
             "Model specs: declared performance"

    profile = %{
      "cloud/model" => %{
        "ttft_ms" => 250,
        "output_tps" => 40,
        "source_ref" => "operator-measurement"
      }
    }

    view
    |> form("#setting-routing-profiles",
      setting: %{
        key: "routing.profiles",
        value: Jason.encode!(profile)
      }
    )
    |> render_submit()

    save_review(view)

    assert {:ok, %{source: :store, value: ^profile}} = Settings.resolve("routing.profiles")
    {:ok, policy, _html} = live(conn, ~p"/configure/routing?tab=advanced")
    assert has_element?(policy, "#routing-readiness", "Entries configured: 1")
    change = Repo.get_by!(SettingChange, setting_key: "routing.profiles")
    assert change.changed_by_id == user.id
    assert change.source == "settings_live"

    view |> element("#reset-routing-profiles") |> render_click()
    save_review(view)

    assert {:ok, %{source: :default, value: %{}}} = Settings.resolve("routing.profiles")
    {:ok, policy, _html} = live(conn, ~p"/configure/routing?tab=advanced")
    assert has_element?(policy, "#routing-readiness", "Entries configured: 0")
  end

  test "invalid routing documents do not replace a valid setting", %{conn: conn} do
    Ixway.SettingsFixtures.local_provider!()
    previous_changes = Repo.all(SettingChange)

    for {key, path, invalid} <- [
          {"routing.dispatch", ~p"/configure/routing?tab=advanced",
           %{"backend" => %{"limit" => 0}}},
          {"routing.profiles", ~p"/configure/providers?tab=local",
           %{"backend/model" => %{"ttft_ms" => 5}}}
        ] do
      {:ok, view, _html} = live(conn, path)

      view
      |> form("#setting-#{String.replace(key, ".", "-")}",
        setting: %{key: key, value: Jason.encode!(invalid)}
      )
      |> render_submit()

      assert has_element?(view, "#stage-error-#{String.replace(key, ".", "-")}", "Not staged")
      refute has_element?(view, "#review-bar")
      assert Settings.value!(key) == %{}
    end

    # A price feed has a typed form; an HTTP address is refused the
    # same way, and nothing is staged.
    {:ok, view, _html} = live(conn, ~p"/configure/pricing?tab=prices")
    view |> element("#feed-add") |> render_click()

    view
    |> form("#feed-form",
      feed: %{
        id: "feed",
        adapter: "openrouter",
        url: "http://example.com",
        freshness: "1",
        freshness_unit: "hours",
        models: %{"0" => %{local: "m", remote: "r"}}
      }
    )
    |> render_submit()

    assert has_element?(view, "#feed-error", "Not staged")
    refute has_element?(view, "#review-bar")
    assert Settings.value!("routing.tariff_sources") == %{}

    assert Repo.all(SettingChange) == previous_changes
  end

  test "a scheduling opt-out persists and remote setting updates refresh routing status", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=advanced")

    view
    |> form("#setting-routing-batch_scheduling",
      setting: %{key: "routing.batch_scheduling", value: "false"}
    )
    |> render_submit()

    save_review(view)

    assert Settings.value!("routing.batch_scheduling") == false

    assert has_element?(
             view,
             "#routing-readiness",
             "Batches run without waiting for a cheaper price window"
           )

    assert {:ok, _} = Settings.put("routing.batches_enabled", true)
    send(view.pid, {SettingsCache, :other_node, {:changed, "routing.batches_enabled"}})
    assert has_element?(view, "#routing-readiness", "Batch acceptance is on for all providers")

    view |> element("#settings-tab-profiles") |> render_click()
    view |> element("#settings-tab-advanced") |> render_click()

    assert has_element?(
             view,
             "#routing-readiness",
             "Batches run without waiting for a cheaper price window"
           )
  end

  test "each area holds only its own object's rows", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

    assert has_element?(view, "#intelligence-controls")
    assert has_element?(view, "#settings-group-extract")
    assert has_element?(view, "#setting-extract-call_top_n")
    refute has_element?(view, "#setting-gateway-topology")
    refute has_element?(view, "#operation-extract")
    refute has_element?(view, "#secret-form")

    view
    |> form("#setting-extract-call_top_n", setting: %{key: "extract.call_top_n", value: "9"})
    |> render_submit()

    save_review(view)

    assert {:ok, %{source: :store, value: 9}} = Settings.resolve("extract.call_top_n")
    assert has_element?(view, "#setting-extract-call_top_n .ix-tag.is-changed", "changed")

    {:ok, topology, _html} = live(conn, ~p"/configure/instance?tab=topology")
    assert has_element?(topology, "#settings-tab-topology[aria-current=page]")
    assert has_element?(topology, "#setting-gateway-topology")
    refute has_element?(topology, "#setting-extract-call_top_n")
  end

  test "a bookmark of a retired view opens the task section that holds it", %{conn: conn} do
    for {retired, tab, to} <- [
          {"runtime", "system", "/configure/instance?keys=all"},
          {"people", "units", "/configure/organization?keys=all"}
        ] do
      # The rest of the query rides along; only the section changes.
      assert conn |> get("/settings?section=#{retired}&keys=all") |> redirected_to() == to

      {:ok, view, _html} = live(conn, to)
      assert has_element?(view, "#settings-tab-#{tab}[aria-current=page]")
    end

    # A bookmark carried a setting's anchor; the browser keeps the fragment
    # across the redirect, and the page sends it on to the section that
    # renders that setting — including the ones only the runtime view listed.
    {:ok, view, _html} = live(conn, ~p"/configure/instance")

    locations =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#settings-workspace")
      |> LazyHTML.attribute("data-settings-locations")
      |> hd()
      |> Jason.decode!()

    assert locations["setting-outputs-free_text"] ==
             "/configure/data#setting-outputs-free_text"

    assert locations["setting-ask-model"] == "/configure/intelligence?tab=ask#setting-ask-model"
    assert locations["people-directory"] == "/configure/organization#people-directory"

    # A patch inside the page is answered the same way.
    {:ok, view, _html} = live(conn, ~p"/configure/providers")
    render_patch(view, "/configure/organization?section=people")
    assert has_element?(view, "#settings-tab-units[aria-current=page]")
    assert has_element?(view, "#people-directory")
  end

  test "the retired views are gone from the page and from every link to it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/providers")

    refute has_element?(view, "#settings-tab-runtime")
    refute has_element?(view, "#settings-tab-people")

    offenders =
      for path <- Path.wildcard("lib/ixway_web/**/*.{ex,heex}"),
          source = File.read!(path),
          String.contains?(source, ["section=runtime", "section=people"]),
          do: path

    assert offenders == []
  end

  test "a credential sentinel is accepted once and never rendered", %{conn: conn} do
    sentinel = "live-secret-#{System.unique_integer([:positive])}"
    {:ok, view, _html} = live(conn, ~p"/configure/access?tab=secrets&secret=new")

    html =
      view
      |> form("#secret-form",
        secret: %{name: "live-provider", purpose: "provider", credential: sentinel}
      )
      |> render_submit()

    assert Repo.get!(Secret, "live-provider")
    assert html =~ "live-provider"
    refute html =~ sentinel
  end

  test "search finds advanced settings across sections and links to their controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/providers")

    path = "/configure/intelligence?tab=local#setting-intel-projection_seed"

    assert Enum.any?(palette_search(view, "projection seed"), fn hit ->
             hit["name"] == "Fingerprint projection seed" and
               get_in(hit, ["perform", "to"]) == path
           end)

    refute has_element?(view, "#setting-intel-projection_seed")
    {:ok, view, _} = live(conn, path)

    assert has_element?(
             view,
             "#settings-advanced-intel:not([open]) #setting-intel-projection_seed"
           )
  end

  test "normal settings do not claim pending work and every control has an accessible label", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=system")
    refute has_element?(view, "#instance-controls .badge-warning")
    refute has_element?(view, "#instance-controls .badge-info")

    assert has_element?(
             view,
             "#setting-egress-pool_size .ix-tag.is-restart",
             "applies after restart"
           )

    assert has_element?(view, "label[for='value-egress-pool_size']")
    assert has_element?(view, "#value-egress-pool_size[aria-describedby='help-egress-pool_size']")
  end

  test "the efficiency detection choices say which projects they cover", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/data")

    for {value, label} <- [all: "Every project", selected: "Projects turned on", off: "Off"] do
      assert has_element?(
               view,
               "#setting-efficiency-detection input[value=#{value}][aria-label='#{label}']"
             )
    end
  end

  test "a detection deletion that does not finish warns the operator", %{conn: conn} do
    :ok = Purge.request()
    {:ok, view, _html} = live(conn, ~p"/configure/data")
    refute has_element?(view, "#efficiency-purge-overdue")

    Repo.update_all(Oban.Job, set: [inserted_at: DateTime.add(DateTime.utc_now(), -2, :hour)])
    {:ok, view, _html} = live(conn, ~p"/configure/data")
    assert has_element?(view, "#efficiency-purge-overdue[role=status]", "has not finished")
  end

  test "an unconfigured dropdown cannot crash or create an implicit override", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
    render_submit(view, "stage_setting", %{"setting" => %{"key" => "extract.backend"}})
    refute has_element?(view, "#review-bar")
    refute has_element?(view, "#setting-extract-backend[data-dirty]")
    assert {:ok, %{source: :default}} = Settings.resolve("extract.backend")
  end

  test "sampling controls become primary only for sampled coverage", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
    assert has_element?(view, "#settings-advanced-extract #setting-extract-call_top_n")

    view
    |> form("#setting-extract-call_policy",
      setting: %{key: "extract.call_policy", value: "sampled"}
    )
    |> render_submit()

    save_review(view)

    on_exit(fn -> SettingsCache.delete("extract.call_policy") end)
    assert has_element?(view, "#setting-extract-call_top_n")
    refute has_element?(view, "#settings-advanced-extract #setting-extract-call_top_n")
  end

  test "an inherited routing value is explicitly an optional global override", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=advanced")

    assert has_element?(
             view,
             "#inheritance-routing-stage-confidence_threshold",
             "No global override"
           )

    view
    |> form("#setting-routing-stage-confidence_threshold",
      setting: %{key: "routing.stage.confidence_threshold", value: "0.6"}
    )
    |> render_change()

    view |> element("#review-bar-review") |> render_click()

    assert has_element?(
             view,
             "[data-consequence='routing.stage.confidence_threshold']",
             "Overrides this option in every routing profile and strategy"
           )

    assert {:ok, %{source: :default}} = Settings.resolve("routing.stage.confidence_threshold")
  end

  test "privacy presents both retention windows without changing their defaults", %{conn: conn} do
    {:ok, view, _html} = live(owner(conn), ~p"/configure/data")
    refute has_element?(view, "#privacy-summary")
    assert has_element?(view, "#value-retention-forget_content_days[disabled]")
    refute has_element?(view, "#value-retention-raw_capture_days[disabled]")
    assert has_element?(view, "#setting-retention-raw_capture_days")

    # Indefinite is a switch beside the number, ticked while nothing is deleted.
    assert has_element?(
             view,
             "#setting-retention-forget_content_days .ix-none",
             "Keep indefinitely"
           )

    assert has_element?(view, "#value-retention-forget_content_days-none[checked]")
    refute has_element?(view, "#value-retention-raw_capture_days-none[checked]")

    assert has_element?(view, "#enterprise-posture", "team aggregation preset")
    assert Settings.value!("retention.forget_content_days") == nil
  end

  test "the structured provider form validates and saves through the existing topology seam", %{
    conn: conn
  } do
    on_exit(fn ->
      SettingsCache.delete("gateway.topology")
      Ixway.Gateway.Registry.reload()
    end)

    {:ok, view, _html} = live(conn, ~p"/configure/providers?tab=local")
    view |> element("#new-provider") |> render_click()
    view |> element("#new-provider-all-fields") |> render_click()
    original = GatewayConfig.editable()

    view
    |> form("#provider-form",
      provider: %{
        id: "settings-added",
        provider: "openai",
        engine: "cloud",
        models: "new-model",
        auth: "client_passthrough"
      }
    )
    |> render_submit()

    assert {:ok, %{source: :store, value: value}} = Settings.resolve("gateway.topology")
    assert Enum.any?(value["backends"], &(&1["id"] == "settings-added"))
    assert value["aliases"] == original["aliases"]
    assert has_element?(view, "#connection-settings-added")
    assert Repo.one!(SettingChange).source == "provider_setup"
  end

  test "an audit operation is queued with durable status", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=operations")

    view
    |> form("#operation-audit", operation: %{kind: "audit", since: ""})
    |> render_submit()

    operation = Repo.one!(Operation)
    assert operation.kind == "audit"
    assert operation.status == "queued"
    assert has_element?(view, ".masu-row:has(#operation-run-#{operation.id})", "Queued")
  end
end
