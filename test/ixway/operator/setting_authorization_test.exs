defmodule Ixway.Operator.SettingAuthorizationTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Commands
  alias Ixway.Operator.{Setting, SettingChange, Settings, SettingsCache}
  alias Ixway.Query.ReadPolicy
  alias Ixway.Repo

  setup do
    key = "query.row_cap"
    cached = :ets.lookup(SettingsCache.table(), key)
    :ets.delete(SettingsCache.table(), key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    %{key: key}
  end

  test "checked edit and reset responses describe accepted values before publication", %{key: key} do
    caller = user_fixture() |> Scope.for_user()
    default = Settings.value!(key)
    revision = Settings.revision(key)

    edited =
      checked(caller, fn ->
        assert {:ok, response} = Settings.put_checked(caller, key, 123, revision)
        assert response == %{key: key, value: 123, source: :store, revision: revision + 1}
        assert Settings.value!(key) == default
        assert :ets.lookup(SettingsCache.table(), key) == []
        response
      end)

    assert edited.value == 123
    assert Settings.value!(key) == 123
    assert Settings.revision(key) == revision + 1

    reset =
      checked(caller, fn ->
        assert {:ok, response} = Settings.reset_checked(caller, key, revision + 1)
        assert response == %{key: key, value: default, source: :default, revision: revision + 2}
        assert Settings.value!(key) == 123
        assert :ets.lookup(SettingsCache.table(), key) == [{key, %{"value" => 123}}]
        response
      end)

    assert reset.value == default
    assert Settings.value!(key) == default
    assert Settings.revision(key) == revision + 2
    refute Repo.get(Setting, key)
    assert :ets.lookup(SettingsCache.table(), key) == []
  end

  test "rolled-back checked edits and resets never publish proposed settings", %{key: key} do
    caller = user_fixture() |> Scope.for_user()
    default = Settings.value!(key)
    revision = Settings.revision(key)
    assert {:ok, _} = Settings.put_checked(caller, key, 123, revision)
    count = Repo.aggregate(SettingChange, :count)
    Phoenix.PubSub.subscribe(Ixway.PubSub, Settings.topic())

    assert :refused =
             checked(caller, fn ->
               assert {:ok, %{value: 456}} = Settings.put_checked(caller, key, 456, revision + 1)
               assert Settings.value!(key) == 123
               Repo.rollback(:forced_edit_failure)
             end)

    assert Settings.value!(key) == 123
    assert Repo.get!(Setting, key).value == %{"value" => 123}
    assert Settings.revision(key) == revision + 1
    assert Repo.aggregate(SettingChange, :count) == count
    refute_received {Settings, _, {:updated, ^key}}

    assert :refused =
             checked(caller, fn ->
               assert {:ok, %{value: ^default, source: :default}} =
                        Settings.reset_checked(caller, key, revision + 1)

               assert Settings.value!(key) == 123
               Repo.rollback(:forced_reset_failure)
             end)

    assert Settings.value!(key) == 123
    assert Repo.get!(Setting, key).value == %{"value" => 123}
    assert Settings.revision(key) == revision + 1
    assert Repo.aggregate(SettingChange, :count) == count
    refute_received {Settings, _, {:reset, ^key}}
  end

  test "checked edits require current MFA and retain reset revisions" do
    user = user_fixture()
    scope = Scope.for_user(user)
    key = "query.row_cap"
    expected = Settings.revision(key)
    assert {:ok, _} = Settings.put_checked(scope, key, 123, expected)
    assert Settings.revision(key) == expected + 1
    count = Repo.aggregate(SettingChange, :count)
    assert {:error, :stale_revision} = Settings.put_checked(scope, key, 456, expected)
    assert Repo.aggregate(SettingChange, :count) == count
    assert Settings.value!(key) == 123
    assert {:ok, _} = Settings.reset_checked(scope, key, expected + 1)
    assert Settings.revision(key) == expected + 2
    assert {:error, :stale_revision} = Settings.put_checked(scope, key, 789, expected + 1)

    assert {:error, :forbidden} =
             Settings.put_checked(Scope.for_user(%{id: user.id}), key, 1, expected + 2)

    suspended = Repo.update!(Ecto.Changeset.change(user, status: "suspended"))
    assert {:error, :forbidden} = Settings.put_checked(scope, key, 1, expected + 2)
    assert Scope.for_user(suspended) == nil
  end

  for {older, newer} <- [{:put, :put}, {:reset, :put}, {:put, :reset}] do
    @older older
    @newer newer
    test "delayed #{@older} publication reloads the newer committed #{@newer}", %{key: key} do
      caller = user_fixture() |> Scope.for_user()
      default = Settings.value!(key)
      revision = Settings.revision(key)

      assert :done ==
               checked(caller, fn ->
                 Commands.after_commit(fn ->
                   assert {:ok, _} = edit(@newer, caller, key, 456, revision + 1)
                 end)

                 assert {:ok, _} = edit(@older, caller, key, 123, revision)
                 :done
               end)

      expected = if @newer == :reset, do: default, else: 456
      assert Settings.value!(key) == expected
      assert Settings.current_values([key])[key] == expected
      assert Settings.revision(key) == revision + 2
    end
  end

  test "reconciliation recovers missed updates and resets without restoring stale values", %{
    key: key
  } do
    cached = :ets.tab2list(SettingsCache.table())

    on_exit(fn ->
      :ets.delete_all_objects(SettingsCache.table())
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    assert {:ok, _} = Settings.put(key, 123)
    assert {:ok, unpublished} = Settings.persist(key, 456, nil, "missed-notification")
    assert Settings.value!(key) == 123
    assert Settings.current_values([key])[key] == 456
    assert :ok = SettingsCache.reconcile()
    assert Settings.value!(key) == 456

    Repo.delete!(unpublished)
    assert Settings.value!(key) == 456
    assert :ok = SettingsCache.reconcile()
    refute Repo.get(Setting, key)
    assert :ets.lookup(SettingsCache.table(), key) == []
    # A replayed old update is also an authoritative reload.
    assert :ok = Settings.publish(unpublished)
    assert :ets.lookup(SettingsCache.table(), key) == []
  end

  test "authoritative reads preserve valid and invalid environment precedence", %{key: key} do
    assert {:ok, _} = Settings.persist(key, 123, nil, "authoritative-read")
    assert Settings.current_values([key])[key] == 123
    previous = System.get_env("IXWAY_QUERY_ROW_CAP")

    on_exit(fn ->
      if previous,
        do: System.put_env("IXWAY_QUERY_ROW_CAP", previous),
        else: System.delete_env("IXWAY_QUERY_ROW_CAP")
    end)

    System.put_env("IXWAY_QUERY_ROW_CAP", "456")
    assert Settings.current_values([key])[key] == 456
    System.put_env("IXWAY_QUERY_ROW_CAP", "invalid")
    assert Settings.current_values([key])[key] == 123
  end

  test "only privacy settings publish on the read policy topic" do
    Phoenix.PubSub.subscribe(Ixway.PubSub, ReadPolicy.topic())
    assert :ok = SettingsCache.broadcast("pricing.tariffs")
    refute_received {SettingsCache, _, {:changed, "pricing.tariffs"}}

    for key <- ReadPolicy.keys() do
      assert :ok = SettingsCache.broadcast(key)
      assert_received {SettingsCache, _, {:changed, ^key}}
    end

    Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())
    assert :ok = SettingsCache.broadcast("pricing.tariffs")
    assert_received {SettingsCache, _, {:changed, "pricing.tariffs"}}
  end

  defp edit(:put, caller, key, value, revision),
    do: Settings.put_checked(caller, key, value, revision)

  defp edit(:reset, caller, key, _value, revision),
    do: Settings.reset_checked(caller, key, revision)

  defp checked(caller, callback),
    do: Commands.run(caller, &Access.allowed?(&1, :operator_manage), callback, fn -> :refused end)
end
