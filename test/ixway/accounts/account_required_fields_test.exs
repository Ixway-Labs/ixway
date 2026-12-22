defmodule Ixway.Accounts.AccountRequiredFieldsTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ecto.Changeset
  alias Ixway.Access
  alias Ixway.Accounts.{AccessAudit, Scope, User, UserToken}

  setup do
    owner = user_fixture(%{role: "owner"})
    target = user_fixture(%{role: "member"})
    %{scope: Scope.for_user(owner), target: target}
  end

  test "nil and blank role or status refuse atom and string changes without altering account authority",
       ctx do
    before = Repo.get!(User, ctx.target.id)
    sessions = tokens(before.id)
    audits = allowed_audits()

    for field <- [:role, :status], value <- [nil, "", " "], key_type <- [:atom, :string] do
      key = if key_type == :atom, do: field, else: Atom.to_string(field)

      assert {:error, %Changeset{valid?: false} = changeset} =
               Access.update_user(ctx.scope, before.id, %{key => value}, before.access_version)

      assert errors_on(changeset)[field] in [["can't be blank"], ["is invalid"]]
      assert Repo.get!(User, before.id) == before
      assert tokens(before.id) == sessions
      assert allowed_audits() == audits
    end

    assert Access.allowed?(ctx.scope, :access_manage)
  end

  test "omitted required fields retain persisted values and valid role changes still succeed",
       ctx do
    before = Repo.get!(User, ctx.target.id)
    sessions = tokens(before.id)

    assert {:ok, partial} =
             Access.update_user(
               ctx.scope,
               before.id,
               %{self_content: true},
               before.access_version
             )

    assert partial.role == "member"
    assert partial.status == "active"
    assert partial.self_content
    assert partial.access_version == before.access_version + 1
    assert tokens(before.id) == sessions

    assert {:ok, changed} =
             Access.update_user(
               ctx.scope,
               before.id,
               %{"role" => "analyst", "status" => "active"},
               partial.access_version
             )

    assert changed.role == "analyst"
    assert changed.status == "active"
    assert changed.access_version == partial.access_version + 1
    assert tokens(before.id) == sessions
  end

  defp tokens(id), do: Repo.all(from t in UserToken, where: t.user_id == ^id, order_by: t.id)

  defp allowed_audits,
    do: Repo.all(from a in AccessAudit, where: a.outcome == "allowed", order_by: a.id)
end
