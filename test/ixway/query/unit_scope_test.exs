defmodule Ixway.Query.UnitScopeTest do
  @moduledoc """
  ADR-0215 on the query surface: a unit-scoped reader's spec is forced onto
  their granted units, and refused (never silently narrowed) when it cannot be.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Org}
  alias Ixway.Accounts.Scope, as: Account
  alias Ixway.Query.{Filter, Problem, Scope, Spec, UnitScope}

  defp unit!(name, parent \\ nil) do
    {:ok, unit} = Org.create_unit(%{name: name, parent_id: parent && parent.id})
    unit
  end

  setup do
    root = unit!("Eng #{System.unique_integer([:positive])}")
    child = unit!("Platform", root)
    other = unit!("Sales #{System.unique_integer([:positive])}")

    leader = user_fixture(%{role: "leader"})
    leader = Repo.update!(Ecto.Changeset.change(leader, unit_scoped: true))
    owner = Account.for_user(user_fixture(%{role: "owner"}))
    {:ok, _} = Access.put_unit_grant(owner, leader.id, child.id)

    %{root: root, child: child, other: other, leader: Scope.for_user(leader), owner: owner}
  end

  defp spec!(map) do
    {:ok, spec} =
      Spec.parse(Map.merge(%{"from" => "requests", "aggregate" => [%{"count" => true}]}, map))

    spec
  end

  test "a unit-scoped reader's spec carries the granted units as a forced filter", ctx do
    assert {:ok, forced} = UnitScope.force(spec!(%{}), ctx.leader)
    assert {:org_unit, :in, [id]} = forced.filter.where
    assert id == ctx.child.id

    # A narrowing the reader asked for survives beside it.
    asked = spec!(%{"where" => %{"model" => "opus"}})
    assert {:ok, forced} = UnitScope.force(asked, ctx.leader)
    assert {:and, [{:model, :eq, "opus"}, {:org_unit, :in, [^id]}]} = forced.filter.where
  end

  test "another unit is refused, not narrowed to nothing", ctx do
    other = ctx.other.id

    for where <- [%{"org_unit" => other}, %{"org_unit" => %{"in" => [ctx.child.id, other]}}] do
      assert {:error, [%Problem{path: "where", message: message}]} =
               UnitScope.force(spec!(%{"where" => where}), ctx.leader)

      assert message =~ "outside your granted units"
    end

    # Its own unit is fine.
    assert {:ok, _} =
             UnitScope.force(spec!(%{"where" => %{"org_unit" => ctx.child.id}}), ctx.leader)
  end

  test "an entity with no unit cannot be honoured, and no live grant reads nothing", ctx do
    assert {:error, [%Problem{path: "from", message: message}]} =
             UnitScope.force(spec!(%{"from" => "keys", "aggregate" => []}), ctx.leader)

    assert message =~ "cannot be limited to your units"

    Repo.delete_all(Ixway.Accounts.UnitGrant)
    assert {:error, [%Problem{path: "scope"}]} = UnitScope.force(spec!(%{}), ctx.leader)
  end

  test "org-wide readers and the trusted system scope are untouched", ctx do
    plain = spec!(%{})
    owner = Scope.for_caller(ctx.owner)

    assert {:ok, ^plain} = UnitScope.force(plain, owner)
    assert {:ok, ^plain} = UnitScope.force(plain, Scope.universal())
    refute Filter.fields(plain.filter) == [:org_unit]
  end
end
