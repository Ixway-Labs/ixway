defmodule IxwayWeb.SettingsRefusalsTest do
  @moduledoc """
  What Settings says when a change is refused or discards something: every
  refusal is a sentence rather than a crash or an Elixir term, a topology
  refusal names the field at fault, and resetting the topology says what it
  throws away.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.BillingFixtures, only: [setup_authority: 1]
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  import Ecto.Query

  alias Ixway.Billing.Authority
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.PriceRow
  alias Ixway.Repo
  alias IxwayWeb.Configure.{PricingChange, Review}

  setup :register_and_log_in_user
  setup :setup_authority

  @keys ~w(gateway.topology pricing.tariffs gateway.max_body_bytes)

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Enum.each(@keys, &:ets.delete(SettingsCache.table(), &1))
    Registry.reload()

    on_exit(fn ->
      Enum.each(@keys, &:ets.delete(SettingsCache.table(), &1))

      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  describe "a refused write" do
    test "hosted prices say why, and the page survives the save", %{conn: conn} do
      Application.put_env(:ixway, Authority, mode: :hosted)
      # The old Tariffs address opens Prices, where an override stages.
      {:ok, view, _html} = live(conn, ~p"/configure/pricing?tab=tariffs")

      row = %{
        pattern: "hosted-model",
        usage_type: "input",
        usd_per_million: "1.00",
        provenance: "override",
        backend_id: "",
        source_ref: "hosted-refusal"
      }

      view |> element("#override-add") |> render_click()
      view |> form("#add-price-form", price: row) |> render_submit()
      html = save_review(view)

      key = PricingChange.override_key(%{row | backend_id: nil})

      assert has_element?(
               view,
               "#review-refused-#{Review.object_dom(key)}",
               "Not saved: prices on this hosted deployment change only " <>
                 "through an approved pricing proposal"
             )

      refute html =~ ":managed_pricing"
      assert has_element?(view, "#pricing-overrides")

      refute Repo.exists?(from p in PriceRow, where: p.source_ref == "hosted-refusal")
    end

    test "an invalid topology names the field at fault instead of 'invalid value'", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=topology")

      topology = %{
        "backends" => [
          %{
            "id" => "bad-url",
            "dialect" => "openai_chat",
            "engine" => "local",
            "base_url" => "ftp://127.0.0.1",
            "auth" => "none",
            "models" => ["m"]
          }
        ]
      }

      view
      |> form("#setting-gateway-topology",
        setting: %{key: "gateway.topology", value: Jason.encode!(topology)}
      )
      |> render_submit()

      assert has_element?(
               view,
               "#stage-error-gateway-topology",
               "Not staged: backend bad-url: base_url must be"
             )

      refute has_element?(view, "#review-bar")
      assert Registry.backend("bad-url") == :error
    end

    test "a value that does not parse is described rather than crashing the page", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=system")

      view
      |> form("#setting-gateway-max_body_bytes",
        setting: %{key: "gateway.max_body_bytes", value: "a lot"}
      )
      |> render_submit()

      assert has_element?(
               view,
               "#stage-error-gateway-max_body_bytes",
               "Not staged: enter a whole number above zero."
             )

      assert has_element?(view, "#setting-gateway-max_body_bytes")
    end

    test "a saved setting is named by its label, not its key", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=system")

      view
      |> form("#setting-gateway-max_body_bytes",
        setting: %{key: "gateway.max_body_bytes", value: "2000000", value_unit: "B"}
      )
      |> render_submit()

      html = view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-gateway-max_body_bytes", "Request size limit")
      refute html =~ "gateway.max_body_bytes</span>"

      assert save_review(view) =~ "1 change saved and in effect."
      assert Settings.value!("gateway.max_body_bytes") == 2_000_000
    end
  end

  describe "the gateway topology row" do
    test "says where the topology comes from, and resetting it names what is discarded", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=topology")
      assert has_element?(view, "#topology-row-source[data-source=default]", "From config files.")

      assert {:ok, _} =
               Settings.put("gateway.topology", %{
                 "backends" => [
                   %{
                     "id" => "saved-here",
                     "dialect" => "openai_chat",
                     "engine" => "local",
                     "base_url" => "http://127.0.0.1:1",
                     "auth" => "none",
                     "models" => ["m"]
                   }
                 ]
               })

      {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=topology")

      assert has_element?(
               view,
               "#topology-row-source[data-source=store]",
               "Saved in this instance."
             )

      reset = "#reset-gateway-topology"
      assert has_element?(view, reset, "Discard saved topology")

      view |> element(reset) |> render_click()
      view |> element("#review-bar-review") |> render_click()

      assert has_element?(
               view,
               "[data-consequence='gateway.topology']",
               "routing profile, savings baseline and Codex backend"
             )

      assert has_element?(view, "[data-consequence='gateway.topology']", "config files")
      assert Registry.backend("saved-here") != :error

      save_review(view)
      assert Registry.backend("saved-here") == :error
    end
  end

  test "a search that finds nothing says what search covers and where the rest lives", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/configure/providers")
    assert palette_paths(view, "ixk_team_key") == []
    refute has_element?(view, "#settings-search")
    assert "/configure/providers" in palette_paths(view, "Providers & Models")
  end

  test "anchors other pages link to resolve to the area and tab that render them", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/configure/organization")

    locations =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#settings-workspace")
      |> LazyHTML.attribute("data-settings-locations")
      |> hd()
      |> Jason.decode!()

    assert locations["unclaimed"] ==
             "/configure/organization?tab=unassigned#org-unassigned-panel"

    assert locations["baseline-details"] == "/configure/pricing?tab=baseline#pricing-baseline"
    assert locations["pricing-baseline"] == "/configure/pricing?tab=baseline#pricing-baseline"
    assert locations["pricing-overrides"] == "/configure/pricing#pricing-overrides"
  end
end
