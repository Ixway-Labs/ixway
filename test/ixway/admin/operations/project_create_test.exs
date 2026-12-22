defmodule Ixway.Admin.Operations.ProjectCreateTest do
  @moduledoc """
  `project.create` (ADR-0281 decision 5): the address a name suggests, the
  organization-admin check at planning, a taken address refused at describe
  and at apply, and creation through the New project dialog's own write.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.ProjectCreate
  alias Ixway.Admin.Plan
  alias Ixway.{Commands, Execution}
  alias Ixway.Execution.{Project, ProjectPresentation}
  alias Ixway.MCP.Tokens

  describe "cast/1" do
    test "derives the address from the name unless one is given" do
      assert {:ok, %{"name" => "Payments Team", "slug" => "payments-team"}} =
               ProjectCreate.cast(%{"name" => "  Payments Team "})

      assert {:ok, %{"slug" => "pay"}} =
               ProjectCreate.cast(%{"name" => "Payments", "slug" => "pay"})
    end

    test "refuses a bad address in the dialog's words, and unknown arguments" do
      assert {:error, message} = ProjectCreate.cast(%{"name" => "Payments", "slug" => "Not OK"})
      assert message =~ "Use lowercase letters, digits and hyphens"

      assert {:error, _} = ProjectCreate.cast(%{"name" => "!!!"})
      assert {:error, _} = ProjectCreate.cast(%{"name" => "x", "status" => "disabled"})
      assert {:error, _} = ProjectCreate.cast(%{})
    end
  end

  test "permitted?/2 needs an organization admin, without needing assurance" do
    {:ok, params} = ProjectCreate.cast(%{"name" => "Payments"})

    for role <- ~w(owner operator),
        do: assert(ProjectCreate.permitted?(unassured(role), params), role)

    for role <- ~w(project_admin member finance analyst),
        do: refute(ProjectCreate.permitted?(unassured(role), params), role)
  end

  describe "describe/2" do
    test "shows the new project and fences on its address being free" do
      slug = unique_slug()
      {:ok, params} = ProjectCreate.cast(%{"name" => "Payments", "slug" => slug})

      assert {:ok, row} = ProjectCreate.describe(owner_scope(), params)
      assert row.before == "—"
      assert row.after == "Payments (#{slug})"
      assert row.consequences == ProjectPresentation.create_consequences()
      assert row.fence == %{"slug_free" => true}
    end

    test "refuses a taken address" do
      slug = unique_slug()
      {:ok, _} = Execution.create_project(%{name: "Existing", slug: slug})
      {:ok, params} = ProjectCreate.cast(%{"name" => "Payments", "slug" => slug})

      assert {:error, message} = ProjectCreate.describe(owner_scope(), params)
      assert message =~ "taken"
    end
  end

  describe "apply/3" do
    test "creates the project through the checked write inside the plan's origin" do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)
      slug = unique_slug()
      {:ok, params} = ProjectCreate.cast(%{"name" => "Payments", "slug" => slug})
      {:ok, %{fence: fence}} = ProjectCreate.describe(scope, params)
      plan = plan_fixture(owner)

      assert {:ok, %{summary: summary}} =
               Commands.with_origin(%{plan_id: plan.id, token_id: plan.token_id}, fn ->
                 assert Commands.plan_id() == plan.id
                 checked(scope, fn -> ProjectCreate.apply(scope, params, fence) end)
               end)

      assert summary =~ slug
      assert %Project{name: "Payments", status: "active"} = Repo.get_by(Project, slug: slug)
    end

    test "is refused without fresh assurance" do
      owner = user_fixture(%{role: "owner"})
      slug = unique_slug()
      {:ok, params} = ProjectCreate.cast(%{"name" => "Payments", "slug" => slug})
      {:ok, %{fence: fence}} = ProjectCreate.describe(Scope.for_user(owner), params)
      token_scope = %{Scope.for_user(owner) | auth_session_id: nil}

      assert {:error, message} =
               checked(token_scope, fn -> ProjectCreate.apply(token_scope, params, fence) end)

      assert message =~ "sign-in"
      refute Repo.get_by(Project, slug: slug)
    end

    test "is refused when the address was taken after the plan was described" do
      scope = owner_scope()
      slug = unique_slug()
      {:ok, params} = ProjectCreate.cast(%{"name" => "Payments", "slug" => slug})
      {:ok, %{fence: fence}} = ProjectCreate.describe(scope, params)
      {:ok, _} = Execution.create_project(%{name: "Someone else", slug: slug})

      assert {:error, message} =
               checked(scope, fn -> ProjectCreate.apply(scope, params, fence) end)

      assert message =~ "taken after this plan was made"
      assert Repo.get_by!(Project, slug: slug).name == "Someone else"
    end

    test "refuses a fence it did not issue" do
      {:ok, params} = ProjectCreate.cast(%{"name" => "Payments", "slug" => unique_slug()})
      assert {:error, _} = ProjectCreate.apply(owner_scope(), params, 3)
    end
  end

  defp unique_slug, do: "plan-#{System.unique_integer([:positive])}"

  defp owner_scope, do: user_fixture(%{role: "owner"}) |> Scope.for_user()

  defp unassured(role),
    do: %{Scope.for_user(user_fixture(%{role: role})) | auth_session_id: nil}

  defp checked(scope, fun), do: Commands.run(scope, fn _ -> true end, fun, fn -> :refused end)

  defp plan_fixture(user) do
    {:ok, token, _plaintext} =
      Tokens.create(Scope.for_user(user), %{
        name: "plan",
        scopes: ["self:read"],
        all_projects: true
      })

    Repo.insert!(%Plan{
      user_id: user.id,
      token_id: token.id,
      token_revision: token.revision,
      title: "test plan",
      tier: 1,
      operations: [%{"kind" => "project.create"}],
      digest: "digest",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    })
  end
end
