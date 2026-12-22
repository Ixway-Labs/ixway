defmodule Ixway.Query.ScopeVerifyTest do
  @moduledoc """
  `Scope.verify/2` returns the scope it compared against, so a periodic
  authority check holds exactly what it validated and not a second derivation
  that a concurrent change could have moved.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.UserToken
  alias Ixway.Efficiency
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Query.Scope

  @key "query.prose_visible"

  setup do
    cached = :ets.lookup(SettingsCache.table(), @key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), @key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    assert {:ok, _} = Settings.put(@key, true)
    owner = user_fixture(%{role: "owner"})
    %{owner: owner, held: Scope.for_user(owner)}
  end

  test "one scope derivation reloads the account once for all authority predicates", ctx do
    {derived, reads} = account_reads(fn -> Scope.for_caller(ctx.held.caller) end)

    assert derived.projects == ctx.held.projects
    assert derived.people and derived.content
    assert reads == 1
  end

  test "separate derivations reload a disclosure changed since the preceding derivation", ctx do
    first = Scope.for_caller(ctx.held.caller)
    assert first.content
    ctx.owner |> Ecto.Changeset.change(content_read: false) |> Repo.update!()

    second = Scope.for_caller(ctx.held.caller)
    refute second.content
    assert second.people
    assert second.projects == first.projects
    assert {:error, :forbidden} = Efficiency.deliver(first, {:ok, :held_result})
  end

  test "delivery rechecks a session revoked after the scope was derived", ctx do
    held = Scope.for_caller(ctx.held.caller)
    assert {:ok, :held_result} = Efficiency.deliver(held, {:ok, :held_result})

    assert {1, _} =
             Repo.delete_all(from t in UserToken, where: t.id == ^held.caller.auth_session_id)

    assert {:error, :forbidden} = Efficiency.deliver(held, {:ok, :held_result})
    assert %Scope{caller: nil, projects: []} = Scope.refresh(held)
  end

  test "an unchanged account verifies and the returned scope is the one compared", ctx do
    assert {true, fresh} = Scope.verify(ctx.held)
    assert fresh.content
    assert fresh.read_policy == ctx.held.read_policy
  end

  test "a withdrawn disclosure fails and the returned scope carries the withdrawal", ctx do
    assert ctx.held.content
    ctx.owner |> Ecto.Changeset.change(content_read: false) |> Repo.update!()

    assert {false, fresh} = Scope.verify(ctx.held)
    refute fresh.content
  end

  test "a global policy change fails unless the page reloads policy, and then it is held",
       ctx do
    assert {:ok, _} = Settings.put(@key, false)

    assert {false, _} = Scope.verify(ctx.held)
    assert {true, fresh} = Scope.verify(ctx.held, rebind_policy: true)
    assert fresh.read_policy["query.prose_visible"] == false
  end

  test "rebinding the policy does not excuse a withdrawn disclosure", ctx do
    ctx.owner |> Ecto.Changeset.change(content_read: false) |> Repo.update!()
    assert {false, _} = Scope.verify(ctx.held, rebind_policy: true)
  end

  defp account_reads(fun) do
    caller = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:ixway, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == caller and metadata.source == "users", do: send(caller, {id, :read})
      end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(id)
      end

    {result, count_reads(id, 0)}
  end

  defp count_reads(id, count) do
    receive do
      {^id, :read} -> count_reads(id, count + 1)
    after
      0 -> count
    end
  end
end
