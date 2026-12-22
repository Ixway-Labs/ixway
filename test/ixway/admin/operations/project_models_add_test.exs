defmodule Ixway.Admin.Operations.ProjectModelsAddTest do
  @moduledoc """
  `project.models.add` (ADR-0281 decision 5): only served models, only to a
  listed envelope, fenced on the project's revision and written through the
  envelope update the Projects tab's review uses.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.ProjectModelsAdd
  alias Ixway.Admin.Plan
  alias Ixway.{Commands, Execution}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.MCP.Tokens

  setup do
    snapshot = Registry.snapshot()
    on_exit(fn -> Registry.restore(snapshot) end)

    :ok =
      Registry.put_backend(
        Backend.from_config!(%{
          id: "plan-cloud",
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          auth: :none,
          models: ["fast-model", "smart-model", "big-model"]
        })
      )

    {:ok, listed} =
      Execution.create_project(%{
        slug: "plan-listed-#{System.unique_integer([:positive])}",
        name: "Listed"
      })

    {:ok, listed} =
      Execution.update_envelope(
        owner_scope(),
        listed.id,
        %{"allowed_models" => ["plan-cloud/fast-model"]},
        listed.revision
      )

    {:ok, open} =
      Execution.create_project(%{
        slug: "plan-open-#{System.unique_integer([:positive])}",
        name: "Open"
      })

    %{listed: listed, open: open}
  end

  describe "cast/1" do
    test "takes a project by slug or id and backend/model names" do
      assert {:ok, %{"project" => "payments", "models" => ["a/b"]}} =
               ProjectModelsAdd.cast(%{"project" => "payments", "models" => ["a/b", "a/b"]})

      id = Ecto.UUID.generate()

      assert {:ok, %{"project" => ^id}} =
               ProjectModelsAdd.cast(%{"project_id" => id, "models" => ["a/b"]})

      assert {:error, _} = ProjectModelsAdd.cast(%{"project" => "p", "models" => ["no-slash"]})
      assert {:error, _} = ProjectModelsAdd.cast(%{"project" => "p", "models" => []})
      assert {:error, _} = ProjectModelsAdd.cast(%{"project" => "p"})
      assert {:error, _} = ProjectModelsAdd.cast(%{"project_id" => "nope", "models" => ["a/b"]})

      assert {:error, _} =
               ProjectModelsAdd.cast(%{
                 "project" => "p",
                 "models" => ["a/b"],
                 "profile_mode" => "build"
               })
    end
  end

  test "permitted?/2 needs an organization admin, without needing assurance", ctx do
    {:ok, params} =
      ProjectModelsAdd.cast(%{"project" => ctx.listed.slug, "models" => ["plan-cloud/big-model"]})

    for role <- ~w(owner operator),
        do: assert(ProjectModelsAdd.permitted?(unassured(role), params), role)

    for role <- ~w(project_admin member finance analyst),
        do: refute(ProjectModelsAdd.permitted?(unassured(role), params), role)
  end

  describe "describe/2" do
    test "shows the list before and after, the envelope consequence and the project's revision",
         ctx do
      {:ok, params} =
        ProjectModelsAdd.cast(%{
          "project" => ctx.listed.slug,
          "models" => ["plan-cloud/big-model"]
        })

      assert {:ok, row} = ProjectModelsAdd.describe(owner_scope(), params)
      assert row.before == "plan-cloud/fast-model"
      assert row.after == "plan-cloud/fast-model, plan-cloud/big-model"
      assert row.fence == ctx.listed.revision

      assert row.consequences == [
               "The project's keys may request the added models from their next request."
             ]
    end

    test "refuses a project that allows any model", ctx do
      {:ok, params} =
        ProjectModelsAdd.cast(%{"project" => ctx.open.slug, "models" => ["plan-cloud/big-model"]})

      assert {:error, message} = ProjectModelsAdd.describe(owner_scope(), params)
      assert message =~ "allows any model"
    end

    test "refuses a model no backend serves, or one already allowed", ctx do
      {:ok, params} =
        ProjectModelsAdd.cast(%{
          "project" => ctx.listed.slug,
          "models" => ["plan-cloud/imaginary"]
        })

      assert {:error, message} = ProjectModelsAdd.describe(owner_scope(), params)
      assert message =~ "plan-cloud/imaginary"

      {:ok, params} =
        ProjectModelsAdd.cast(%{
          "project" => ctx.listed.slug,
          "models" => ["plan-cloud/fast-model"]
        })

      assert {:error, message} = ProjectModelsAdd.describe(owner_scope(), params)
      assert message =~ "already allows"

      {:ok, params} =
        ProjectModelsAdd.cast(%{"project" => "no-such-project", "models" => ["a/b"]})

      assert {:error, _} = ProjectModelsAdd.describe(owner_scope(), params)
    end
  end

  describe "apply/3" do
    test "merges the models through the checked envelope write inside the plan's origin", ctx do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)

      {:ok, params} =
        ProjectModelsAdd.cast(%{
          "project_id" => ctx.listed.id,
          "models" => ["plan-cloud/big-model"]
        })

      {:ok, %{fence: fence}} = ProjectModelsAdd.describe(scope, params)
      plan = plan_fixture(owner)

      assert {:ok, %{summary: summary}} =
               Commands.with_origin(%{plan_id: plan.id, token_id: plan.token_id}, fn ->
                 checked(scope, fn -> ProjectModelsAdd.apply(scope, params, fence) end)
               end)

      assert summary =~ "plan-cloud/big-model"
      project = Repo.get!(Project, ctx.listed.id)
      assert project.allowed_models == ["plan-cloud/fast-model", "plan-cloud/big-model"]
      assert project.revision > fence
    end

    test "is refused without fresh assurance", ctx do
      owner = user_fixture(%{role: "owner"})

      {:ok, params} =
        ProjectModelsAdd.cast(%{
          "project" => ctx.listed.slug,
          "models" => ["plan-cloud/big-model"]
        })

      {:ok, %{fence: fence}} = ProjectModelsAdd.describe(Scope.for_user(owner), params)
      token_scope = %{Scope.for_user(owner) | auth_session_id: nil}

      assert {:error, message} =
               checked(token_scope, fn -> ProjectModelsAdd.apply(token_scope, params, fence) end)

      assert message =~ "sign-in"
      assert Repo.get!(Project, ctx.listed.id).allowed_models == ["plan-cloud/fast-model"]
    end

    test "is refused when the envelope changed after the plan was described", ctx do
      scope = owner_scope()

      {:ok, params} =
        ProjectModelsAdd.cast(%{
          "project" => ctx.listed.slug,
          "models" => ["plan-cloud/big-model"]
        })

      {:ok, %{fence: fence}} = ProjectModelsAdd.describe(scope, params)

      {:ok, _} =
        Execution.update_envelope(scope, ctx.listed.id, %{"credential_rpm_limit" => 5}, fence)

      assert {:error, message} =
               checked(scope, fn -> ProjectModelsAdd.apply(scope, params, fence) end)

      assert message =~ "changed after this plan was made"
      assert Repo.get!(Project, ctx.listed.id).allowed_models == ["plan-cloud/fast-model"]
    end
  end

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
      operations: [%{"kind" => "project.models.add"}],
      digest: "digest",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    })
  end
end
