defmodule Ixway.Operator.QueueCeilingsTest do
  use ExUnit.Case, async: false
  alias Ixway.Operator.{ConfiguredOban, Setting, SettingsCache}

  setup do
    previous = Application.get_env(:ixway, ConfiguredOban)
    original = :ets.lookup(SettingsCache.table(), "jobs.default_concurrency")
    SettingsCache.put(%Setting{key: "jobs.default_concurrency", value: %{"value" => 8}})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, ConfiguredOban, previous),
        else: Application.delete_env(:ixway, ConfiguredOban)

      :ets.delete(SettingsCache.table(), "jobs.default_concurrency")
      Enum.each(original, &:ets.insert(SettingsCache.table(), &1))
    end)

    :ok
  end

  test "shared settings cannot exceed a local ceiling and decreases remain effective" do
    Application.put_env(:ixway, ConfiguredOban,
      queue_ceilings: [default: 2, efficiency: 1, absent: 1]
    )

    assert ConfiguredOban.queues(default: [limit: 1, paused: true, cooldown: 50], efficiency: 4) ==
             [default: [limit: 2, paused: true, cooldown: 50], efficiency: 1]

    assert ConfiguredOban.limit(:default, 8) == 2
    assert ConfiguredOban.limit(:default, 1) == 1
    assert ConfiguredOban.queues(false) == false
    refute Keyword.has_key?(ConfiguredOban.queues(default: 1), :absent)
  end

  test "an absent ceiling preserves current behavior and invalid ceilings fail explicitly" do
    Application.put_env(:ixway, ConfiguredOban, [])
    assert ConfiguredOban.queues(default: 1) == [default: 8]

    for invalid <- [
          [default: 0],
          [default: -1],
          [default: 1.5],
          [default: 1, default: 2],
          %{"default" => 1},
          nil
        ] do
      Application.put_env(:ixway, ConfiguredOban, queue_ceilings: invalid)
      assert_raise ArgumentError, fn -> ConfiguredOban.queues(default: 1) end
      assert_raise ArgumentError, fn -> ConfiguredOban.queues(false) end
    end
  end
end
