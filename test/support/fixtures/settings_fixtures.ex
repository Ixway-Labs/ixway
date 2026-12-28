defmodule Ixway.SettingsFixtures do
  @moduledoc false
  import Ecto.Query
  import ExUnit.Callbacks, only: [on_exit: 1]
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, Setting, SettingChange, SettingRevision, SettingsCache}
  alias Ixway.Repo

  def local_provider! do
    cached = :ets.lookup(SettingsCache.table(), "gateway.topology")

    on_exit(fn ->
      SettingsCache.delete("gateway.topology")
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
      Registry.reload()
    end)

    {:ok, _} =
      Connections.add_provider(
        %{
          "id" => "fixture-local",
          "engine" => "local",
          "dialect" => "openai_chat",
          "base_url" => "http://127.0.0.1:1",
          "models" => "fixture-model",
          "auth" => "none"
        },
        nil
      )

    :ok
  end

  # QueryCase commits primary writes so QueryRepo sees them. Restore both
  # durable settings and their node-local projection after these security tests.
  def preserve_settings(keys) do
    source = "privacy-regression-#{Ecto.UUID.generate()}"

    original =
      Map.new(keys, fn key ->
        {key,
         {Repo.get(Setting, key), Repo.get(SettingRevision, key),
          :ets.lookup(SettingsCache.table(), key)}}
      end)

    on_exit(fn -> restore_settings(keys, source, original) end)

    source
  end

  @doc """
  Restores only the node's settings cache, for tests whose writes roll back.
  Returns a change source. `preserve_settings/1` would delete committed rows
  from outside the test's open transaction and could wait on its locks.
  """
  def preserve_cached_settings(keys) do
    table = SettingsCache.table()
    cached = Map.new(keys, &{&1, :ets.lookup(table, &1)})

    on_exit(fn ->
      for {key, rows} <- cached do
        :ets.delete(table, key)
        Enum.each(rows, &:ets.insert(table, &1))
      end
    end)

    "settings-fixture-#{Ecto.UUID.generate()}"
  end

  defp restore_settings(keys, source, original) do
    :ok = Sandbox.checkout(Repo, sandbox: false)

    Repo.delete_all(
      from c in SettingChange, where: c.setting_key in ^keys and c.source == ^source
    )

    Repo.delete_all(from s in Setting, where: s.key in ^keys)
    Repo.delete_all(from s in SettingRevision, where: s.key in ^keys)
    Enum.each(original, &restore_setting/1)
    Sandbox.checkin(Repo)
  end

  defp restore_setting({key, {setting, revision, cached}}) do
    if setting, do: Repo.insert!(setting)
    if revision, do: Repo.insert!(revision)
    :ets.delete(SettingsCache.table(), key)
    Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
  end
end
