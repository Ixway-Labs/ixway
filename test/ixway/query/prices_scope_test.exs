defmodule Ixway.Query.PricesScopeTest do
  @moduledoc """
  The price table has no project column, so a person's project list cannot
  admit it. A role that opens Settings › Model Pricing reads it; any other role
  reads none of its rows, through Ask, Explore and the control MCP alike.

  The query repo reads only committed rows (`Ixway.QueryCase`), so the users,
  grant, corpus and price row here commit and are deleted on exit.
  """
  use Ixway.QueryCase

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Accounts.{AccessGrant, User}
  alias Ixway.Pricing.PriceRow
  alias Ixway.Repo

  @pattern "ixq-scope-model"
  @count %{
    "from" => "prices",
    "where" => %{"pattern" => %{"eq" => @pattern}},
    "aggregate" => [%{"count" => true}]
  }

  setup do
    users =
      for role <- ~w(owner finance member) do
        Repo.insert!(%User{
          email: "prices-scope-#{Ecto.UUID.generate()}@example.com",
          role: role,
          status: "active",
          confirmed_at: DateTime.utc_now(:second)
        })
      end

    [_owner, _finance, member] = users
    seed_corpus()
    Repo.insert!(%AccessGrant{user_id: member.id, project_id: alpha_project(), role: "member"})

    Repo.insert!(%PriceRow{
      pattern: @pattern,
      usage_type: "input",
      usd_per_million: Decimal.new("1.25"),
      effective_from: DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.truncate(:second),
      provenance: "override"
    })

    on_exit(fn ->
      Sandbox.checkout(Repo, sandbox: false)
      Repo.delete_all(from p in PriceRow, where: p.pattern == @pattern)
      Repo.delete_all(from g in AccessGrant, where: g.user_id in ^Enum.map(users, & &1.id))
      Repo.delete_all(from u in User, where: u.id in ^Enum.map(users, & &1.id))
      Sandbox.checkin(Repo)
    end)

    %{users: users}
  end

  # Rows the scope reads: a disclosure refusal reads none.
  defp count(scope) do
    case Query.run(@count, scope) do
      {:ok, %{rows: [%{"count" => count}]}} -> count
      {:error, {:invalid, _problems}} -> 0
    end
  end

  test "a role that opens Pricing reads the price table, narrowed to projects or not", %{
    users: [owner, finance, _member]
  } do
    assert count(Scope.universal()) == 1

    for user <- [owner, finance] do
      scope = Scope.for_user(user)
      assert :prices in scope.org_entities, user.role
      assert is_list(scope.projects), "a person's scope is a project list"
      assert count(scope) == 1, user.role
      assert count(Scope.restrict(scope, [beta_project()])) == 1, user.role
    end
  end

  test "a role that does not open Pricing reads no price rows", %{users: [_, _, member]} do
    scope = Scope.for_user(member)
    refute :prices in scope.org_entities
    assert scope.projects == [alpha_project()]
    assert count(scope) == 0
  end
end
