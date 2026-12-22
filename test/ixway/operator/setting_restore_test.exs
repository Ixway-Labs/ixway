defmodule Ixway.Operator.SettingRestoreTest do
  @moduledoc """
  `Ixway.Operator.SettingRestore.restore_checked/6`: the one write behind the
  page Restore and a plan's `change.restore`. It restores either side of a
  recorded setting change as the ordinary checked save, with its authority,
  assurance and revision fence, recording the caller's source.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Commands
  alias Ixway.Operator.{Setting, SettingChange, SettingRestore, Settings, SettingsCache}

  @key "query.row_cap"

  setup do
    cached = :ets.lookup(SettingsCache.table(), @key)
    :ets.delete(SettingsCache.table(), @key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), @key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    owner = user_fixture(%{role: "owner"})
    {:ok, _} = Settings.put(@key, 111, owner.id, "test")
    {:ok, _} = Settings.put(@key, 222, owner.id, "test")
    %{owner: owner, scope: Scope.for_user(owner), change: change_to(222)}
  end

  test "before restores the value a change replaced, after the value it set", ctx do
    assert {:ok, _} = restore(ctx.scope, ctx.change.id, :before)
    assert Settings.value!(@key) == 111

    assert {:ok, _} = restore(ctx.scope, ctx.change.id, :after)
    assert Settings.value!(@key) == 222

    restored = Enum.filter(changes(), &(&1.source == "settings_restore"))
    assert length(restored) == 2
    assert Enum.all?(restored, &(&1.changed_by_id == ctx.owner.id))
  end

  test "a change that replaced nothing restores the default", ctx do
    first = change_to(111)
    assert first.old_value == nil

    assert {:ok, _} = restore(ctx.scope, first.id, :before)
    refute Repo.get(Setting, @key)
    assert {:value, Settings.value!(@key)} == Settings.declared_default(@key)
  end

  test "is fenced on the setting's revision", ctx do
    stale = Settings.revision(@key) - 1

    assert checked(ctx.scope, fn ->
             SettingRestore.restore_checked(
               ctx.scope,
               ctx.change.id,
               :before,
               stale,
               "settings_restore"
             )
           end) == {:error, :stale_revision}

    assert Settings.value!(@key) == 222
  end

  test "needs the setting's authority with fresh assurance", ctx do
    unassured = %{ctx.scope | auth_session_id: nil}
    assert {:error, _} = restore(unassured, ctx.change.id, :before)

    member = Scope.for_user(user_fixture(%{role: "member"}))
    assert {:error, _} = restore(member, ctx.change.id, :before)

    assert Settings.value!(@key) == 222
    refute Enum.any?(changes(), &(&1.source == "settings_restore"))
  end

  test "with key:, a change of another setting restores nothing", ctx do
    assert checked(ctx.scope, fn ->
             SettingRestore.restore_checked(
               ctx.scope,
               ctx.change.id,
               :before,
               Settings.revision("tail.max_events"),
               "settings_restore",
               key: "tail.max_events"
             )
           end) == {:error, :unknown_change}

    assert restore(ctx.scope, Ecto.UUID.generate(), :before) == {:error, :unknown_change}
    assert restore(ctx.scope, "not-an-id", :before) == {:error, :unknown_change}
    assert Settings.value!(@key) == 222
  end

  defp restore(scope, id, side) do
    checked(scope, fn ->
      SettingRestore.restore_checked(scope, id, side, Settings.revision(@key), "settings_restore")
    end)
  end

  defp checked(scope, fun), do: Commands.run(scope, fn _ -> true end, fun, fn -> :refused end)

  defp changes, do: Repo.all(from c in SettingChange, where: c.setting_key == ^@key)

  defp change_to(value),
    do: Enum.find(changes(), &(&1.new_value == %{"value" => value}))
end
