defmodule Ixway.ChangeLogFixtures do
  @moduledoc """
  A proposed control-MCP plan and its token, inserted directly, so a test
  can run writes inside `Ixway.Commands.with_origin/2` and see them linked
  to a real plan (ADR-0281 decision 5).
  """

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Plan
  alias Ixway.MCP.Tokens
  alias Ixway.Repo

  @doc "A proposed plan held by `user`, with the token that proposed it."
  @spec plan_fixture(user :: Ixway.Accounts.User.t()) :: {Plan.t(), map()}
  def plan_fixture(user) do
    {:ok, token, _plaintext} =
      Tokens.create(Scope.for_user(user), %{
        name: "plan-#{System.unique_integer([:positive])}",
        scopes: ["admin:read"],
        all_projects: true
      })

    plan =
      Repo.insert!(%Plan{
        user_id: user.id,
        token_id: token.id,
        token_revision: token.revision,
        title: "Set up a project",
        tier: 1,
        operations: [%{"kind" => "project.create", "params" => %{}, "description" => %{}}],
        digest: "test-digest",
        status: "proposed",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    {plan, token}
  end

  @doc "Runs `fun` as the applying plan would, returning `{plan, result}`."
  @spec in_plan(user :: Ixway.Accounts.User.t(), fun :: (-> result)) :: {Plan.t(), result}
        when result: term()
  def in_plan(user, fun, origin \\ []) do
    {plan, token} = plan_fixture(user)
    origin = Map.merge(%{plan_id: plan.id, token_id: token.id}, Map.new(origin))
    {plan, Ixway.Commands.with_origin(origin, fun)}
  end
end
