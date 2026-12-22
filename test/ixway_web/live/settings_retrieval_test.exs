defmodule IxwayWeb.SettingsRetrievalTest do
  @moduledoc """
  The retrieval-channel switch on the shaping panel: it writes an audited
  operator-setting row, states its consequence beside the control, and
  renders locked when the environment holds it.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Operator.SettingChange
  alias Ixway.Repo
  alias Ixway.Shape
  alias Ixway.ShapingSettings

  setup :register_and_log_in_user

  setup do
    ShapingSettings.reset()
    on_exit(fn -> ShapingSettings.reset() end)
    :ok
  end

  test "the switch is off by default, states its consequence, and toggles through an audited write",
       %{
         conn: conn,
         user: user
       } do
    {:ok, view, _html} = live(conn, ~p"/configure/optimization")

    assert has_element?(view, "#retrieval-state", "off")
    assert has_element?(view, "#retrieval-consent", "held in this node's memory")
    assert has_element?(view, "#retrieval-toggle")

    view |> form("#retrieval-toggle-form", setting: %{value: "true"}) |> render_change()
    assert has_element?(view, "#retrieval-state", "off")
    save_review(view)
    assert has_element?(view, "#retrieval-state", "on")

    # Retrieval clears the first gate. The release ships no benchmark harness evidence,
    # so every lossy family now waits on the second gate instead of the first.
    for module <- Enum.filter(Shape.available_families(), &Shape.lossy?/1) do
      name = to_string(module.family())
      assert has_element?(view, "#family-#{name} input[type=checkbox][disabled]")
      assert has_element?(view, "#family-gate-#{name}", "Locked until a benchmark run")
    end

    change = Repo.one!(from c in SettingChange, where: c.setting_key == "shaping.retrieval")
    assert change.new_value == %{"value" => true}
    assert change.changed_by_id == user.id
    assert change.source == "settings_live"
    assert has_element?(view, "#shaping-history", "shaping.retrieval")
  end

  test "an environment-pinned switch renders locked with no toggle", %{conn: conn} do
    System.put_env("IXWAY_SHAPING_RETRIEVAL", "true")
    on_exit(fn -> System.delete_env("IXWAY_SHAPING_RETRIEVAL") end)

    {:ok, view, _html} = live(conn, ~p"/configure/optimization")
    assert has_element?(view, "#retrieval-state", "on")
    assert has_element?(view, "#retrieval-locked")
    refute has_element?(view, "#retrieval-toggle")
  end
end
