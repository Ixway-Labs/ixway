defmodule Ixway.Operator.SettingsCacheTest do
  use Ixway.DataCase, async: false

  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    cached = :ets.tab2list(SettingsCache.table())
    :ok = SettingsCache.warm()

    on_exit(fn ->
      :ets.delete_all_objects(SettingsCache.table())
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    :ok
  end

  test "an unchanged sweep uses one snapshot query without edit locks or publications" do
    assert {:ok, _} = Settings.put("query.row_cap", 123)
    Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:ixway, :repo, :query], &__MODULE__.record_query/4, {
        self(),
        handler
      })

    on_exit(fn -> :telemetry.detach(handler) end)
    assert :ok = SettingsCache.reconcile()
    assert [query] = queries(handler)
    assert query =~ ~s(FROM "operator_settings")
    refute query =~ "pg_advisory"
    refute_received {SettingsCache, _, {:changed, _}}
    assert Settings.value!("query.row_cap") == 123
  end

  for {snapshot, later} <- [{:put, :put}, {:reset, :put}, {:put, :reset}] do
    @snapshot snapshot
    @later later
    test "a sweep's earlier #{@snapshot} snapshot cannot replace a later published #{@later}" do
      key = "query.row_cap"
      assert {:ok, _} = Settings.reset(key)
      default = Settings.value!(key)
      edit(@snapshot, key, 123)
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(handler, [:ixway, :repo, :query], &__MODULE__.pause_snapshot/4, {
          self(),
          handler
        })

      on_exit(fn -> :telemetry.detach(handler) end)

      sweep =
        Task.async(fn ->
          Process.put(handler, :pending)
          SettingsCache.reconcile()
        end)

      assert_receive {:snapshot_read, ^handler, pid}
      edit(@later, key, 456)
      expected = if @later == :reset, do: default, else: 456
      assert Settings.value!(key) == expected
      send(pid, {:resume_snapshot, handler})
      assert :ok = Task.await(sweep)
      assert Settings.value!(key) == expected
      assert Settings.current_values([key])[key] == expected
    end
  end

  @doc false
  def record_query(_event, _measurements, metadata, {owner, handler}) do
    if self() == owner, do: send(owner, {:query, handler, metadata.query})
  end

  @doc false
  def pause_snapshot(_event, _measurements, metadata, {owner, handler}) do
    if metadata.source == "operator_settings" and Process.get(handler) == :pending do
      Process.delete(handler)
      send(owner, {:snapshot_read, handler, self()})

      receive do
        {:resume_snapshot, ^handler} -> :ok
      after
        5_000 -> raise "setting snapshot was not resumed"
      end
    end
  end

  defp queries(handler, acc \\ []) do
    receive do
      {:query, ^handler, query} -> queries(handler, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp edit(:put, key, value), do: assert({:ok, _} = Settings.put(key, value))
  defp edit(:reset, key, _value), do: assert({:ok, _} = Settings.reset(key))
end
