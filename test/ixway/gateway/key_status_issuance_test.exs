defmodule Ixway.Gateway.KeyStatusIssuanceTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Execution, Repo}
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Gateway.Keys

  test "a credential issuer cannot mint a key in a system status such as qualified" do
    {:ok, project} =
      Execution.create_project(%{slug: "st-#{System.unique_integer([:positive])}", name: "St"})

    user = user_fixture(%{role: "member"})
    Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})
    scope = Access.scope(user)

    result =
      Keys.create_key(scope, %{
        name: "k-#{System.unique_integer([:positive])}",
        project_id: project.id,
        status: "qualified"
      })

    assert {:error, :forbidden} = result
    refute Repo.get_by(Ixway.Gateway.Key, project_id: project.id)

    assert {:ok, key, _token} =
             Keys.create_key(scope, %{
               name: "k-#{System.unique_integer([:positive])}",
               project_id: project.id,
               status: "active"
             })

    assert key.status == "active"
  end

  test "the standalone owner may start a qualified key and any issuer a revoked one" do
    {:ok, project} =
      Execution.create_project(%{slug: "st-#{System.unique_integer([:positive])}", name: "St"})

    owner = user_fixture(%{role: "owner"})
    scope = Access.scope(owner)

    assert {:ok, %{status: "qualified"}, _token} =
             Keys.create_key(scope, %{
               name: "q-#{System.unique_integer([:positive])}",
               project_id: project.id,
               status: "qualified"
             })

    assert {:ok, %{status: "revoked"}, _token} =
             Keys.create_key(scope, %{
               name: "r-#{System.unique_integer([:positive])}",
               project_id: project.id,
               status: "revoked"
             })

    assert {:error, :forbidden} =
             Keys.create_key(scope, %{
               name: "x-#{System.unique_integer([:positive])}",
               project_id: project.id,
               status: "bogus"
             })
  end
end
