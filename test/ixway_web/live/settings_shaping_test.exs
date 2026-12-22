defmodule IxwayWeb.SettingsShapingTest do
  @moduledoc """
  The request-shaping panel: the switch and the allowlist write audited
  operator-setting rows under the operator's id, an environment-pinned
  setting renders locked and refuses, and every family shows its two
  numbers — or says honestly that one is absent.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Operator.{SettingChange, Settings}
  alias Ixway.Repo
  alias Ixway.Shape
  alias Ixway.Shape.Quality
  alias Ixway.ShapingSettings

  setup :register_and_log_in_user

  setup do
    ShapingSettings.reset()
    on_exit(fn -> ShapingSettings.reset() end)
    :ok
  end

  defp shaping_changes do
    Repo.all(
      from c in SettingChange,
        where: like(c.setting_key, "shaping.%"),
        order_by: [desc: c.inserted_at]
    )
  end

  describe "an environment variable the setting cannot read" do
    test "renders the page rather than 500ing, and names the variable", %{conn: conn} do
      # `/settings` is the page an operator opens to fix a misconfiguration,
      # and it used to be the second thing the raise took down.
      System.put_env("IXWAY_SHAPING", "2")
      on_exit(fn -> System.delete_env("IXWAY_SHAPING") end)

      {:ok, view, _html} = live(conn, ~p"/configure/optimization")

      assert has_element?(view, "#invalid-settings")
      assert has_element?(view, "#invalid-shaping-enabled", "IXWAY_SHAPING")
      assert has_element?(view, "#invalid-shaping-enabled", "expected a boolean")
      # The layer below applies, so the panel still reads the truth.
      assert has_element?(view, "#shaping-state", "off")
    end

    test "the control is locked, because the variable still holds the key", %{conn: conn} do
      System.put_env("IXWAY_SHAPING", "nope")
      on_exit(fn -> System.delete_env("IXWAY_SHAPING") end)

      {:ok, view, _html} = live(conn, ~p"/configure/optimization")

      assert has_element?(view, "#shaping-locked")
      refute has_element?(view, "#shaping-toggle")
    end

    test "a typo'd allowlist names the family rather than silently reading none",
         %{conn: conn} do
      System.put_env("IXWAY_SHAPING_FAMILIES", "log,no_such_family")
      on_exit(fn -> System.delete_env("IXWAY_SHAPING_FAMILIES") end)

      {:ok, view, _html} = live(conn, ~p"/configure/optimization")

      assert has_element?(view, "#invalid-shaping-families", "no such shaping family")
      assert has_element?(view, "#invalid-shaping-families", "no_such_family")
    end

    test "no banner when every variable reads", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/optimization")

      refute has_element?(view, "#invalid-settings")
    end
  end

  test "renders the switch off by default, every shipped family, and the consent sentence",
       %{conn: conn} do
    use_quality_evidence(%{
      "runs" => [
        %{
          "families" => Enum.map(Shape.available_families(), &to_string(&1.family())),
          "eligible_blocks" => 0,
          "tasks" => 7,
          "manifest" => "manifests/zero-eligibility.json",
          "ran_at" => "2026-08-21T12:00:00Z"
        }
        | for module <- Shape.available_families(), Shape.lossy?(module) do
            %{
              "families" => [to_string(module.family())],
              "cost_per_solved_task_delta_pct" => -10.0,
              "cost_per_solved_task_delta_ci_pct" => [-20.0, 5.0],
              "solved_delta" => 1,
              "tasks" => 40,
              "manifest" => "manifests/#{module.family()}.json",
              "ran_at" => "2026-08-23T01:00:00Z"
            }
          end
      ]
    })

    {:ok, view, _html} = live(conn, ~p"/configure/optimization")

    assert has_element?(view, "#settings-shaping")
    assert has_element?(view, "#shaping-state", "off")
    refute has_element?(view, "#shaping-toggle[checked]")
    assert has_element?(view, "input.toggle#shaping-toggle")
    assert has_element?(view, "#shaping-consent")
    refute has_element?(view, "#shaping-locked")

    for module <- Shape.available_families() do
      name = to_string(module.family())
      assert has_element?(view, "#family-#{name} input[type=checkbox]:not([checked])")

      # A lossy family's toggle is held by its gates: the retrieval channel
      # first, then committed benchmark harness evidence. A lossless family's
      # is free.
      if Shape.lossy?(module) do
        assert has_element?(view, "#family-#{name} input[type=checkbox][disabled]")
        assert has_element?(view, "#family-gate-#{name}", "Retrieve original results")
        # With a measured cost delta for the family, the quality column
        # states the number, never "not measured yet" and never the lossless
        # "no foldable blocks".
        assert has_element?(view, "#quality-#{name}", "cost per solved task")
        refute has_element?(view, "#quality-#{name}", "not measured yet")
      else
        refute has_element?(view, "#family-#{name} input[type=checkbox][disabled]")
        refute has_element?(view, "#family-gate-#{name}")
        # A measured zero-eligibility result for a lossless family reports
        # "no foldable blocks", not "not measured yet" (which would imply it
        # was never measured) and not a cost number (nothing folded).
        assert has_element?(view, "#quality-#{name}", "no foldable blocks in this traffic")
      end
    end

    assert has_element?(view, "#shaping-history", "No changes recorded")
  end

  test "without benchmark harness evidence every family reads as not measured and lossy ones stay locked",
       %{conn: conn} do
    use_quality_evidence(nil)
    assert {:ok, _} = Settings.put("shaping.retrieval", true, nil, "test")

    {:ok, view, _html} = live(conn, ~p"/configure/optimization")

    for module <- Shape.available_families() do
      name = to_string(module.family())
      assert has_element?(view, "#quality-#{name}", "not measured yet")

      if Shape.lossy?(module) do
        assert has_element?(view, "#family-gate-#{name}", "Locked until a benchmark run")
      end
    end
  end

  test "every family says what it compresses and links to its guide section", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/optimization")

    for module <- Shape.available_families() do
      name = to_string(module.family())
      anchor = "method-" <> String.replace(name, "_", "-")

      assert view |> element("#family-desc-#{name}") |> render() =~ ~r/\w{4,}/
      assert Ixway.Docs.section("optimization#" <> anchor), name

      assert has_element?(
               view,
               ~s(#family-#{name} a#family-guide-#{name}[href="/docs/optimization##{anchor}"]),
               "Guide"
             )
    end
  end

  test "turning shaping on writes an audited change under the operator's id and flips the store",
       %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/configure/optimization")

    view |> form("#shaping-toggle-form", setting: %{value: "true"}) |> render_change()
    refute Shape.enabled?()
    save_review(view)

    assert has_element?(view, "#shaping-state", "on")
    assert has_element?(view, "#shaping-toggle[checked]")
    assert {:ok, %{value: true, source: :store}} = Settings.resolve("shaping.enabled")
    assert Shape.enabled?()

    assert [change] = shaping_changes()
    assert change.changed_by_id == user.id
    assert change.source == "settings_live"
    assert change.new_value == %{"value" => true}
    assert has_element?(view, "#change-#{change.id}", "settings_live")

    view |> form("#shaping-toggle-form", setting: %{value: "false"}) |> render_change()
    save_review(view)
    assert has_element?(view, "#shaping-state", "off")
    assert length(shaping_changes()) == 2
    refute Shape.enabled?()
  end

  test "checking a family writes the allowlist; unchecking everything writes an empty one",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/optimization")

    view
    |> form("#shaping-families-form")
    |> render_change(%{"setting" => %{"value" => ["", "json_array"]}})

    assert has_element?(view, "#families-staged", "unsaved")
    save_review(view)

    assert {:ok, %{value: ["json_array"], source: :store}} = Settings.resolve("shaping.families")
    assert Shape.allowed_families() == [Shape.Families.Compaction]
    assert has_element?(view, "#family-json_array input[type=checkbox][checked]")

    # Every box unchecked: only the hidden blank posts.
    view |> form("#shaping-families-form") |> render_change(%{"setting" => %{"value" => [""]}})
    save_review(view)
    assert {:ok, %{value: []}} = Settings.resolve("shaping.families")
    assert has_element?(view, "#family-json_array input[type=checkbox]:not([checked])")
  end

  test "an unknown family name is refused at the point of change" do
    assert Settings.put("shaping.families", ["no_such_family"], nil, "test") ==
             {:error, :invalid_value}

    assert {:ok, %{value: ["search", "json_array"]}} =
             Settings.put("shaping.families", ["search", "json_array"], nil, "test")

    assert Shape.allowed_families() == [Shape.Families.Search, Shape.Families.Compaction]
  end

  test "an environment-pinned switch renders locked, with no toggle, and a change is refused",
       %{conn: conn} do
    ShapingSettings.enable()

    {:ok, view, _html} = live(conn, ~p"/configure/optimization")

    assert has_element?(view, "#shaping-state", "on")
    assert has_element?(view, "#shaping-locked")
    refute has_element?(view, "#shaping-toggle")

    assert Settings.put("shaping.enabled", false, nil, "test") == {:error, :environment_locked}
    assert shaping_changes() == []
  end

  test "the projected column fills in from the estimator and says so when the family had no traffic",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/optimization")

    # The async read finishes against an empty ledger: every family reports
    # no recorded traffic rather than 0%.
    assert render_async(view) =~ "no recorded traffic in this family"
    assert has_element?(view, "#projection-json_array", "no recorded traffic")
  end

  test "a committed benchmark harness manifest puts the measured figure beside the family" do
    path =
      Path.join(System.tmp_dir!(), "shaping_quality_#{System.unique_integer([:positive])}.json")

    File.write!(
      path,
      Jason.encode!(%{
        "runs" => [
          %{
            "families" => ["json_array"],
            "cost_per_solved_task_delta_pct" => -0.8,
            "solved_delta" => 0,
            "tasks" => 120,
            "manifest" => "ixbench/manifests/run-1.json",
            "ran_at" => "2026-08-21T10:00:00Z"
          },
          %{
            "families" => ["json_array", "log"],
            "cost_per_solved_task_delta_pct" => 1.5,
            "tasks" => 60,
            "manifest" => "ixbench/manifests/run-0.json",
            "ran_at" => "2026-08-20T10:00:00Z"
          }
        ]
      })
    )

    on_exit(fn -> File.rm(path) end)

    # Newest run containing the family wins; a family no run covered is absent.
    assert %{cost_per_solved_task_delta_pct: -0.8, tasks: 120} =
             Quality.for_family(:json_array, path)

    assert %{cost_per_solved_task_delta_pct: 1.5} = Quality.for_family("log", path)
    assert Quality.for_family(:diff, path) == nil
    assert Quality.for_family(:json_array, path <> ".missing") == nil
  end

  # Points `Ixway.Shape.Quality` at a temporary evidence file, or at none.
  defp use_quality_evidence(evidence) do
    path =
      Path.join(System.tmp_dir!(), "shaping_quality_#{System.unique_integer([:positive])}.json")

    if evidence, do: File.write!(path, Jason.encode!(evidence))
    previous = Application.get_env(:ixway, Quality)
    Application.put_env(:ixway, Quality, path: path)

    on_exit(fn ->
      File.rm(path)

      if previous,
        do: Application.put_env(:ixway, Quality, previous),
        else: Application.delete_env(:ixway, Quality)
    end)
  end
end
