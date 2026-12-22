defmodule IxwayWeb.ConfigurePricingTest do
  # Settings › Model Pricing: the Route inspector, Prices as Finance, and the
  # typed Baseline editor. Every change stages into the page's review and
  # saves only from it; a forged event never writes.
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  import IxwayWeb.ConfigureReview

  alias Ixway.Accounts.Scope
  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.Registry
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{BaselineDeclaration, Operation, RouteTariffs, Settings, SettingsCache}
  alias Ixway.Pricing.{CatalogRates, PriceRow, Table}
  alias Ixway.Repo
  alias IxwayWeb.Configure.PricingChange

  @route %{backend: "cp-cloud", model: "cp-sonnet"}

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    old_tariffs = :ets.lookup(SettingsCache.table(), Tariffs.setting())

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "cp-cloud",
          engine: :cloud,
          provider: :anthropic,
          dialect: :anthropic,
          base_url: "https://cloud.example",
          auth: :none,
          # Both are in llm_db, so Refresh provider pricing reviews them: it
          # loads claude-sonnet-5-5's standard request and refuses haiku's
          # length-banded rates (ADR-0277).
          models: ["cp-sonnet", "cp-opus", "claude-sonnet-5-5", "claude-haiku-5-5"]
        },
        %{
          id: "cp-ollama",
          engine: :ollama,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["cp-glm"]
        }
      ],
      aliases: [],
      intents: [
        %{
          name: "ixway/cp-frontier-or-local",
          capability: :frontier,
          targets: [
            %{backend: "cp-cloud", model: "cp-opus"},
            @route,
            %{backend: "cp-ollama", model: "cp-glm"}
          ]
        }
      ],
      baseline: nil
    )

    Registry.reload()
    # The price snapshot is global ETS: drop rows another test's rolled-back
    # sandbox left in it.
    Table.refresh()
    {:ok, _} = Settings.put(Tariffs.setting(), %{}, nil)

    on_exit(fn ->
      for key <- ~w(gateway.topology routing.tariff_sources), do: SettingsCache.delete(key)
      :ets.delete(SettingsCache.table(), Tariffs.setting())
      Enum.each(old_tariffs, &:ets.insert(SettingsCache.table(), &1))
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  # Prices keeps its editors closed until Add or Edit opens one.
  defp open_editor(view, add_button) do
    view |> element("#" <> add_button) |> render_click()
    view
  end

  defp signed_in(conn, role) do
    user = user_fixture(%{role: role})
    %{conn: log_in_user(conn, user), user: user}
  end

  describe "tabs" do
    setup %{conn: conn}, do: signed_in(conn, "finance")

    test "Prices · Baseline, and the old addresses open Prices", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing")
      refute has_element?(view, "#settings-tab-inspector")
      assert has_element?(view, "#settings-tab-prices", "Prices")
      assert has_element?(view, "#settings-tab-baseline", "Baseline")
      assert has_element?(view, "#pricing-prices")

      for old <- ~w(overrides tariffs feeds) do
        {:ok, view, _} = live(conn, "/configure/pricing?tab=" <> old)
        assert has_element?(view, "#settings-tab-prices[aria-current=page]"), old
        assert has_element?(view, "#pricing-prices"), old
      end
    end
  end

  describe "requests without a declared price (ADR-0300)" do
    setup %{conn: conn}, do: signed_in(conn, "finance")

    test "both policies sit on Prices and save from the review", %{conn: conn} do
      on_exit(fn ->
        for key <- ~w(pricing.local_tokens pricing.subscription_requests),
            do: :ets.delete(SettingsCache.table(), key)
      end)

      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")
      assert has_element?(view, "#pricing-undeclared", "Requests Without a Declared Price")
      assert has_element?(view, "#setting-pricing-local_tokens", "Local tokens without a rate")
      assert has_element?(view, "#setting-pricing-subscription_requests", "Subscription requests")
      assert has_element?(view, "#prices-pricing-note-policy", "local tokens are $0 by policy")
      # The Overrides panel names the policy in force, not a fixed $0.00.
      assert has_element?(view, "#overrides-local-policy", "local tokens are $0 by policy")

      view
      |> form("#setting-pricing-subscription_requests",
        setting: %{key: "pricing.subscription_requests", value: "api_equivalent"}
      )
      |> render_submit()

      save_review(view)

      assert Settings.value!("pricing.subscription_requests") == "api_equivalent"
      assert Settings.value!("pricing.local_tokens") == "zero"

      # The note on the page that changed it follows without a reload.
      assert has_element?(
               view,
               "#prices-pricing-note-policy",
               "subscription requests are estimated at the model's API list price"
             )
    end
  end

  describe "the Route inspector" do
    setup %{conn: conn}, do: signed_in(conn, "finance")

    test "shows how a profile's route prices on each path, and the unpriced case honestly",
         %{conn: conn} do
      {:ok, _} =
        Table.put_rows(
          for {meter, rate} <- [{"input", "3"}, {"output", "15"}] do
            %{
              pattern: "cp-sonnet",
              usage_type: meter,
              usd_per_million: rate,
              effective_from: ~U[2026-01-01 00:00:00Z],
              provenance: "catalog",
              backend_id: "cp-cloud",
              source_ref: "llm_db test"
            }
          end
        )

      Table.refresh()
      {:ok, view, _} = live(conn, ~p"/routing")

      select_route(view, @route)

      assert has_element?(view, "#route-inspector-route", "cp-cloud / cp-sonnet")

      assert has_element?(view, "#inspect-path-name [data-kind]", "Price table") or
               has_element?(view, "#inspect-path-name", "Price table")

      assert has_element?(view, "#rate-input", "$3.00 / 1M")
      assert has_element?(view, "#rate-input", "this provider")
      assert has_element?(view, "#rate-input", "Refresh provider pricing")

      select_route(view, %{backend: "cp-ollama", model: "cp-glm"})

      # No declared rate: the default local pricing policy's $0.00 (ADR-0300).
      assert has_element?(view, "#inspect-path-name", "Local tokens · $0.00 by policy")
      assert has_element?(view, "#inspect-path-name", "Declare a rate")
      assert has_element?(view, "#rate-input", "$0.00 / 1M")
      assert has_element?(view, "#rate-input", "Local pricing policy")
    end
  end

  describe "the Route inspector's traffic" do
    setup %{conn: conn}, do: signed_in(conn, "finance")

    test "the dependent selectors show the chosen route’s priced share and traffic split",
         %{conn: conn} do
      for {unpriced, basis} <- [{false, nil}, {false, nil}, {false, nil}, {true, nil}] do
        record(@route, unpriced, basis)
      end

      {:ok, view, _} = live(conn, ~p"/routing")
      refute has_element?(view, "#route-inspector-routes")
      select_route(view, %{backend: "cp-ollama", model: "cp-glm"})
      assert has_element?(view, "#route-inspector-share", "no traffic")
      select_route(view, @route)
      assert has_element?(view, "#route-inspector-split[role=img], #route-inspector-split svg")
      assert has_element?(view, "#route-inspector-split [data-slice='price table']")
      assert has_element?(view, "#route-inspector-split figcaption", "price table")
      assert has_element?(view, "#route-inspector-split figcaption", "75.0%")
    end
  end

  describe "the Route inspector's tariff links" do
    setup %{conn: conn}, do: signed_in(conn, "finance")

    test "open the tariff dialog on Prices: blank for the route, or filled to edit",
         %{conn: conn} do
      opus = %{backend: "cp-cloud", model: "cp-opus"}

      {:ok, tariff} =
        Tariff.normalize(%{
          "currency" => "USD",
          "source" => "anthropic.com/pricing",
          "coverage" => "tokens",
          "effective_from" => "2026-01-01T00:00:00Z",
          "components" =>
            for {meter, rate} <- [{"input", "15"}, {"output", "75"}] do
              %{
                "id" => meter,
                "meter" => meter,
                "rate" => rate,
                "per" => 1_000_000,
                "when" => %{},
                "charge_scope" => "full_request"
              }
            end
        })

      {:ok, _} = Tariffs.save(opus, tariff, nil)

      path =
        "#inspect-tariff-link-profile-" <>
          Base.url_encode64("ixway/cp-frontier-or-local", padding: false)

      # cp-sonnet has no tariff in a profile where cp-opus has one: Add.
      sonnet = Tariffs.key(@route)
      {:ok, view, _} = live(conn, ~p"/routing")

      select_route(view, @route)

      {:ok, prices, _} =
        view |> element(path, "Add a route price") |> render_click() |> follow_redirect(conn)

      assert has_element?(prices, "dialog#route-tariff-dialog #route-tariff-form")

      assert has_element?(
               prices,
               "#route-tariff-form select[name='tariff[target]'] option[value='#{sonnet}'][selected]"
             )

      assert has_element?(prices, "#route-tariff-dialog-title", "Add a Route Price")

      # cp-opus has a tokens-only tariff: Edit, filled from it.
      {:ok, view, _} = live(conn, ~p"/routing")

      select_route(view, opus)

      {:ok, prices, _} =
        view |> element(path, "Edit the route price") |> render_click() |> follow_redirect(conn)

      assert has_element?(prices, "#route-tariff-dialog-title", "Edit cp-cloud/cp-opus")
      # Filled from the stored tariff: in the form, or as its JSON document
      # when the form cannot show every rule.
      assert has_element?(prices, "#route-tariff-form input[value='anthropic.com/pricing']") or
               has_element?(prices, "#route-tariff-form textarea", "anthropic.com/pricing")
    end

    test "an address naming no route, or an unknown action, opens nothing", %{conn: conn} do
      for query <- ["tariff=new&route=nope", "tariff=drop&route=x", "tariff=edit&route=nope"] do
        {:ok, view, _} = live(conn, "/configure/pricing?tab=prices&" <> query)
        refute has_element?(view, "#route-tariff-dialog input[value='nope']"), query

        if query =~ "drop",
          do: refute(has_element?(view, "#route-tariff-dialog"), query)
      end

      {:ok, view, _} = live(conn, "/configure/pricing?tab=prices&tariff=edit&route=nope")
      refute has_element?(view, "#route-tariff-dialog")
    end
  end

  defp record(target, unpriced, basis) do
    now = DateTime.utc_now()
    unique = System.unique_integer([:positive])

    Repo.insert!(%RequestRecord{
      requested_model: target.model,
      resolved_model: target.model,
      backend_id: target.backend,
      status: "ok",
      request_class: "main",
      requested_at: now,
      completed_at: now,
      unpriced: unpriced,
      cost_basis: basis,
      cost_usd: if(unpriced, do: nil, else: Decimal.new("0.01")),
      idempotency_key: :crypto.hash(:sha256, "cp-#{unique}"),
      chain_id: "cp-#{unique}",
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "cp-row-#{unique}"),
      hash_version: 1,
      inserted_at: now
    })
  end

  describe "Prices, as Finance" do
    setup %{conn: conn}, do: signed_in(conn, "finance")

    test "an override stages, shows what it wins for, and saves from the review", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")

      params = %{
        pattern: "cp-sonnet",
        usage_type: "input",
        usd_per_million: "2.70",
        provenance: "override",
        backend_id: "cp-cloud",
        source_ref: "FIN-212"
      }

      open_editor(view, "override-add")
      view |> form("#add-price-form", price: params) |> render_change()
      assert has_element?(view, "#override-wins", "cp-cloud / cp-sonnet")
      assert has_element?(view, "#override-missing", "output")

      view |> form("#add-price-form", price: params) |> render_submit()
      refute Repo.exists?(from p in PriceRow, where: p.source_ref == "FIN-212")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      refute has_element?(view, "#add-price-form")

      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-changes", "Override · cp-sonnet · Input")
      assert has_element?(view, "#review-changes", "closes the rate it replaces")

      save_review(view)
      assert Repo.exists?(from p in PriceRow, where: p.source_ref == "FIN-212")
    end

    test "reviewing a local input override keeps the built-in output rate", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing")

      params = %{
        pattern: "cp-glm",
        usage_type: "input",
        usd_per_million: "2.00",
        provenance: "override",
        backend_id: "cp-ollama",
        source_ref: "Power estimate"
      }

      open_editor(view, "override-add")
      view |> form("#add-price-form", price: params) |> render_change()
      assert has_element?(view, "#override-wins", "cp-ollama / cp-glm")
      refute has_element?(view, "#override-missing")
      view |> form("#add-price-form", price: params) |> render_submit()
      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-changes", "Override · cp-glm · Input")
      refute render(element(view, "#review-changes")) =~ "UNPRICED"
    end

    test "local route price deletion is reviewed and revision fenced", %{conn: conn, user: user} do
      assert {:ok, tariff} =
               RouteTariffs.proposal(%{
                 "source" => "delete-fixture",
                 "coverage" => "request",
                 "effective_from" => "2026-10-01T00:00:00Z",
                 "input" => "3",
                 "output" => "15"
               })

      assert {:ok, _} = Tariffs.save(@route, tariff, user.id)
      key = Tariffs.key(@route)
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")
      view |> element("[phx-click=delete_tariff]") |> render_click()
      assert has_element?(view, "#review-changes", "Delete route price")
      assert Tariffs.all()[key]
      render_click(view, "discard_draft")
      assert Tariffs.all()[key]
      view |> element("[phx-click=delete_tariff]") |> render_click()

      assert {:ok, changed} =
               Tariff.normalize(tariff |> Map.delete("revision") |> Map.put("source", "changed"))

      assert {:ok, _} = Tariffs.save(@route, Map.delete(changed, "revision"), user.id)
      save_review(view)
      assert Tariffs.all()[key]["source"] == "changed"
      render_click(view, "discard_draft")
      view |> element("[phx-click=delete_tariff]") |> render_click()
      save_review(view)
      refute Tariffs.all()[key]
      refute has_element?(view, "[phx-click=delete_tariff]")
    end

    test "a route price needs its coverage chosen, then stages and saves", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")
      target = Tariffs.key(@route)

      open_editor(view, "route-tariff-add")
      view |> form("#route-tariff-form", tariff: %{target: target}) |> render_change()

      tariff = %{
        source: "contract-42",
        effective_from: "2026-10-01T00:00:00Z",
        input: "3",
        output: "15"
      }

      view |> form("#route-tariff-form", tariff: tariff) |> render_submit()
      assert has_element?(view, "#tariff-message", "Choose what the rates cover")
      refute has_element?(view, "#review-bar")

      view
      |> form("#route-tariff-form", tariff: Map.put(tariff, :coverage, "request"))
      |> render_submit()

      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert Tariffs.all()[target] == nil
      refute has_element?(view, "#route-tariff-form")
      assert has_element?(view, "#tariff-message", "Staged")

      save_review(view)
      assert %{"coverage" => "request", "source" => "contract-42"} = Tariffs.all()[target]
      dom = Base.url_encode64(target, padding: false)
      assert has_element?(view, "#tariff-#{dom}")

      # A row click opens the stored tariff in the dialog; Edit is also in ⋯.
      assert has_element?(
               view,
               "#tariff-#{dom}-menu-items[role=menu] #tariff-edit-#{dom}",
               "Edit"
             )

      refute has_element?(view, "#tariff-#{dom} button:not([role=menuitem]):not([aria-haspopup])")
      view |> element("#tariff-#{dom} a[data-row-link]") |> render_click()
      assert has_element?(view, "#route-tariff-dialog #route-tariff-form")
      assert has_element?(view, "#route-tariff-form input[value='contract-42']")
    end

    test "the profile rule is shown with the route it leaves without a tariff", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")
      target = Tariffs.key(%{backend: "cp-cloud", model: "cp-opus"})
      open_editor(view, "route-tariff-add")
      view |> form("#route-tariff-form", tariff: %{target: target}) |> render_change()

      view
      |> form("#route-tariff-form",
        tariff: %{
          source: "anthropic.com/pricing",
          effective_from: "2026-10-01T00:00:00Z",
          coverage: "tokens",
          input: "15",
          output: "75"
        }
      )
      |> render_submit()

      save_review(view)
      assert has_element?(view, "#tariff-missing", "cp-cloud/cp-sonnet")
      assert has_element?(view, "#tariff-missing", "ixway/cp-frontier-or-local")
    end

    test "a price feed is a typed form that stages routing.tariff_sources", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")
      open_editor(view, "feed-add")

      view
      |> form("#feed-form",
        feed: %{
          id: "openrouter-list",
          adapter: "openrouter",
          backend: "cp-cloud",
          url: "https://openrouter.ai/api/v1/models",
          freshness: "1",
          freshness_unit: "hours",
          models: %{"0" => %{local: "cp-sonnet", remote: "anthropic/claude-sonnet"}}
        }
      )
      |> render_submit()

      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert Settings.value!("routing.tariff_sources") == %{}

      save_review(view)

      assert %{
               "openrouter-list" => %{
                 "adapter" => "openrouter",
                 "backend" => "cp-cloud",
                 "freshness_seconds" => 3600,
                 "models" => %{"cp-sonnet" => "anthropic/claude-sonnet"}
               }
             } = Settings.value!("routing.tariff_sources")

      refute has_element?(view, "#feed-form")
      menu = "#feed-openrouter-list-menu-items[role=menu]"
      assert has_element?(view, "#{menu} [role=menuitem]#feed-edit-openrouter-list", "Edit")

      assert has_element?(
               view,
               "#{menu} [role=menuitem]#feed-remove-openrouter-list",
               "Remove feed"
             )

      refute has_element?(
               view,
               "#feed-openrouter-list button:not([role=menuitem]):not([aria-haspopup])"
             )

      view |> element("#feed-openrouter-list a[data-row-link]") |> render_click()
      assert has_element?(view, "#feed-dialog #feed-id[value='openrouter-list']")
      assert has_element?(view, "#feed-form input[value='anthropic/claude-sonnet']")
    end

    test "changing the feed form keeps one blank model row", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")
      open_editor(view, "feed-add")

      for adapter <- ~w(litellm openrouter) do
        view |> form("#feed-form", feed: %{adapter: adapter}) |> render_change()
      end

      view |> form("#feed-form", feed: %{backend: "cp-cloud"}) |> render_change()
      assert has_element?(view, "#feed-form input[name='feed[models][0][local]']")
      refute has_element?(view, "#feed-form input[name='feed[models][1][local]']")

      view
      |> form("#feed-form", feed: %{models: %{"0" => %{local: "cp-sonnet", remote: "a/b"}}})
      |> render_change()

      view |> form("#feed-form", feed: %{adapter: "litellm"}) |> render_change()

      assert has_element?(
               view,
               "#feed-form input[name='feed[models][0][local]'][value='cp-sonnet']"
             )

      assert has_element?(view, "#feed-form input[name='feed[models][1][local]']")
      refute has_element?(view, "#feed-form input[name='feed[models][2][local]']")
    end

    test "each editor stays closed until Add, and Cancel closes it", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")

      for {add, dialog, form} <- [
            {"route-tariff-add", "route-tariff-dialog", "route-tariff-form"},
            {"feed-add", "feed-dialog", "feed-form"},
            {"override-add", "override-dialog", "add-price-form"}
          ] do
        refute has_element?(view, "#" <> form), form
        open_editor(view, add)
        assert has_element?(view, "dialog#" <> dialog <> " #" <> form), form
        view |> element("#" <> dialog <> "-cancel") |> render_click()
        refute has_element?(view, "#" <> form), form
      end
    end

    test "closed overrides keep their search anchor and historical bookmark", %{conn: conn} do
      {:ok, _} =
        Table.put_rows([
          %{
            pattern: "cp-sonnet",
            usage_type: "input",
            usd_per_million: "3",
            effective_from: ~U[2025-01-01 00:00:00Z],
            effective_to: ~U[2025-02-01 00:00:00Z],
            provenance: "override",
            backend_id: "cp-cloud",
            source_ref: "closed-rate"
          }
        ])

      row = Repo.get_by!(PriceRow, source_ref: "closed-rate")
      {:ok, view, _} = live(conn, ~p"/configure/pricing?focus=override-#{row.id}")
      assert has_element?(view, "#closed-overrides #closed-#{row.id} #override-#{row.id}")
    end

    test "Edit on an override opens the form filled from it, to stage a replacement",
         %{conn: conn} do
      {:ok, _} =
        Table.put_rows([
          %{
            pattern: "cp-sonnet",
            usage_type: "input",
            usd_per_million: "3",
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "override",
            backend_id: "cp-cloud",
            source_ref: "FIN-100"
          }
        ])

      Table.refresh()
      row = Repo.get_by!(PriceRow, source_ref: "FIN-100")
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")
      refute has_element?(view, "#add-price-form")

      # A row click opens the override's editor; its ledger is a ⋯ item.
      menu = "#override-#{row.id}-menu-items[role=menu]"
      assert has_element?(view, "#{menu} [role=menuitem]#override-edit-#{row.id}", "Edit")

      assert has_element?(
               view,
               "#{menu} a[role=menuitem]#override-#{row.id}-requests",
               "View requests"
             )

      refute has_element?(view, "#override-#{row.id}-requests[data-row-link]")
      view |> element("#override-#{row.id} a[data-row-link]") |> render_click()
      assert has_element?(view, "#override-dialog #price-pattern[value='cp-sonnet']")
      assert has_element?(view, "#price-source[value='FIN-100']")
      assert has_element?(view, "#override-replaces", "$3")

      view
      |> form("#add-price-form", price: %{usd_per_million: "2.50"})
      |> render_submit()

      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      refute has_element?(view, "#add-price-form")
    end

    test "Finance may refresh provider pricing; it stages and runs as an operation",
         %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=prices")
      refute has_element?(view, "#capability-refresh-refused")

      view |> element("#catalogue-preview") |> render_click()
      assert has_element?(view, "#catalogue-preview-result", "Nothing was written")
      # cp-cloud is an Anthropic provider. The seeder declines one of its
      # llm_db entries, so the preview says why; the reason is catalogue data,
      # so the sentence is checked against the catalogue's own reason.
      {:error, reason} =
        LLMDB.models(:anthropic)
        |> Enum.find(&(&1.id == "claude-haiku-5-5"))
        |> CatalogRates.standard()

      assert has_element?(view, "#catalogue-preview-skipped", CatalogRates.explain(reason))

      # The one it loads says what its rows leave out (ADR-0277).
      assert has_element?(view, "#catalogue-preview-loaded", "claude-sonnet-5-5")
      assert has_element?(view, "#catalogue-preview-loaded", "web search metered")
      assert has_element?(view, "#catalogue-preview-loaded", "Batch API")

      view |> element("#catalogue-refresh") |> render_click()
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      refute Repo.exists?(from o in Operation, where: o.kind == "pricing_seed")

      save_review(view)
      assert Repo.exists?(from o in Operation, where: o.kind == "pricing_seed")
    end
  end

  describe "forged events" do
    test "a role that cannot open Pricing cannot stage there", %{conn: conn} do
      %{conn: conn} = signed_in(conn, "analyst")
      assert {:error, {:redirect, %{to: to}}} = live(conn, ~p"/configure/pricing")
      refute to =~ "/configure/pricing"
    end

    test "a staged change the viewer may not make is refused at save" do
      scope = Scope.for_user(user_fixture(%{role: "analyst"}))

      for payload <- [
            %{kind: :refresh},
            %{
              kind: :override,
              row: %{
                pattern: "cp-sonnet",
                usage_type: "input",
                usd_per_million: "0.01",
                provenance: "override",
                source_ref: "forged",
                backend_id: nil
              }
            }
          ] do
        assert {:error, :forbidden} =
                 PricingChange.commit(scope, %{payload: payload})
      end

      refute Repo.exists?(from p in PriceRow, where: p.source_ref == "forged")
    end

    test "a forged baseline mode is refused at save and changes nothing" do
      {:ok, _} =
        BaselineDeclaration.put_field(
          Scope.for_user(user_fixture(%{role: "finance"})),
          "route",
          %{"backend" => "cp-cloud", "model" => "cp-sonnet"},
          nil
        )

      scope = Scope.for_user(user_fixture(%{role: "analyst"}))

      payload = %{kind: :baseline, field: "basis", value: "declared", before: "requested"}

      assert {:error, :forbidden} = PricingChange.commit(scope, %{payload: payload})
      assert Registry.baseline().basis == :requested
    end
  end

  describe "the Baseline editor" do
    setup %{conn: conn}, do: signed_in(conn, "finance")

    test "names a provider, states its consequences, and saves field by field", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=baseline")
      assert has_element?(view, "#baseline-none")

      route = Jason.encode!(["cp-cloud", "cp-sonnet"])

      view |> form("#baseline-form", baseline: %{route: route}) |> render_change()
      assert has_element?(view, "#review-bar-count", "1 unsaved change")

      view
      |> form("#baseline-form",
        baseline: %{
          route: route,
          ref: "MSA-2026-114",
          monthly_cap_usd: "40000",
          monthly_cap_usd_none: "false"
        }
      )
      |> render_change()

      assert has_element?(view, "#review-bar-count", "3 unsaved changes")

      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-changes", "Baseline model")
      assert has_element?(view, "#review-changes", "cp-cloud / cp-sonnet")
      assert has_element?(view, "#review-changes", "nothing is recomputed")
      refute has_element?(view, "#review-changes", "Recomputes")

      save_review(view)

      assert %{model: "cp-sonnet", backend: "cp-cloud", ref: "MSA-2026-114"} =
               Registry.baseline()

      assert Decimal.equal?(Registry.baseline().monthly_cap_usd, 40_000)
      assert has_element?(view, "#baseline-in-force", "cp-cloud / cp-sonnet")
    end

    test "prices against each request's model by default; one declared model is a choice that stages",
         %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/pricing?tab=baseline")

      # The default needs no declaration: with none, the choice waits for a model.
      assert has_element?(view, "#baseline-basis-0[checked]")
      assert has_element?(view, "#baseline-basis-1[disabled]")
      assert has_element?(view, "#baseline-basis-help", "asked for")

      route = Jason.encode!(["cp-cloud", "cp-sonnet"])
      view |> form("#baseline-form", baseline: %{route: route}) |> render_change()
      assert has_element?(view, "#baseline-route-help", "fallback")

      view
      |> form("#baseline-form", baseline: %{route: route, basis: "declared"})
      |> render_change()

      assert has_element?(view, "#review-bar-count", "2 unsaved changes")
      assert has_element?(view, "#baseline-basis-1[checked]")

      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-changes", "Price savings against")
      assert has_element?(view, "#review-changes", "One declared model for everything")

      save_review(view)

      assert %{model: "cp-sonnet", basis: :declared} = Registry.baseline()

      view
      |> form("#baseline-form", baseline: %{route: route, basis: "requested"})
      |> render_change()

      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      save_review(view)
      assert Registry.baseline().basis == :requested
    end
  end

  defp select_route(view, target) do
    form = element(view, "#route-inspector-form")
    render_change(form, %{"mode" => "route", "_target" => ["mode"]})
    render_change(form, %{"backend" => target.backend, "_target" => ["backend"]})
    assert has_element?(view, "#inspect-model option[value='#{target.model}']")
    render_change(form, %{"model" => target.model, "_target" => ["model"]})
  end
end
