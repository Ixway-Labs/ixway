defmodule IxwayWeb.OptimizationCachesTest do
  # Gateway › Optimization's two caches: each switch's review line says what
  # changes after save, and the response cache carries one name across its
  # tab, its setting and its guide section.
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Operator.{SettingPresentation, Settings, SettingsCache}

  @keys ~w(prompt_cache.enabled prompt_cache.anthropic_mode prompt_cache.openai_key_enabled
           prompt_cache.openai_explicit_enabled semantic_cache.enabled)

  setup :register_and_log_in_owner

  setup do
    on_exit(fn -> Enum.each(@keys, &SettingsCache.delete/1) end)
  end

  test "every cache switch says what changes, on and off" do
    for key <- ~w(prompt_cache.enabled prompt_cache.openai_key_enabled
                  prompt_cache.openai_explicit_enabled semantic_cache.enabled),
        value <- [true, false] do
      assert is_binary(SettingPresentation.consequence(key, value)), "#{key} #{value}"
    end

    assert SettingPresentation.consequence("prompt_cache.enabled", true) =~ "start from now"
    assert SettingPresentation.consequence("prompt_cache.enabled", false) =~ "every session"

    assert SettingPresentation.consequence("prompt_cache.openai_explicit_enabled", true) =~
             "stop reading"

    assert SettingPresentation.consequence("semantic_cache.enabled", true) =~
             "without calling the provider"

    assert SettingPresentation.consequence("prompt_cache.anthropic_mode", "automatic") =~
             "evidence"
  end

  test "the review dialog states the prompt cache consequence", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/optimization?tab=prompt_cache")

    view
    |> form("#setting-prompt_cache-enabled", setting: %{value: "true"})
    |> render_change()

    view |> element("#review-bar-review") |> render_click()

    assert has_element?(
             view,
             "[data-consequence='prompt_cache.enabled']",
             "Sessions that start from now"
           )
  end

  test "Caching combines both sets of controls and keeps their guide and review", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/optimization?tab=semantic_cache")

    name = SettingPresentation.fetch!("semantic_cache.enabled").label
    assert name == Ixway.Docs.section("optimization#semantic-cache").title
    assert has_element?(view, "#settings-tab-caching[aria-current=page]", "Caching")
    assert has_element?(view, "#setting-prompt_cache-enabled")
    assert has_element?(view, "#setting-semantic_cache-enabled", name)

    view
    |> form("#setting-semantic_cache-enabled", setting: %{value: "true"})
    |> render_change()

    view |> element("#review-bar-review") |> render_click()

    assert has_element?(
             view,
             "[data-consequence='semantic_cache.enabled']",
             "without calling the provider"
           )
  end

  test "switching panels keeps the caching draft on its own tab", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/optimization")
    assert has_element?(view, "#optimization-panel-shaping:not([hidden]) #shaping-toggle")

    assert has_element?(
             view,
             "#optimization-panel-caching[hidden] #setting-semantic_cache-enabled"
           )

    view |> element("#settings-tab-caching") |> render_click()
    assert_patch(view, ~p"/configure/optimization?tab=caching")
    view |> form("#setting-semantic_cache-enabled", setting: %{value: "true"}) |> render_change()

    view |> element("#settings-tab-shaping") |> render_click()
    assert_patch(view, ~p"/configure/optimization")
    refute has_element?(view, "#review-bar")
    assert has_element?(view, "#settings-tab-caching-staged", "1 unsaved")

    view |> element("#settings-tab-caching") |> render_click()
    assert has_element?(view, "#optimization-panel-caching:not([hidden])")
    assert has_element?(view, "#optimization-panel-shaping[hidden]")
    assert has_element?(view, "#review-bar-review")
  end

  test "an enabled response cache reads as on, needing no evidence or embedder", %{conn: conn} do
    {:ok, _} = Settings.put("semantic_cache.enabled", true, nil, "test")
    {:ok, view, _} = live(conn, ~p"/configure/optimization?tab=caching")

    assert has_element?(view, "#settings-readiness-semantic_cache.is-on", "Enabled")
    refute has_element?(view, "#settings-readiness-semantic_cache", "embedder")
    refute has_element?(view, "#settings-readiness-semantic_cache", "evidence")
  end

  test "a prompt cache awaiting evidence reads as the guide quotes it", %{conn: conn} do
    {:ok, _} = Settings.put("prompt_cache.enabled", true, nil, "test")
    {:ok, view, _} = live(conn, ~p"/configure/optimization?tab=caching")

    status =
      view
      |> element("#settings-readiness-prompt_cache")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()

    assert status == "Requested · awaiting accepted evidence"
    assert Ixway.Docs.section("optimization#prompt-cache-evidence").text =~ ~s("#{status}")
  end
end
