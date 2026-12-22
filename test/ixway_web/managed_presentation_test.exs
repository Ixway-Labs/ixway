defmodule IxwayWeb.ManagedPresentationTest do
  @moduledoc """
  ADR-0252 decisions 1 and 2 in the rendered Configure pages: on a managed
  installation every deployment-owned setting renders as its catalogue says
  — shown, read-only with "managed by your host", or absent — and a forged
  review save of a customer document carrying a host-owned value is refused.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.OIDCFixtures
  import Phoenix.LiveViewTest

  alias Ixway.EfficiencyFixtures
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.ManagedPolicy
  alias Ixway.Operator.{Setting, SettingPresentation, Settings, SettingsCache}
  alias Ixway.Repo
  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.{Review, SettingRow}

  setup %{conn: conn} do
    {_, _owner, binding} = external_user_fixture()
    {token, _authenticated} = external_session_fixture(binding)
    on_exit(fn -> SettingsCache.delete("gateway.topology") end)
    %{conn: init_test_session(conn, %{user_token: token}), binding: binding}
  end

  # Every Configure page that renders setting rows, mounted once.
  # Access › Security is the one page outside `SettingsLive` that renders rows.
  defp rendered_pages(conn) do
    pages =
      for %{view: :settings} = area <- Configure.areas(),
          tab <-
            if(area.tabs == [],
              do: [nil],
              else: Enum.map(area.tabs ++ Map.get(area, :details, []), & &1.id)
            ),
          do: {area.slug, tab}

    for {slug, tab} <- pages ++ [{"access", "security"}], into: %{} do
      {:ok, view, _html} = live(conn, Configure.tab_path(slug, tab))
      {{slug, tab}, view}
    end
  end

  # The host's deployment configuration. Labeling's route belongs to a way of
  # labeling, and the composed editor draws no field for a way not in use, so
  # a shown route renders where labeling runs: a host that labels.
  defp host_labels do
    original = Application.get_env(:ixway, Ixway.Observe.Extract)

    Application.put_env(
      :ixway,
      Ixway.Observe.Extract,
      Keyword.merge(original || [], backend: :self, model: "claude-haiku-4-5")
    )

    on_exit(fn -> Application.put_env(:ixway, Ixway.Observe.Extract, original || []) end)
  end

  test "every deployment-owned setting renders shown or hidden per the hosted table", f do
    host_labels()
    pages = rendered_pages(f.conn)

    for {key, presentation} <- ManagedPolicy.presentations() do
      selector = "#setting-#{SettingRow.dom_key(key)}"
      %{area: area, tab: tab} = SettingPresentation.area(key)

      case presentation do
        :shown ->
          view = Map.fetch!(pages, {area, tab})
          assert has_element?(view, selector), "#{key} is not shown on #{area}/#{tab}"

          assert has_element?(view, "#{selector} .ix-tag", "managed by your host"),
                 "#{key} is shown without the host's lock"

        :hidden ->
          for {page, view} <- pages,
              do: refute(has_element?(view, selector), "#{key} renders on #{inspect(page)}")
      end
    end
  end

  test "a managed owner who completes first-request setup sees no host-inference invitation", %{
    conn: conn
  } do
    assert ManagedPolicy.managed?()
    snapshot = Registry.snapshot()
    on_exit(fn -> Registry.restore(snapshot) end)

    :ok =
      Registry.put_backend(%Backend{
        id: "managed-setup",
        provider: :anthropic,
        dialect: :anthropic,
        models: ["synthetic-model"]
      })

    EfficiencyFixtures.seed(requests: 1)

    {:ok, setup, _html} = live(conn, ~p"/configure/setup")
    assert has_element?(setup, "#setup-step-first_request[data-state=done]")
    assert has_element?(setup, "#setup-next", "Your gateway is serving requests")
    refute has_element?(setup, "#setup-intelligence-invitation")
    refute has_element?(setup, "#setup-intelligence-later")
  end

  test "customer-only Configure omits host settings and preserves customer controls", %{
    conn: conn
  } do
    original = Application.fetch_env(:ixway, ManagedPolicy)

    Application.put_env(
      :ixway,
      ManagedPolicy,
      Keyword.put(Application.get_env(:ixway, ManagedPolicy, []), :presentation, :customer_only)
    )

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, ManagedPolicy, value)
        :error -> Application.delete_env(:ixway, ManagedPolicy)
      end
    end)

    assert Enum.map(Configure.tabs("instance"), & &1.id) == ["operations", "topology"]

    for %{slug: area, tabs: tabs} <- Configure.areas(), tab <- tabs, tab[:host_only] do
      refute Enum.any?(
               Settings.definitions(),
               &(&1.area == area and &1.tab == tab.id and ManagedPolicy.visible?(&1.key))
             )
    end

    {:ok, instance, _} = live(conn, ~p"/configure/instance?tab=system")
    assert has_element?(instance, "#operation-card-audit")
    refute has_element?(instance, "#operation-card-rollups_rebuild")
    refute has_element?(instance, "#settings-tab-integrations")

    {:ok, data, html} = live(conn, ~p"/configure/data")
    assert has_element?(data, "#setting-gateway-raw_capture")
    refute html =~ "setting-gateway-max_body_bytes"
    refute html =~ "Raw body retention:"

    {:ok, setup, _} = live(conn, ~p"/configure/setup")
    refute has_element?(setup, "button[phx-click=setup_load_prices]")
  end

  test "step-up appears only where an external owner can make changes", %{
    conn: conn,
    binding: binding
  } do
    {weak_token, _} = external_session_fixture(binding, %{"acr" => "basic", "amr" => ["pwd"]})
    conn = init_test_session(conn, %{user_token: weak_token})
    {:ok, providers, _} = live(conn, ~p"/configure/providers")

    assert has_element?(
             providers,
             "#settings-reauthenticate a[href='/auth/oidc_step_up?return_to=%2Fconfigure%2Fproviders']"
           )

    refute has_element?(providers, "#settings-reauthenticate", "password sign-in")
    {:ok, view, _} = live(conn, ~p"/configure/instance?tab=integrations")
    assert has_element?(view, ".ix-tag", "managed by your host")
    refute has_element?(view, "#settings-reauthenticate")
  end

  test "with the host's labeling off, its way shows locked and no route is drawn", f do
    {:ok, view, _html} = live(f.conn, ~p"/configure/intelligence?tab=labeling")

    assert has_element?(view, "#setting-extract-backend .ix-tag", "managed by your host")
    refute has_element?(view, "#setting-extract-model")
    refute has_element?(view, "#labeling-remote-gateway")
  end

  test "with the host labeling through ixway, the route shows locked and no empty fold", f do
    host_labels()
    {:ok, view, _html} = live(f.conn, ~p"/configure/intelligence?tab=labeling")

    assert has_element?(view, "#setting-extract-model .ix-tag", "managed by your host")
    # Its address and credential are the host's and hidden, so the fold has nothing.
    refute has_element?(view, "#labeling-remote-gateway")
  end

  test "a setting hidden by the host cannot be staged or restored to a review", %{conn: conn} do
    key = "gateway.max_capture_bytes"
    {:ok, view, _html} = live(conn, ~p"/configure/data")
    assert has_element?(view, "#setting-gateway-max_capture_bytes")

    socket = :sys.get_state(view.pid).socket
    {:ok, draft_socket} = Review.stage_value(socket, key, 123_456, nil)
    assert {:ok, return_path, false} = Review.timeout_path(draft_socket)
    {:ok, mixed_draft} = Review.stage_value(draft_socket, "gateway.raw_capture", false, nil)
    assert {:ok, verify_path} = Review.return_path(mixed_draft)

    original = Application.get_env(:ixway, ManagedPolicy, [])

    Application.put_env(
      :ixway,
      ManagedPolicy,
      Keyword.put(original, :presentation, :customer_only)
    )

    on_exit(fn -> Application.put_env(:ixway, ManagedPolicy, original) end)

    refute ManagedPolicy.visible?(key)
    assert Review.draft(draft_socket.assigns) == %{}
    assert Review.entries(%{key => %{key: key, value: 123_456, order: 0}}) == []

    {:ok, restored, _html} = live(conn, return_path)
    refute has_element?(restored, "#review-bar")

    assert render_hook(restored, "stage_setting", %{
             "setting" => %{"key" => key, "value" => "123456"}
           }) =~ "That setting is not on this page."

    assert render_hook(restored, "stage_reset", %{"key" => key}) =~
             "That setting is not on this page."

    refute has_element?(restored, "#review-bar")

    {:ok, review, _html} = live(conn, verify_path)
    assert has_element?(review, "#review-bar-count", "1 unsaved change")
    refute Repo.get(Setting, "gateway.raw_capture")
  end

  test "a hidden setting is not found by Configure search either", f do
    {:ok, view, _html} = live(f.conn, ~p"/configure/instance")

    refute Enum.any?(
             palette_paths(view, "concurrency"),
             &String.ends_with?(&1, "#setting-jobs-default_concurrency")
           )

    refute has_element?(view, "[id^='instance-expert']")
  end

  test "a forged review save of a topology naming a non-shipped module is refused", f do
    {:ok, view, _html} = live(f.conn, ~p"/configure/instance?tab=topology")

    document = %{
      "backends" => [
        %{
          "id" => "forged",
          "provider" => "anthropic",
          "auth" => %{"type" => "api_key", "secret" => "forged-key"},
          "models" => ["claude-sonnet-4-5"]
        }
      ],
      "intents" => [
        %{
          "name" => "ixway/forged",
          "capability" => "standard",
          "targets" => [%{"backend" => "forged", "model" => "claude-sonnet-4-5"}],
          "strategy" => %{"module" => "Ixway.RoutingTestStrategy"}
        }
      ]
    }

    render_submit(view, "stage_setting", %{
      "setting" => %{
        "key" => "gateway.topology",
        "value" => Jason.encode!(document),
        "revision" => to_string(Settings.revision("gateway.topology"))
      }
    })

    view |> element("#review-bar-save") |> render_click()

    refute Repo.get(Setting, "gateway.topology")
    assert render(view) =~ "does not ship"
  end
end
