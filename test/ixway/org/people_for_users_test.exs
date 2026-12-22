defmodule Ixway.Org.PeopleForUsersTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Org

  test "names each linked account's person and current primary unit; unlinked accounts are absent" do
    admin = Access.scope(user_fixture())
    placed = user_fixture()
    unplaced = user_fixture()
    unlinked = user_fixture()

    {:ok, unit} = Org.create_unit(%{name: "Platform", kind: "team"})
    {:ok, ada} = Org.create_principal(%{kind: "human", display_name: "Ada"})
    {:ok, bo} = Org.create_principal(%{kind: "human", display_name: "Bo"})
    {:ok, _} = Org.create_membership(%{principal_id: ada.id, org_unit_id: unit.id})
    {:ok, _} = Org.link_account(admin, ada.id, placed.id)
    {:ok, _} = Org.link_account(admin, bo.id, unplaced.id)

    people = Org.people_for_users([placed.id, unplaced.id, unlinked.id, "not-a-uuid"])

    assert people[placed.id] == %{principal_id: ada.id, name: "Ada", unit: "Platform"}
    assert people[unplaced.id] == %{principal_id: bo.id, name: "Bo", unit: nil}
    refute Map.has_key?(people, unlinked.id)
    assert Org.people_for_users([]) == %{}
  end
end
