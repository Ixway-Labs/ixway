defmodule IxwayWeb.ProviderModelTablesTest do
  @moduledoc """
  The model tables on Configure › Local Providers and Cloud Providers: they
  open on Enabled, group the filtered result by quality or capability, open
  Model specs in a dialog and offer Self-hosted only where self-hosted rows
  live.
  """
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, SettingsCache}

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
    end)

    local("first", "shared, small, unknown")
    local("second", "shared")

    assert {:ok, _} =
             Connections.save_models(
               [
                 declared("first", "shared", "frontier", ~w(tools vision)),
                 declared("first", "small", "light", ~w(tools)),
                 declared("second", "shared", "frontier", ~w(vision tools))
               ],
               nil
             )

    :ok
  end

  describe "the Enabled default" do
    test "the local tab opens on Enabled and All lists the models that are off", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      shared = row("first", "shared")
      assert has_element?(view, "#model-filter-show input[value=enabled][checked]")
      assert has_element?(view, "#provider-models-count", "Showing 4 of 4")

      # Turned off in this draft, the row stays listed so it can be turned back.
      view |> form(shared <> "-form", model: %{enabled: "false"}) |> render_change()
      assert has_element?(view, shared <> "-staged")
      view |> form(shared <> "-form", model: %{enabled: "true"}) |> render_change()
      refute has_element?(view, "#review-bar")

      view |> form(shared <> "-form", model: %{enabled: "false"}) |> render_change()
      view |> element("#review-bar-save") |> render_click()
      assert {:ok, %{models: ["small", "unknown"]}} = Registry.backend("first")

      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      refute has_element?(view, shared)
      assert has_element?(view, "#provider-models-count", "Showing 3 of 3")

      view |> form("#model-filter", filter: %{show: "all"}) |> render_change()
      assert has_element?(view, shared)
      assert has_element?(view, "#model-filter-show input[value=all][checked]")

      # An explicit view survives search and a provider choice, and enables nothing.
      view |> form("#model-filter", filter: %{query: "shared"}) |> render_change()
      assert has_element?(view, shared)
      assert has_element?(view, row("second", "shared"))
      view |> form("#model-filter", filter: %{provider: ["first"]}) |> render_change()
      assert has_element?(view, shared)
      refute has_element?(view, row("second", "shared"))
      assert {:ok, %{models: ["small", "unknown"]}} = Registry.backend("first")
    end

    test "the cloud tab opens on Enabled, and with nothing enabled it leads to All", %{
      conn: conn
    } do
      cloud("anthropic-prod", "claude-sonnet-4-5")
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
      old = row("anthropic-prod", "claude-sonnet-4-5")

      assert has_element?(view, "#model-filter-show input[value=enabled][checked]")
      refute has_element?(view, old)
      assert has_element?(view, "#provider-models-empty", "No models are enabled here yet")

      view |> element("#provider-models-view-all") |> render_click()
      assert has_element?(view, "#model-filter-show input[value=all][checked]")
      assert has_element?(view, old)
      refute has_element?(view, "#provider-models-empty")
    end

    test "the cloud tab lists an enabled model and hides one that is off", %{conn: conn} do
      cloud("anthropic-prod", "claude-sonnet-4-5, claude-sonnet-5-5")
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
      assert has_element?(view, row("anthropic-prod", "claude-sonnet-5-5"))
      refute has_element?(view, row("anthropic-prod", "claude-sonnet-4-5"))

      view |> form("#model-filter", filter: %{show: "all"}) |> render_change()
      assert has_element?(view, row("anthropic-prod", "claude-sonnet-4-5"))
    end
  end

  describe "the Show filters each tab offers" do
    test "Self-hosted is offered on Local only, and a stale one resolves on Cloud", %{
      conn: conn
    } do
      cloud("anthropic-prod", "claude-sonnet-5-5")
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      assert has_element?(view, "#model-filter-show input[value=self_hosted]")
      view |> form("#model-filter", filter: %{show: "self_hosted"}) |> render_change()
      assert has_element?(view, "#model-filter-show input[value=self_hosted][checked]")
      assert has_element?(view, row("first", "unknown"))

      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=cloud")
      refute has_element?(view, "#model-filter-show input[value=self_hosted]")

      for value <- ~w(all enabled unpriced),
          do: assert(has_element?(view, "#model-filter-show input[value=#{value}]"))

      view
      |> element("#model-filter")
      |> render_change(%{"filter" => %{"query" => "", "show" => "self_hosted"}})

      assert has_element?(view, "#model-filter-show input[value=enabled][checked]")
      assert has_element?(view, row("anthropic-prod", "claude-sonnet-5-5"))
      assert has_element?(view, "#provider-models-count", "Showing 1 of 1")
    end
  end

  describe "Group by" do
    test "quality groups by class, keeping unclassified models visible", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      assert has_element?(view, "#model-filter-group input[value=quality][checked]")

      assert groups(view) == ~w(quality-frontier quality-light quality-none)
      frontier = "#provider-models-group-quality-frontier"
      assert has_element?(view, frontier <> "-title", "Frontier")
      assert has_element?(view, frontier <> "-title", "2 models")
      # Two connections serving the same model ID stay apart.
      assert has_element?(view, frontier <> " " <> row("first", "shared"))
      assert has_element?(view, frontier <> " " <> row("second", "shared"))
      assert has_element?(view, "#provider-models-group-quality-none " <> row("first", "unknown"))
    end

    test "capability groups each model once under its full set", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      view |> form("#model-filter", filter: %{group: "capability"}) |> render_change()

      assert groups(view) == ~w(capability-tools capability-tools-vision capability-unknown)
      both = "#provider-models-group-capability-tools-vision"
      assert has_element?(view, both <> "-title", "Tools + Vision")
      assert has_element?(view, both <> " " <> row("first", "shared"))
      assert has_element?(view, both <> " " <> row("second", "shared"))

      assert has_element?(
               view,
               "#provider-models-group-capability-unknown-title",
               "Capabilities unknown"
             )

      html = render(view)

      for {backend, model} <- [{"first", "shared"}, {"first", "small"}, {"second", "shared"}] do
        id = "id=\"" <> String.trim_leading(row(backend, model), "#") <> "\""
        assert length(String.split(html, id)) == 2, "#{backend}/#{model} drawn once"
      end
    end

    test "the whole filtered result is grouped before the display limit", %{conn: conn} do
      models = for n <- 1..30, do: "m" <> String.pad_leading("#{n}", 2, "0")
      local("bulk", Enum.join(models, ", "))

      assert {:ok, _} =
               Connections.save_models([declared("bulk", "m30", "frontier", ["tools"])], nil)

      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      view |> form("#model-filter", filter: %{provider: ["bulk"]}) |> render_change()

      # m30 is last by name but leads as the only Frontier model.
      assert hd(groups(view)) == "quality-frontier"
      assert has_element?(view, row("bulk", "m30"))
      assert has_element?(view, "#provider-models-group-quality-none-title", "29 models")
      assert has_element?(view, "#provider-models-count", "Showing 25 of 30")

      view |> element("#provider-models-all") |> render_click()
      assert has_element?(view, "#provider-models-count", "Showing 30 of 30")
    end

    test "switching groups keeps staged edits and Specs opens the chosen connection", %{
      conn: conn
    } do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      second = row("second", "shared")

      view |> form(second <> "-form", model: %{class: "light"}) |> render_change()
      # The row stays in its group, marked changed, until Save.
      assert has_element?(view, "#provider-models-group-quality-frontier " <> second)
      assert has_element?(view, second <> "-staged")

      view |> form("#model-filter", filter: %{group: "capability"}) |> render_change()
      assert has_element?(view, second <> "-staged")
      refute has_element?(view, row("first", "shared") <> "-staged")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")

      view |> element(second <> "-specs") |> render_click()
      assert has_element?(view, "#model-specs-identity", "second /")
      assert has_element?(view, "#model-specs-class input[value=light][checked]")
    end
  end

  describe "Model specs in a dialog" do
    test "both entry points open the same dialog and focus returns to the opener", %{
      conn: conn
    } do
      {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
      shared = row("first", "shared")
      dialog = "dialog#model-specs[phx-hook=EditDialog][data-editor-unguarded=true]"

      view |> element(shared <> "-specs") |> render_click()
      assert has_element?(view, dialog <> "[data-editor-trigger='#{trim(shared)}-specs']")
      assert has_element?(view, "#model-specs-title", "Model specs")
      assert has_element?(view, "#model-specs-identity", "first / shared")
      assert has_element?(view, "#model-specs-close", "Close")

      # An edit in the dialog stages into the page draft and outlives closing it.
      view
      |> form("#model-specs-serving-form", model: %{class: "standard"})
      |> render_change()

      view |> element("#model-specs-close") |> render_click()
      refute has_element?(view, "#model-specs")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert has_element?(view, shared <> "-staged")

      view |> element(shared <> "-menu-specs") |> render_click()

      assert has_element?(
               view,
               dialog <> "[data-editor-trigger='#{trim(shared)}-menu-button']"
             )

      assert has_element?(view, "#model-specs-class input[value=standard][checked]")
    end
  end

  defp groups(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#provider-model-table tbody[data-group]")
    |> LazyHTML.attribute("data-group")
  end

  defp local(id, models) do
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

  defp cloud(id, models) do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => id,
                 "provider" => "anthropic",
                 "dialect" => "anthropic",
                 "engine" => "cloud",
                 "base_url" => "https://api.anthropic.com",
                 "models" => models,
                 "auth" => "env",
                 "credential_env" => "ANTHROPIC_TEST_KEY"
               },
               nil
             )
  end

  defp declared(backend, model, class, capabilities),
    do: %{
      "backend" => backend,
      "model" => model,
      "class" => class,
      "capabilities" => capabilities
    }

  defp row(backend, model),
    do: "#model-" <> Base.url_encode64(Jason.encode!([backend, model]), padding: false)

  defp trim(selector), do: String.trim_leading(selector, "#")
end
