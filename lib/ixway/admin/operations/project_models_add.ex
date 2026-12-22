defmodule Ixway.Admin.Operations.ProjectModelsAdd do
  @moduledoc """
  Add models to a project's envelope (allowed models).

  Tier 1. See `Ixway.Admin.Operation`.

  The write is `Ixway.Execution.update_envelope/4` with only
  `allowed_models`, the one Settings › Access › Projects' review saves: it
  re-checks `operator_manage` with assurance and fences on the project's
  revision. A project whose envelope allows any model is refused, because
  adding to it would narrow it. Each model must be one a configured backend
  serves now, named `backend/model` as `Ixway.Execution.ProjectPresentation.served_models/0`
  lists it.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.{Access, Execution, Repo}
  alias Ixway.Admin.Operations.PlannedProject
  alias Ixway.Execution.{Project, ProjectPresentation}
  alias Ixway.Operator.Refusal

  @max_models 100

  @impl true
  def kind, do: "project.models.add"

  @impl true
  def tier, do: 1

  @impl true
  def summary,
    do:
      ~s(Add served models to a project's allowed list: {"project": slug or id, "models": ) <>
        ~s(["backend/model", …]}. A project that allows any model already allows them.)

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "project" => %{"type" => "string", "description" => "The project's slug or id."},
        "project_id" => %{"type" => "string", "description" => "The project's id."},
        "models" => %{
          "type" => "array",
          "items" => %{"type" => "string", "pattern" => "^[^/]+/.+$"},
          "minItems" => 1,
          "maxItems" => @max_models,
          "uniqueItems" => true
        }
      },
      "required" => ["models"],
      "additionalProperties" => false
    }

  @impl true
  def cast(args) when is_map(args) do
    with :ok <- known_keys(args),
         {:ok, project} <- project_ref(args),
         {:ok, models} <- models(args["models"]) do
      {:ok, %{"project" => project, "models" => models}}
    end
  end

  def cast(_args), do: {:error, "Pass \"project\" and \"models\"."}

  defp known_keys(args) do
    case Map.keys(args) -- ~w(project project_id models) do
      [] -> :ok
      extra -> {:error, "Unknown arguments: #{Enum.join(Enum.sort(extra), ", ")}."}
    end
  end

  defp project_ref(%{"project" => _, "project_id" => _}),
    do: {:error, "Pass \"project\" or \"project_id\", not both."}

  defp project_ref(%{"project_id" => id}) when is_binary(id) do
    case uuid(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, "\"project_id\" is not a project id."}
    end
  end

  defp project_ref(%{"project" => ref}) when is_binary(ref) and ref != "",
    do: {:ok, String.trim(ref)}

  defp project_ref(_args), do: {:error, "Name the project as \"project\" (its slug or id)."}

  defp models(models) when is_list(models) and models != [] and length(models) <= @max_models do
    if Enum.all?(models, &model_name?/1),
      do: {:ok, models |> Enum.map(&String.trim/1) |> Enum.uniq()},
      else: {:error, "Name each model as backend/model."}
  end

  defp models(_models),
    do: {:error, "Pass \"models\": a list of 1 to #{@max_models} backend/model names."}

  defp model_name?(model) when is_binary(model),
    do:
      match?(
        [backend, name] when backend != "" and name != "",
        String.split(String.trim(model), "/", parts: 2)
      )

  defp model_name?(_model), do: false

  @impl true
  def permitted?(scope, _params), do: Access.permitted_for?(scope, :operator_manage, nil)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  # A project that a `project.create` earlier in the plan creates allows any
  # model, as every new project does, so `merge/2` refuses it in the same
  # words as an existing one: there is no list to add to.
  @impl true
  def describe(_scope, %{"project" => ref, "models" => models}, prior) do
    with {:ok, project} <- fetch_or_planned(ref, prior),
         {:ok, merged} <- merge(project, models) do
      {:ok,
       %{
         label: "Add models to envelope",
         target: "project #{project.slug}",
         before: ProjectPresentation.models_text(project.allowed_models),
         after: ProjectPresentation.models_text(merged),
         consequences:
           ProjectPresentation.consequences(
             :envelope,
             :allowed_models,
             project.allowed_models,
             merged
           ),
         fence: project.revision,
         egress: []
       }}
    end
  end

  def describe(_scope, _params, _prior), do: {:error, "Pass \"project\" and \"models\"."}

  defp fetch_or_planned(ref, prior) do
    with {:error, message} <- fetch(ref) do
      case PlannedProject.planned(prior, ref) do
        %Project{} = planned -> {:ok, planned}
        nil -> {:error, message}
      end
    end
  end

  defp fetch(ref) do
    project =
      case uuid(ref) do
        {:ok, id} -> Repo.get(Project, id)
        :error -> Repo.get_by(Project, slug: ref)
      end

    case project do
      %Project{status: "active"} = project -> {:ok, project}
      %Project{} -> {:error, "Project #{ref} is disabled."}
      nil -> {:error, "There is no project #{ref}."}
    end
  end

  # Only the 36-character text form: `Ecto.UUID.cast/1` also takes any
  # 16-byte binary, which a slug can be.
  defp uuid(text) when byte_size(text) == 36, do: Ecto.UUID.cast(text)
  defp uuid(_text), do: :error

  defp merge(%Project{allowed_models: nil} = project, _models),
    do:
      {:error,
       "Project #{project.slug} allows any model, so adding models would not widen it. " <>
         "Narrow its envelope in Settings first if you want a list."}

  defp merge(%Project{allowed_models: allowed} = project, models) do
    served = MapSet.new(ProjectPresentation.served_models(), fn {_label, key} -> key end)

    cond do
      (unserved = Enum.reject(models, &MapSet.member?(served, &1))) != [] ->
        {:error, "Not served by any configured backend: #{Enum.join(unserved, ", ")}."}

      (present = Enum.filter(models, &(&1 in allowed))) != [] ->
        {:error, "Project #{project.slug} already allows #{Enum.join(present, ", ")}."}

      true ->
        {:ok, allowed ++ models}
    end
  end

  @impl true
  def apply(scope, %{"project" => ref, "models" => models}, fence) when is_integer(fence) do
    with {:ok, project} <- fetch(ref),
         :ok <- fenced(project, fence),
         {:ok, merged} <- merge(project, models) do
      case Execution.update_envelope(scope, project.id, %{"allowed_models" => merged}, fence) do
        {:ok, %Project{} = updated} ->
          {:ok,
           %{
             summary:
               "Project #{updated.slug} now allows #{ProjectPresentation.models_text(updated.allowed_models)}"
           }}

        {:error, :stale_version} ->
          stale(project)

        {:error, %Ecto.Changeset{} = changeset} ->
          {:error, "Project #{project.slug} was not changed: #{Refusal.sentence(changeset)}."}

        {:error, reason} ->
          {:error, "Project #{project.slug} was not changed: #{Refusal.sentence(reason)}."}
      end
    end
  end

  def apply(_scope, _params, _fence), do: {:error, "The plan's fence is not a project revision."}

  defp fenced(%Project{revision: fence}, fence), do: :ok
  defp fenced(project, _fence), do: stale(project)

  defp stale(project),
    do:
      {:error,
       "Project #{project.slug}'s envelope changed after this plan was made; propose the plan again."}
end
