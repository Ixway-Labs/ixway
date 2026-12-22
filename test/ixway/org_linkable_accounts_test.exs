defmodule Ixway.OrgLinkableAccountsTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Execution, Org, Repo}
  alias Ixway.Accounts.AccessGrant

  test "only organization admins list sign-in accounts; a project admin gets none" do
    project_id = Execution.Project.default_id()
    other = user_fixture(%{role: "member"})

    admin = user_fixture(%{role: "project_admin"})
    Repo.insert!(%AccessGrant{user_id: admin.id, project_id: project_id, role: "project_admin"})

    assert [] = Org.linkable_accounts(Access.scope(admin), project_id)

    for role <- ~w(owner operator) do
      scope = role |> then(&user_fixture(%{role: &1})) |> Access.scope()
      emails = scope |> Org.linkable_accounts(project_id) |> Enum.map(& &1.email)
      assert other.email in emails, role
    end
  end
end
