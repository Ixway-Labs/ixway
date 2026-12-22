defmodule Ixway.Access.ProjectGrantsTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Execution}
  alias Ixway.Accounts.{AccessGrant, Scope}

  setup do
    alpha = project!("alpha")
    beta = project!("beta")
    member = user_fixture(%{role: "member"})

    alpha_grant =
      Repo.insert!(%AccessGrant{user_id: member.id, project_id: alpha.id, role: "member"})

    beta_grant =
      Repo.insert!(%AccessGrant{user_id: member.id, project_id: beta.id, role: "analyst"})

    %{alpha: alpha, beta: beta, alpha_grant: alpha_grant, beta_grant: beta_grant}
  end

  test "an owner reads every project's grants", ctx do
    ids = Access.project_grants(Scope.for_user(user_fixture(%{role: "owner"}))) |> ids()
    assert ctx.alpha_grant.id in ids
    assert ctx.beta_grant.id in ids
  end

  test "a project administrator reads only the projects they administer", ctx do
    admin = user_fixture(%{role: "member"})

    own =
      Repo.insert!(%AccessGrant{
        user_id: admin.id,
        project_id: ctx.alpha.id,
        role: "project_admin"
      })

    ids = Access.project_grants(Scope.for_user(admin)) |> ids()
    assert Enum.sort(ids) == Enum.sort([ctx.alpha_grant.id, own.id])
  end

  test "an account that manages no project's access reads nothing", ctx do
    analyst = user_fixture(%{role: "member"})
    Repo.insert!(%AccessGrant{user_id: analyst.id, project_id: ctx.alpha.id, role: "analyst"})

    assert Access.project_grants(Scope.for_user(analyst)) == []
    assert Access.project_grants(Scope.for_user(user_fixture(%{role: "operator"}))) == []
    assert Access.project_grants(nil) == []
  end

  defp ids(grants), do: Enum.map(grants, & &1.id)

  defp project!(name) do
    {:ok, project} =
      Execution.create_project(%{
        name: "#{name} #{System.unique_integer([:positive])}",
        slug: "grants-#{System.unique_integer([:positive])}"
      })

    project
  end
end
