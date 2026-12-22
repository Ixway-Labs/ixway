defmodule Ixway.Org.IntegrityTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.AccessAudit
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Execution.Project
  alias Ixway.Org
  alias Ixway.Org.{Membership, Principal, Unit}

  setup do
    other = Repo.insert!(Project.changeset(%Project{}, %{slug: "integrity-other", name: "Other"}))
    %{other: other}
  end

  test "renaming a path changes only literal descendants in its project", %{other: other} do
    {:ok, a} = Org.create_unit(%{name: "Team_%"})
    {:ok, a_child} = Org.create_unit(%{name: "Child", parent_id: a.id})
    {:ok, similar} = Org.create_unit(%{name: "Team-x"})
    {:ok, similar_child} = Org.create_unit(%{name: "Child", parent_id: similar.id})
    {:ok, b} = Org.create_unit(%{name: "Team_%", project_id: other.id})
    {:ok, b_child} = Org.create_unit(%{name: "Child", parent_id: b.id, project_id: other.id})

    assert {:ok, _} = Org.update_unit(a.id, %{name: "Moved"})
    assert Repo.get!(Unit, a_child.id).path == "/moved/child"
    assert Repo.get!(Unit, b_child.id).path == "/team_%/child"
    assert Repo.get!(Unit, similar_child.id).path == "/team-x/child"
  end

  test "commands reject parents, owners and memberships across projects", %{other: other} do
    {:ok, foreign_unit} = Org.create_unit(%{name: "Foreign", project_id: other.id})

    {:ok, foreign_human} =
      Org.create_principal(%{kind: "human", display_name: "Foreign", project_id: other.id})

    {:ok, local_human} = Org.create_principal(%{kind: "human", display_name: "Local"})

    assert {:error, parent_error} =
             Org.create_unit(%{name: "Bad parent", parent_id: foreign_unit.id})

    assert errors_on(parent_error).parent_id == ["must belong to the same project"]

    assert {:error, owner_error} =
             Org.create_principal(%{
               kind: "service",
               display_name: "Bad owner",
               owner_principal_id: foreign_human.id
             })

    assert errors_on(owner_error).owner_principal_id == ["must belong to the same project"]

    assert {:error, member_error} =
             Org.create_membership(%{principal_id: local_human.id, org_unit_id: foreign_unit.id})

    assert errors_on(member_error).org_unit_id == ["must belong to the same project"]
    assert Org.list_memberships(local_human.id) == []
  end

  test "composite foreign keys also refuse invalid direct relationship writes", %{other: other} do
    {:ok, foreign_unit} = Org.create_unit(%{name: "Foreign", project_id: other.id})
    {:ok, local_human} = Org.create_principal(%{kind: "human", display_name: "Local"})

    assert {:error, changeset} =
             %Membership{}
             |> Membership.changeset(%{
               project_id: Project.default_id(),
               principal_id: local_human.id,
               org_unit_id: foreign_unit.id,
               valid_from: DateTime.utc_now()
             })
             |> Repo.insert()

    assert errors_on(changeset).org_unit_id == ["does not exist"]
  end

  test "only human owners of agents or services are allowed and project ownership is immutable",
       %{other: other} do
    {:ok, human} = Org.create_principal(%{kind: "human", display_name: "Owner"})

    {:ok, service} =
      Org.create_principal(%{
        kind: "service",
        display_name: "Service",
        owner_principal_id: human.id
      })

    assert {:error, self_error} =
             Org.update_principal(service.id, %{owner_principal_id: service.id})

    assert errors_on(self_error).owner_principal_id == ["cannot own itself"]

    assert {:error, human_error} =
             Org.update_principal(human.id, %{owner_principal_id: service.id})

    assert errors_on(human_error)[:owner_principal_id]
    assert {:error, kind_error} = Org.update_principal(human.id, %{kind: "service"})
    assert errors_on(kind_error)[:kind]
    assert {:error, project_error} = Org.update_principal(service.id, %{project_id: other.id})
    assert errors_on(project_error)[:project_id]
    assert Repo.get!(Principal, service.id).project_id == Project.default_id()
  end

  test "checked directory reads refresh project authority and refuse forged mutations", %{
    other: other
  } do
    user =
      user_fixture() |> Ecto.Changeset.change(role: "member", status: "active") |> Repo.update!()

    grant =
      %AccessGrant{}
      |> AccessGrant.changeset(%{
        user_id: user.id,
        project_id: other.id,
        role: "analyst",
        people_read: true
      })
      |> Repo.insert!()

    {:ok, foreign} = Org.create_unit(%{name: "Permitted", project_id: other.id})
    {:ok, local} = Org.create_unit(%{name: "Hidden"})
    scope = Access.scope(user)

    assert {:ok, _} = Org.get_unit(scope, foreign.id)
    assert {:error, :not_found} = Org.get_unit(scope, local.id)
    assert {:error, :forbidden} = Org.update_unit(scope, local.id, %{name: "Forged"})

    assert {:error, :forbidden} =
             Org.create_unit(scope, %{name: "Malformed", project_id: %{"forged" => "project"}})

    Repo.delete!(grant)
    assert {:error, :not_found} = Org.get_unit(scope, foreign.id)
    assert Org.list_units(scope, other.id) == []
  end

  test "directory changes never publish a rolled-back authorization transaction" do
    scope = Access.scope(user_fixture())
    Phoenix.PubSub.subscribe(Ixway.PubSub, Org.topic())

    assert {:error, :cancelled} =
             Repo.transaction(fn ->
               assert {:ok, unit} = Org.create_unit(scope, %{name: "Rolled back"})
               assert Repo.get(Unit, unit.id)
               Repo.rollback(:cancelled)
             end)

    refute_receive {Org, _, {:changed, :unit, _}}
    assert [] == Repo.all(from u in Unit, where: u.name == "Rolled back")
    assert {:ok, unit} = Org.create_unit(scope, %{name: "Committed"})
    assert_receive {Org, _, {:changed, :unit, id}}
    assert id == unit.id
  end

  test "checked identity and membership ending accept the current-time convenience form" do
    scope = Access.scope(user_fixture())
    {:ok, principal} = Org.create_principal(scope, %{kind: "human", display_name: "Convenience"})
    {:ok, unit} = Org.create_unit(scope, %{name: "Convenience"})

    {:ok, membership} =
      Org.create_membership(scope, %{
        principal_id: principal.id,
        org_unit_id: unit.id,
        valid_from: DateTime.add(DateTime.utc_now(), -60)
      })

    {:ok, identity} =
      Org.claim_identity(scope, %{
        principal_id: principal.id,
        kind: "asserted_user",
        value: "convenience"
      })

    assert {:ok, %{valid_until: %DateTime{}}} = Org.end_membership(scope, membership.id)
    assert {:ok, %{valid_until: %DateTime{}}} = Org.release_identity(scope, identity.id)
  end

  test "managed commands defer directory announcements until the outer commit" do
    scope = Access.scope(user_fixture())
    Phoenix.PubSub.subscribe(Ixway.PubSub, Org.topic())

    assert {:ok, unit} =
             Ixway.Commands.run(
               scope,
               fn _ -> true end,
               fn ->
                 result = Org.create_unit(scope, %{name: "Managed commit"})
                 refute_receive {Org, _, {:changed, :unit, _}}
                 result
               end,
               fn -> {:error, :forbidden} end
             )

    assert_receive {Org, _, {:changed, :unit, id}}
    assert id == unit.id
    refute_receive {Org, _, {:changed, :unit, _}}

    assert {:error, :forbidden} =
             Ixway.Commands.run(
               scope,
               fn _ -> true end,
               fn ->
                 assert {:ok, _} = Org.create_unit(%{name: "Trusted managed rollback"})
                 refute_receive {Org, _, {:changed, :unit, _}}
                 Repo.rollback(:cancelled)
               end,
               fn -> {:error, :forbidden} end
             )

    refute_receive {Org, _, {:changed, :unit, _}}
    assert [] == Repo.all(from u in Unit, where: u.name == "Trusted managed rollback")
  end

  test "a nested directory validation failure preserves its response and audits after rollback" do
    scope = Access.scope(user_fixture())
    Phoenix.PubSub.subscribe(Ixway.PubSub, Org.topic())

    assert {:error, changeset} =
             Ixway.Commands.run(
               scope,
               fn _ -> true end,
               fn -> Org.create_principal(scope, %{kind: "robot", display_name: "Invalid"}) end,
               fn -> {:error, :forbidden} end
             )

    assert errors_on(changeset).kind
    refute Repo.exists?(from p in Principal, where: p.display_name == "Invalid")
    refute_receive {Org, _, {:changed, :principal, _}}

    assert Repo.exists?(
             from a in AccessAudit,
               where: a.action == "directory_write" and a.outcome == "denied"
           )

    refute Repo.exists?(
             from a in AccessAudit,
               where: a.action == "directory_write" and a.outcome == "allowed"
           )
  end
end
