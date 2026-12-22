defmodule Ixway.Org.AccountLinkTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Org
  alias Ixway.Org.Principal

  setup do
    {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Linkable"})
    %{person: person, admin: Access.scope(user_fixture())}
  end

  test "link, read back and unlink", %{person: person, admin: admin} do
    user = user_fixture()
    assert Org.principal_for_user(user.id) == nil

    assert {:ok, %Principal{user_id: user_id}} = Org.link_account(admin, person.id, user.id)
    assert user_id == user.id
    assert Org.principal_for_user(user.id).id == person.id

    assert {:ok, %Principal{user_id: nil}} = Org.unlink_account(admin, person.id)
    assert Org.principal_for_user(user.id) == nil
  end

  test "a link announces on the org topic", %{person: person, admin: admin} do
    Phoenix.PubSub.subscribe(Ixway.PubSub, Org.topic())
    id = person.id
    assert {:ok, _} = Org.link_account(admin, person.id, user_fixture().id)
    assert_receive {Org, _node, {:changed, :principal, ^id}}
  end

  test "a principal without people configuration rights is refused and unchanged", %{
    person: person
  } do
    user =
      user_fixture() |> Ecto.Changeset.change(role: "member", status: "active") |> Repo.update!()

    %AccessGrant{}
    |> AccessGrant.changeset(%{
      user_id: user.id,
      project_id: person.project_id,
      role: "analyst",
      people_read: true
    })
    |> Repo.insert!()

    scope = Access.scope(user)
    assert {:error, :forbidden} = Org.link_account(scope, person.id, user.id)
    assert Repo.get!(Principal, person.id).user_id == nil
  end

  test "an account links to one principal and a principal to one account", %{
    person: person,
    admin: admin
  } do
    {:ok, other} = Org.create_principal(%{kind: "human", display_name: "Other"})
    user = user_fixture()
    assert {:ok, _} = Org.link_account(admin, person.id, user.id)

    assert {:error, changeset} = Org.link_account(admin, other.id, user.id)
    assert errors_on(changeset).user_id == ["is already linked to another principal"]

    # Re-linking a principal replaces its single account.
    second = user_fixture()
    assert {:ok, _} = Org.link_account(admin, person.id, second.id)
    assert Org.principal_for_user(user.id) == nil
    assert Org.principal_for_user(second.id).id == person.id
  end

  test "agents and services cannot be linked, and a linked human stays human", %{admin: admin} do
    {:ok, agent} = Org.create_principal(%{kind: "agent", display_name: "Harness"})
    user = user_fixture()

    assert {:error, changeset} = Org.link_account(admin, agent.id, user.id)
    assert errors_on(changeset).user_id == ["only a human principal can be linked to an account"]

    {:ok, human} = Org.create_principal(%{kind: "human", display_name: "Stays human"})
    assert {:ok, _} = Org.link_account(admin, human.id, user.id)
    assert {:error, changeset} = Org.update_principal(human.id, %{kind: "agent"})
    assert errors_on(changeset).kind != []
  end

  test "the database refuses a non-human link written around the changeset", %{person: person} do
    {:ok, agent} = Org.create_principal(%{kind: "agent", display_name: "Raw"})
    user = user_fixture()

    assert_raise Postgrex.Error, ~r/principals_user_human_check/, fn ->
      Repo.update_all(from(p in Principal, where: p.id == ^agent.id), set: [user_id: user.id])
    end

    assert person.user_id == nil
  end

  describe "units_for_user/2" do
    test "resolves through primary memberships in force at the given time", %{
      person: person,
      admin: admin
    } do
      user = user_fixture()
      {:ok, _} = Org.link_account(admin, person.id, user.id)
      {:ok, old} = Org.create_unit(%{name: "Old team"})
      {:ok, new} = Org.create_unit(%{name: "New team"})
      now = DateTime.utc_now()
      moved = DateTime.add(now, -5, :day)

      {:ok, _} =
        Org.create_membership(%{
          principal_id: person.id,
          org_unit_id: old.id,
          valid_from: DateTime.add(now, -30, :day)
        })

      {:ok, _} =
        Org.create_membership(%{principal_id: person.id, org_unit_id: new.id, valid_from: moved})

      assert [%{id: new_id}] = Org.units_for_user(user.id)
      assert new_id == new.id
      assert [%{id: old_id}] = Org.units_for_user(user.id, at: DateTime.add(now, -10, :day))
      assert old_id == old.id
      assert Org.units_for_user(user.id, at: DateTime.add(now, -60, :day)) == []
    end

    test "is empty for an unlinked or unplaced account", %{person: person} do
      assert Org.units_for_user(user_fixture().id) == []
      assert Org.units_for_user("not-a-uuid") == []
      assert person.user_id == nil
    end
  end
end
