defmodule IxwayWeb.ConfigureAreasTest do
  @moduledoc """
  SettingsLive is Configure (ADR-0212, O1, O13): each area renders the rows
  and editors of its own object, and every editor renders in exactly one
  place, the tab that owns it.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Codex.Accounts
  alias Ixway.CodexAccountFixture
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{SettingPresentation, Settings}
  alias IxwayWeb.Configure

  setup %{conn: conn} do
    %{conn: log_in_user(conn, user_fixture(%{role: "owner"}))}
  end

  # {element id, area, tab}: the one page each editor, panel or row lives on.
  @homes [
    {"backend-management", "providers", ["subscriptions", "local", "cloud"]},
    {"managed-subscriptions", "providers", "subscriptions"},
    {"subscription-pool-management", "providers", "pools"},
    {"subscription-owner-management", "providers", "subscriptions"},
    {"subscription-pools", "providers", "subscriptions"},
    {"setting-routing-profiles", "providers", "local"},
    {"routing-profile-setup", "routing", "profiles"},
    {"system-one-setup", "routing", "judges"},
    {"setting-routing-system_one-profiles", "routing", "judges"},
    {"system-one-campaign-setup", "routing", "experiments"},
    {"routing-policy-list", "routing", "policy"},
    {"routing-readiness", "routing", "advanced"},
    {"routing-policy-overrides", "routing", "advanced"},
    {"setting-routing-dispatch", "routing", "advanced"},
    {"pricing-overrides", "pricing", "prices"},
    {"route-tariffs", "pricing", "prices"},
    {"provider-catalogue", "pricing", "prices"},
    {"setting-pricing-tariffs", "pricing", "prices"},
    {"setting-routing-tariff_sources", "pricing", "prices"},
    {"pricing-baseline", "pricing", "baseline"},
    {"settings-shaping-panel", "optimization", "shaping"},
    {"setting-prompt_cache-enabled", "optimization", "caching"},
    {"setting-semantic_cache-enabled", "optimization", "caching"},
    {"org-units-panel", "organization", "units"},
    {"org-people-panel", "organization", "people"},
    {"org-principals", "organization", "people"},
    {"org-unassigned-panel", "organization", "unassigned"},
    {"enterprise-posture", "data", nil},
    {"setting-retention-raw_capture_days", "data", nil},
    {"labeling-setup", "intelligence", "labeling"},
    {"setting-extract-session_tier", "intelligence", "labeling"},
    {"categories-form", "intelligence", "categories"},
    {"setting-ask-enabled", "intelligence", "ask"},
    {"setting-query-enabled", "intelligence", "ask"},
    {"setting-intel-embedder", "intelligence", "local"},
    {"setting-sessions-settle_after_seconds", "intelligence", "advanced"},
    {"setting-gateway-max_body_bytes", "instance", "system"},
    {"setting-jobs-default_concurrency", "instance", "system"},
    {"operation-catalog", "instance", "operations"},
    {"setting-metrics-enabled", "instance", "integrations"},
    {"setting-gateway-topology", "instance", "topology"},
    {"setting-history", "instance", "topology"},
    {"bootstrap-notice", "instance", "topology"}
  ]

  # One test per Configure page rather than one test mounting every page: a
  # single test over two dozen mounts runs past the timeout on a loaded box.
  @pages for %{view: :settings} = area <- Configure.areas(),
             tab <-
               if(area.tabs == [],
                 do: [nil],
                 else: Enum.map(area.tabs ++ Map.get(area, :details, []), & &1.id)
               ),
             do: {area.slug, tab}

  for {slug, tab} <- @pages do
    @tag page: {slug, tab}
    test "every editor and row renders on its own tab and on no other: #{slug}/#{tab}",
         %{conn: conn, page: {slug, tab}} do
      if {slug, tab} == {"providers", "local"}, do: Ixway.SettingsFixtures.local_provider!()
      if {slug, tab} == {"providers", "subscriptions"}, do: connect_subscription!()
      {:ok, view, _html} = live(conn, Configure.tab_path(slug, tab))

      for {id, home_area, home_tab} <- @homes do
        # A tabless area is one page; an area's tab is a page of its own.
        home? = home_area == slug and (is_nil(home_tab) or tab in List.wrap(home_tab))

        assert has_element?(view, visible_row(slug, id)) == home?,
               "##{id} should #{if home?, do: "", else: "not "}render on #{slug}/#{tab}"
      end
    end
  end

  test "the editors that left Traffic flow and Fleet render on their Configure pages", %{
    conn: conn
  } do
    connect_subscription!()

    for {path, id} <- [
          {"/configure/providers", "backend-management"},
          {"/configure/providers", "subscription-pools"},
          {"/configure/routing", "routing-profile-setup"},
          {"/configure/routing?tab=judges", "system-one-setup"},
          {"/configure/routing?tab=experiments", "system-one-campaign-setup"},
          # The retired Tariffs, Overrides and Feeds tabs open Prices.
          {"/configure/pricing?tab=tariffs", "route-tariffs"},
          {"/configure/pricing?tab=overrides", "pricing-overrides"},
          {"/configure/pricing?tab=feeds", "setting-routing-tariff_sources"}
        ] do
      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "##{id}"), "#{id} on #{path}"
    end
  end

  test "every catalogued setting names an area and a tab that exist (O13)" do
    for %{key: key, area: area, tab: tab} <- Settings.definitions() do
      # Access › Security is the one page outside `SettingsLive` that holds rows.
      assert %{view: view, tabs: tabs} = Configure.area(area), key
      assert view == :settings or {area, tab} == {"access", "security"}, key

      if tabs == [],
        do: assert(is_nil(tab), key),
        else: assert(tab in Enum.map(Configure.pages(area), & &1.id), key)
    end

    assert SettingPresentation.area("routing.profiles") == %{area: "providers", tab: "local"}
    assert SettingPresentation.area("pricing.tariffs") == %{area: "pricing", tab: "prices"}

    assert SettingPresentation.area("security.require_mfa_for_authority_roles") ==
             %{area: "access", tab: "security"}
  end

  for {slug, tab} <- @pages do
    @tag page: {slug, tab}
    test "an area renders no row that belongs to another object: #{slug}/#{tab}",
         %{conn: conn, page: {slug, tab}} do
      if {slug, tab} == {"providers", "local"}, do: Ixway.SettingsFixtures.local_provider!()
      if {slug, tab} == {"providers", "subscriptions"}, do: connect_subscription!()
      {:ok, view, _html} = live(conn, Configure.tab_path(slug, tab))

      for setting <- Settings.definitions(),
          setting.key not in ~w(shaping.enabled shaping.families shaping.retrieval extract.decisions),
          not (setting.area == slug and (is_nil(tab) or setting.tab == tab)) do
        refute has_element?(
                 view,
                 visible_row(slug, "setting-#{String.replace(setting.key, ".", "-")}")
               ),
               "#{setting.key} on #{slug}/#{tab}"
      end
    end
  end

  # Optimization keeps its two sibling panels mounted for immediate switching.
  defp visible_row("optimization", id), do: "#settings-workspace ##{id}:not([hidden] *)"
  defp visible_row(_area, id), do: "##{id}"

  test "an old setting anchor resolves to the area and tab that render it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/configure/providers")

    locations =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#settings-workspace")
      |> LazyHTML.attribute("data-settings-locations")
      |> hd()
      |> Jason.decode!()

    for {anchor, destination} <- [
          {"setting-gateway-topology", "/configure/instance?tab=topology"},
          {"setting-prompt_cache-enabled", "/configure/optimization?tab=caching"},
          {"setting-routing-tariff_sources", "/configure/pricing"},
          {"setting-routing-dispatch", "/configure/routing?tab=advanced"},
          {"routing-policy-overrides", "/configure/routing?tab=advanced"},
          {"setting-retention-raw_capture_days", "/configure/data"},
          {"settings-group-shaping", "/configure/optimization"},
          {"pricing-overrides", "/configure/pricing"},
          {"mint-key-form", "/configure/access?tab=credentials"},
          {"operator-secrets", "/configure/access?tab=secrets"}
        ] do
      assert locations[anchor] == destination <> "#" <> anchor, anchor
    end

    # The claim form became Unassigned activity; its old anchor opens that.
    assert locations["identity-form"] ==
             "/configure/organization?tab=unassigned#org-unassigned-panel"
  end

  describe "gating" do
    test "an operator cannot open Data & privacy and is sent to /configure", %{conn: _conn} do
      conn = log_in_user(build_conn(), user_fixture(%{role: "operator"}))

      assert {:error, {:redirect, %{to: "/configure"}}} = live(conn, "/configure/data")
      assert {:ok, _view, _html} = live(conn, "/configure/instance")
      assert {:ok, _view, _html} = live(conn, "/configure/pricing")
    end

    test "/configure then opens Setup", %{conn: _conn} do
      conn = log_in_user(build_conn(), user_fixture(%{role: "operator"}))
      assert conn |> get("/configure") |> redirected_to() == "/configure/setup"
    end

    test "a reader who came from a space keeps its way back", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/pricing?from=org")
      assert has_element?(view, "#configure-back", "Back to Organization")

      # The space survives a patch inside Configure.
      view |> element("#settings-tab-prices") |> render_click()
      assert has_element?(view, "#configure-back", "Back to Organization")
    end
  end

  defp connect_subscription! do
    {:ok, key, _token} = Keys.create_key(%{name: "subscription-fixture"})

    attrs =
      CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        key.id,
        System.system_time(:second) + 3600
      )

    {:ok, _account} = Accounts.import(attrs)
  end
end
