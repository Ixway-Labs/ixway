defmodule Ixway.Admin.Operations.PlannedProject do
  @moduledoc """
  A project that a `project.create` earlier in the same plan will create,
  for the project-bound operations that name it (`key.create`,
  `harness.bundle.create`, `project.models.add`, `routing.policy.default`).

  At describe time the project does not exist, so those operations describe
  against `planned/2`: a `%Project{}` with the schema's defaults and the
  planned name and slug, but no id, exactly the row `Ixway.Execution.create_project/2`
  inserts. Their fence carries `"created_in_plan" => slug` in place of a
  revision the project does not have yet.

  At apply, the plan has already run that `project.create` in the same
  transaction. `created_here?/1` confirms the project now named by the slug
  is the one this plan created: its `"created"` change-log row
  (`Ixway.Changes`) carries the running plan's id
  (`Ixway.Commands.plan_id/0`). A project created by anyone else, or by
  another plan, is refused rather than written into.

  Only someone who could create the project can plan into it before it
  exists: the person must hold `operator_manage` (`authorized?/1`), which
  also holds every project action in every project. A token narrowed to some
  projects never gets here: `project.create` is organization-wide, so
  `Ixway.Admin.Plans` refuses it for such a token, and a slug that names no
  project resolves to nothing that token covers.
  """

  import Ecto.Query, only: [from: 2]

  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Changes.Change
  alias Ixway.Execution.Project

  @doc """
  The project a `project.create` among `prior` creates under `ref` (its slug,
  or its name when `by_name?`), as `%Project{}` with schema defaults and no
  id; nil when none does.
  """
  @spec planned(prior :: [map()], ref :: String.t(), by_name? :: boolean()) :: Project.t() | nil
  def planned(prior, ref, by_name? \\ false) when is_list(prior) and is_binary(ref) do
    prior
    |> Enum.filter(&match?(%{"kind" => "project.create"}, &1))
    |> Enum.map(& &1["params"])
    |> Enum.find(&(&1["slug"] == ref or (by_name? and &1["name"] == ref)))
    |> case do
      %{"name" => name, "slug" => slug} -> %Project{name: name, slug: slug}
      nil -> nil
    end
  end

  @doc """
  Whether `scope` may plan into a project that does not exist yet: only a
  person who may create projects (`operator_manage`), so the narrower
  per-project grants never reach a project before it has grants.
  """
  @spec authorized?(scope :: Scope.t()) :: boolean()
  def authorized?(scope), do: Access.permitted_for?(scope, :operator_manage, nil)

  @doc "The fence of an operation described against a project created earlier in its plan."
  @spec fence(project :: Project.t()) :: %{String.t() => String.t()}
  def fence(%Project{slug: slug}), do: %{"created_in_plan" => slug}

  @doc """
  Whether `project` was created by the plan now applying: its `"created"`
  change-log row carries the running plan's id. False outside a plan.
  """
  @spec created_here?(project :: Project.t()) :: boolean()
  def created_here?(%Project{id: id}) when is_binary(id) do
    case Commands.plan_id() do
      nil ->
        false

      plan_id ->
        Repo.exists?(
          from c in Change,
            where:
              c.subject_type == "project" and c.subject_id == ^id and c.action == "created" and
                c.plan_id == ^plan_id
        )
    end
  end

  def created_here?(_project), do: false

  @doc """
  At apply: `:ok` when `project` carries `fence`'s slug and this plan created
  it, otherwise a sentence saying the plan cannot write into it.
  """
  @spec check(project :: Project.t(), fence :: map()) :: :ok | {:error, String.t()}
  def check(%Project{slug: slug} = project, %{"created_in_plan" => slug}) do
    if created_here?(project),
      do: :ok,
      else: refused(slug)
  end

  def check(_project, %{"created_in_plan" => slug}), do: refused(slug)

  defp refused(slug),
    do:
      {:error,
       "Project #{slug} was not created by this plan, so this change, described for the " <>
         "project the plan creates, was not made; propose the plan again."}
end
