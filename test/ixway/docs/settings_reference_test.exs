defmodule Ixway.Docs.SettingsReferenceTest do
  @moduledoc """
  The generated settings reference: one row per declared setting, the default
  the code declares rather than the one this installation resolved, and the
  section that explains each key.
  """

  # Sets environment variables and application env.
  use ExUnit.Case, async: false

  alias Ixway.Docs
  alias Ixway.Docs.SettingsReference
  alias Ixway.Operator.Settings

  test "one row per declared setting, in key order" do
    assert Enum.map(SettingsReference.rows(), & &1.key) == Settings.keys()
  end

  test "each row names the section that owns its key" do
    for row <- SettingsReference.rows() do
      assert row.section == (Docs.for_key(row.key) || %{id: nil}).id
    end
  end

  test "the default is the code's, never the installation's" do
    previous = Application.get_env(:ixway, Ixway.Observe.Extract)
    System.put_env("IXWAY_ASK_MODEL", "an-installation-model")
    Application.put_env(:ixway, Ixway.Observe.Extract, model: "a-deployment-model")

    on_exit(fn ->
      System.delete_env("IXWAY_ASK_MODEL")

      if previous,
        do: Application.put_env(:ixway, Ixway.Observe.Extract, previous),
        else: Application.delete_env(:ixway, Ixway.Observe.Extract)
    end)

    rows = Map.new(SettingsReference.rows(), &{&1.key, &1})

    assert rows["ask.model"].default == {:value, nil}
    assert rows["ask.model"].env == "IXWAY_ASK_MODEL"
    assert rows["extract.model"].default == {:boot, nil}
    assert rows["ask.max_cost_usd_per_question"].default == {:value, 0.25}
    assert rows["observe.processor_concurrency"].default == {:schedulers, 2}

    refute inspect(rows) =~ "an-installation-model"
    refute inspect(rows) =~ "a-deployment-model"
  end

  test "the technical notes the setting rows hid are folded in" do
    rows = Map.new(SettingsReference.rows(), &{&1.key, &1})

    assert rows["ask.mode"].note =~ "single_query"
    assert rows["metrics.scrape_token_secret"].note =~ "secrets vault"
    refute Map.has_key?(hd(Settings.definitions()), :technical_description)
  end

  # ADR-0252 decision 1: the reference a managed customer reads lists what
  # their host shows, tagged, and nothing their host hides.
  test "a managed installation's reference omits hidden settings and tags shown ones" do
    managed = Map.new(SettingsReference.rows(Docs.catalog(), true), &{&1.key, &1})
    standalone = SettingsReference.rows(Docs.catalog(), false)

    assert length(standalone) == length(Settings.keys())
    refute Map.has_key?(managed, "jobs.default_concurrency")
    refute Map.has_key?(managed, "metrics.otlp_endpoint")
    assert managed["gateway.max_body_bytes"].presentation == :shown
    assert managed["gateway.raw_capture"].presentation == :editable

    for {key, :hidden} <- Ixway.ManagedPolicy.presentations(),
        do: refute(Map.has_key?(managed, key), key)
  end
end
