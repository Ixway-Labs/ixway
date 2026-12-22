defmodule IxwayWeb.SettingsAuxiliaryExtractionTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Operator.{Settings, SettingsCache}

  setup :register_and_log_in_user

  setup do
    keys = ["extract.include_utility", "extract.include_compaction"]
    env = "IXWAY_EXTRACT_INCLUDE_UTILITY"
    previous = System.get_env(env)
    System.delete_env(env)

    on_exit(fn ->
      Enum.each(keys, &SettingsCache.delete/1)
      if previous, do: System.put_env(env, previous), else: System.delete_env(env)
    end)

    :ok
  end

  test "Insights exposes independent primary controls that persist through remount", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")

    for class <- ["utility", "compaction"] do
      key = "extract.include_#{class}"
      assert has_element?(view, "#setting-extract-include_#{class}")
      refute has_element?(view, "#value-extract-include_#{class}[checked]")
      assert has_element?(view, "input[type=checkbox].toggle#value-extract-include_#{class}")
      assert has_element?(view, "#help-extract-include_#{class}", "Session summaries require")

      assert has_element?(
               view,
               "#help-extract-include_#{class}",
               "internal traffic stays excluded"
             )

      view
      |> form("#setting-extract-include_#{class}", setting: %{value: "true"})
      |> render_submit()

      save_review(view)

      assert Settings.value!(key)
      assert HTTP.config(String.to_existing_atom("include_#{class}"))
      assert Eligibility.auxiliary_enabled?(class)
    end

    {:ok, remounted, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
    assert has_element?(remounted, "#value-extract-include_utility[checked]")

    assert has_element?(remounted, "#value-extract-include_compaction[checked]")

    # On by default (ADR-0279); the auxiliary switches do not move it.
    assert Settings.value!("extract.session_tier")
    assert Eligibility.self_traffic_classes() -- Eligibility.excluded_classes() == []
  end

  test "environment precedence and malformed input are total and visible", %{conn: conn} do
    Settings.put("extract.include_utility", true)
    System.put_env("IXWAY_EXTRACT_INCLUDE_UTILITY", "false")

    assert {:ok, %{source: :environment, value: false}} =
             Settings.resolve("extract.include_utility")

    refute Eligibility.auxiliary_enabled?("utility")
    {:ok, view, _html} = live(conn, ~p"/configure/intelligence?tab=labeling")
    assert has_element?(view, "#value-extract-include_utility[disabled]")
    System.put_env("IXWAY_EXTRACT_INCLUDE_UTILITY", "perhaps")

    assert {:ok, %{source: :store, value: true, invalid: _}} =
             Settings.resolve("extract.include_utility")

    assert Eligibility.auxiliary_enabled?("utility")
    assert {:error, _} = Settings.cast("extract.include_utility", "perhaps")
  end
end
