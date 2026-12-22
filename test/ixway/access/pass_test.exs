defmodule Ixway.Access.PassTest do
  @moduledoc """
  `Ixway.Access.pass/1`: one read of an account's authority shared by every
  check inside a pass, and a fresh read for every pass after it (ADR-0149's
  "events re-resolve authority", once per event rather than once per
  predicate).
  """
  use Ixway.DataCase, async: true
  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.{Scope, User}
  alias Ixway.Query.Scope, as: QueryScope

  setup do
    user = user_fixture(%{role: "owner"})
    %{caller: Scope.for_user(user), user: user}
  end

  # Account reads issued by this process while `fun` runs.
  defp account_reads(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:ixway, :repo, :query],
      fn _, _, meta, _ -> if self() == me and meta.source == "users", do: send(me, :read) end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(id)
      end

    {result, count(0)}
  end

  defp count(n) do
    receive do
      :read -> count(n + 1)
    after
      0 -> n
    end
  end

  defp checks(caller) do
    [
      Access.allowed?(caller, :operator_read),
      Access.allowed?(caller, :people_read),
      Access.read_population(caller) == :org,
      not is_nil(Access.current(caller))
    ]
  end

  test "outside a pass every check reads the account", %{caller: caller} do
    assert {[true, true, true, true], 4} = account_reads(fn -> checks(caller) end)
  end

  test "inside a pass the checks share one read", %{caller: caller} do
    assert {[true, true, true, true], 1} =
             account_reads(fn -> Access.pass(fn -> checks(caller) end) end)
  end

  test "a nested pass shares the outer pass's read", %{caller: caller} do
    assert {_, 1} =
             account_reads(fn ->
               Access.pass(fn -> {checks(caller), Access.pass(fn -> checks(caller) end)} end)
             end)
  end

  test "the next pass sees a change committed after the last", %{caller: caller, user: user} do
    assert Access.pass(fn -> Access.allowed?(caller, :operator_read) end)

    Repo.update_all(from(u in User, where: u.id == ^user.id), set: [role: "member"])

    refute Access.pass(fn -> Access.allowed?(caller, :operator_read) end)
    refute Access.allowed?(caller, :operator_read)
  end

  test "a pass ends when its function raises", %{caller: caller} do
    assert_raise RuntimeError, fn -> Access.pass(fn -> raise "boom" end) end
    assert {_, 4} = account_reads(fn -> checks(caller) end)
  end

  test "a pass shares a derived value and the next pass derives afresh" do
    counter = :counters.new(1, [])
    derive = fn -> Access.pass_shared(:value, fn -> :counters.add(counter, 1, 1) end) end

    Access.pass(fn -> Enum.each(1..2, fn _ -> derive.() end) end)
    assert :counters.get(counter, 1) == 1

    Access.pass(fn -> derive.() end)
    assert :counters.get(counter, 1) == 2

    # Outside a pass nothing is shared.
    Enum.each(1..2, fn _ -> derive.() end)
    assert :counters.get(counter, 1) == 4
  end

  test "a pass derives the read scope and project status once", %{caller: caller} do
    project = Ixway.BatchesFixtures.project_fixture("pass-shared")
    scope = QueryScope.for_caller(caller)

    refreshes = fn ->
      for _ <- 1..3, do: QueryScope.refresh(scope)
      for _ <- 1..3, do: Access.allowed?(caller, :query_read, project.id)
    end

    {_, outside} = project_reads(refreshes)
    {_, inside} = project_reads(fn -> Access.pass(refreshes) end)

    assert inside > 0
    assert outside >= 3 * inside
  end

  defp project_reads(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:ixway, :repo, :query],
      fn _, _, meta, _ -> if self() == me and meta.source == "projects", do: send(me, :read) end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(id)
      end

    {result, count(0)}
  end
end
