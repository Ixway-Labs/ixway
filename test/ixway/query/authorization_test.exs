defmodule Ixway.Query.AuthorizationTest do
  use Ixway.QueryCase
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Accounts.{AccessGrant, User}
  alias Ixway.QueryCase
  alias Ixway.Repo

  setup do
    users =
      Enum.map(["analyst", "member", "member"], fn role ->
        Repo.insert!(%User{
          email: "authz-#{Ecto.UUID.generate()}@example.com",
          role: role,
          status: "active",
          confirmed_at: DateTime.utc_now(:second)
        })
      end)

    [analyst, victim, other] = users
    ids = seed_corpus(DateTime.utc_now(), %{alpha: victim.id, beta: other.id})

    for {user, projects, role} <- [
          {analyst, [alpha_project()], "analyst"},
          {victim, [alpha_project()], "member"},
          {other, [alpha_project(), beta_project()], "member"}
        ],
        project <- projects do
      Repo.insert!(%AccessGrant{user_id: user.id, project_id: project, role: role})
    end

    on_exit(fn ->
      Sandbox.checkout(Repo, sandbox: false)
      Repo.delete_all(from g in AccessGrant, where: g.user_id in ^Enum.map(users, & &1.id))
      QueryCase.purge()
      Repo.delete_all(from u in User, where: u.id in ^Enum.map(users, & &1.id))
      Sandbox.checkin(Repo)
    end)

    %{analyst: analyst, victim: victim, other: other, ids: ids}
  end

  defp count_spec(where \\ %{}) do
    %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "where" => where,
      "aggregate" => [%{"count" => true}]
    }
  end

  test "finance aggregation is project constrained before counting, even with forged filters",
       ctx do
    scope = Scope.for_user(ctx.analyst)
    assert {:ok, %{rows: [%{"count" => 4}]}} = Query.run(count_spec(), scope)

    assert {:ok, %{rows: [%{"count" => 0}]}} =
             Query.run(count_spec(%{"project" => %{"eq" => "ixq-beta"}}), scope)

    assert {:error, {:invalid, _}} =
             Query.run(%{"from" => "requests", "time_range" => %{"last" => "7d"}}, scope)

    for field <- ["user", "session.user", "key", "id", "principal"] do
      assert {:error, {:invalid, _}} = Query.run(count_spec(%{field => %{"eq" => "u_1"}}), scope)
    end
  end

  test "client attribution cannot impersonate another personal key's owner", ctx do
    scope = Scope.for_user(ctx.other)
    assert {:ok, %{rows: [%{"count" => 1}]}} = Query.run(count_spec(), scope)

    assert {:ok, %{rows: [%{"count" => 0}]}} =
             Query.run(count_spec(%{"user" => %{"eq" => "u_1"}}), scope)

    assert {:ok, %{rows: [%{"count" => 0}]}} =
             Query.run(count_spec(%{"project" => %{"eq" => "ixq-alpha"}}), scope)

    assert {:error, {:invalid, _}} =
             Query.run(%{"from" => "sessions", "time_range" => %{"last" => "7d"}}, scope)
  end

  test "revoking a grant invalidates previously constructed query scopes", ctx do
    old = Scope.for_user(ctx.analyst)
    assert Scope.current?(old)
    Repo.delete_all(from g in AccessGrant, where: g.user_id == ^ctx.analyst.id)
    Repo.update_all(from(u in User, where: u.id == ^ctx.analyst.id), inc: [access_version: 1])
    refute Scope.current?(old)
    assert {:error, {:invalid, _}} = Query.run(count_spec(), old)
    assert {:error, {:invalid, _}} = Query.run(count_spec(), Scope.for_user(nil))

    assert {:error, {:invalid, _}} =
             Query.run(count_spec(), %Scope{projects: :all, people: true, content: true})
  end

  test "saved project constraints survive authority refresh and cannot widen", ctx do
    scope = Scope.for_user(ctx.other) |> Scope.restrict([alpha_project()])
    assert Scope.refresh(scope).projects == [alpha_project()]
    assert {:ok, %{rows: [%{"count" => 0}]}} = Query.run(count_spec(), scope)
  end

  test "aggregate schema discovery contains no cross-project identities or content", ctx do
    described = Query.describe(Scope.for_user(ctx.analyst))
    assert Enum.map(described.entities, & &1.name) == [:requests, :spend]

    for entity <- described.entities do
      refute Enum.any?(
               entity.dimensions,
               &(&1.name in [:user, :key, :principal, :narrative, :summary, :purpose])
             )
    end
  end
end
