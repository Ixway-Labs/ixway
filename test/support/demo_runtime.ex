defmodule Ixway.DemoRuntime do
  @moduledoc false

  import ExUnit.Callbacks

  alias Ixway.Demo.Safety
  alias Ixway.Operator.SettingsCache
  alias Ixway.Repo

  def setup do
    Ixway.GlobalState.isolate()
    table = SettingsCache.table()
    stored = :ets.tab2list(table)
    :ets.delete_all_objects(table)

    settings =
      Safety.offline_settings() ++
        [
          # This suite shares one transactional connection. Exercise all storage
          # stages serially; the standalone replay qualifies their normal pool.
          {:ixway, Ixway.Observe.Writer, [write_concurrency: 1]},
          {:ixway, :demo_runtime, %{database: Repo.config()[:database], sandbox: true}}
        ]

    previous =
      Enum.map(settings, fn {app, key, _value} ->
        {app, key, Application.fetch_env(app, key)}
      end)

    on_exit(fn ->
      Enum.each(previous, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)

      :ets.delete_all_objects(table)
      :ets.insert(table, stored)
      Ixway.Gateway.Registry.reload()
    end)

    Enum.each(settings, fn {app, key, value} -> Application.put_env(app, key, value) end)
    Ixway.Gateway.Registry.reload()
    :ok
  end
end
