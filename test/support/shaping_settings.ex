defmodule Ixway.ShapingSettings do
  @moduledoc """
  Test control of shaping settings without writing the operator
  store: the environment is the top layer of `Ixway.Operator.Settings`, so
  `enable/0` and `disable/0` set it and `reset/0` clears it along with any
  store-layer ETS entry a sandboxed `Settings.put/4` left behind.

  Process-global, like the environment it sets — for `async: false` modules.
  """

  alias Ixway.Operator.SettingsCache
  alias Ixway.Shape.Sessions

  @keys ~w(shaping.enabled shaping.families shaping.retrieval)
  @env ~w(IXWAY_SHAPING IXWAY_SHAPING_FAMILIES IXWAY_SHAPING_RETRIEVAL)
  @deadline "IXWAY_SHAPING_DEADLINE_MS"

  @doc "The switch on, for sessions that start from now."
  @spec enable() :: :ok
  def enable, do: System.put_env("IXWAY_SHAPING", "true")

  @doc "The switch off — the kill switch."
  @spec disable() :: :ok
  def disable, do: System.put_env("IXWAY_SHAPING", "false")

  @doc """
  Gives the benchmark fixture's five cold folds time to finish in output tests.

  The default 20 ms deadline includes descheduling and coverage instrumentation.
  Leave it in place for block ceilings, timeout tests and the actual benchmark.
  """
  @spec with_fold_deadline(callback :: (-> result)) :: result when result: var
  def with_fold_deadline(callback) do
    original = System.get_env(@deadline)
    System.put_env(@deadline, "2000")

    try do
      callback.()
    after
      if original, do: System.put_env(@deadline, original), else: System.delete_env(@deadline)
    end
  end

  @doc "Back to the defaults: no environment, no store entry, no remembered session."
  @spec reset() :: :ok
  def reset do
    Enum.each(@env, &System.delete_env/1)

    case :ets.whereis(SettingsCache.table()) do
      :undefined -> :ok
      _table -> Enum.each(@keys, &:ets.delete(SettingsCache.table(), &1))
    end

    Sessions.reset()
  end
end
