defmodule Ixway.Operator.SettingsLossyGateTest do
  @moduledoc """
  A lossy family cannot be enabled without the retrieval channel — on either
  layer. The store refuses the write; an environment value naming one
  resolves `:invalid` and loses to the layer below, never raising.
  """

  use Ixway.DataCase, async: false

  alias Ixway.LossyTestFamily
  alias Ixway.Operator.Settings
  alias Ixway.Shape.Quality
  alias Ixway.ShapingSettings

  setup do
    original = Application.get_env(:ixway, Ixway.Shape)
    Application.put_env(:ixway, Ixway.Shape, families: [LossyTestFamily])
    ShapingSettings.reset()
    System.delete_env("IXWAY_SHAPING_RETRIEVAL")

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Shape, original)
      ShapingSettings.reset()
      System.delete_env("IXWAY_SHAPING_RETRIEVAL")
    end)

    :ok
  end

  test "shaping.retrieval is a boolean setting, off by default, on the environment layer too" do
    assert {:ok, %{value: false, source: :default}} = Settings.resolve("shaping.retrieval")
    System.put_env("IXWAY_SHAPING_RETRIEVAL", "yes")
    assert {:ok, %{value: true, source: :environment}} = Settings.resolve("shaping.retrieval")
  end

  test "the store refuses a lossy family while retrieval is off, and an unproven one even when on" do
    assert Settings.put("shaping.families", ["test_lossy"]) == {:error, :invalid_value}
    assert {:ok, %{value: ["json_array"]}} = Settings.put("shaping.families", ["json_array"])

    # With the channel on, the store still wants the committed benchmark harness
    # evidence (`Quality.cleared?/1`) — no run covers the test family, so
    # the write is refused. The environment layer below is the override.
    assert {:ok, _} = Settings.put("shaping.retrieval", true)
    assert Settings.put("shaping.families", ["test_lossy"]) == {:error, :invalid_value}
    refute Quality.cleared?(:test_lossy)
  end

  test "an environment allowlist naming a lossy family resolves :invalid while retrieval is off" do
    System.put_env("IXWAY_SHAPING_FAMILIES", "test_lossy")

    assert {:ok, %{value: [], source: :default, invalid: invalid}} =
             Settings.resolve("shaping.families")

    assert invalid.env == "IXWAY_SHAPING_FAMILIES"
    assert invalid.reason =~ "retrieval"
    assert invalid.reason =~ "test_lossy"

    System.put_env("IXWAY_SHAPING_RETRIEVAL", "true")

    assert {:ok, %{value: ["test_lossy"], source: :environment}} =
             Settings.resolve("shaping.families")
  end
end
