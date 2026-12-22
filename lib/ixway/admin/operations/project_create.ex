defmodule Ixway.Admin.Operations.ProjectCreate do
  @moduledoc """
  Create a project with a name and slug.

  Tier 1. See `Ixway.Admin.Operation`.

  The write is `Ixway.Execution.create_project/2`, the one Settings ›
  Access › Projects' New project dialog calls: it re-checks `operator_manage`
  with assurance. The fence is that the address was free when the plan was
  described; the projects' unique address index enforces it at apply, and a
  taken address is refused in the dialog's own words
  (`Ixway.Execution.ProjectPresentation`).
  """
  @behaviour Ixway.Admin.Operation

  import Ecto.Query, only: [from: 2]

  alias Ecto.Changeset
  alias Ixway.{Access, Execution, Repo}
  alias Ixway.Execution.{Project, ProjectPresentation}
  alias Ixway.Operator.Refusal

  @fence %{"slug_free" => true}

  @impl true
  def kind, do: "project.create"

  @impl true
  def tier, do: 1

  @impl true
  def summary,
    do:
      ~s|Create a project: {"name"}, and optionally {"slug"}, its address (lowercase letters, | <>
        "digits and hyphens); the address defaults to one made from the name."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string", "minLength" => 1, "maxLength" => 120},
        "slug" => %{"type" => "string", "maxLength" => 64, "pattern" => "^[a-z0-9][a-z0-9-]*$"}
      },
      "required" => ["name"],
      "additionalProperties" => false
    }

  @impl true
  def cast(%{"name" => name} = args) when is_binary(name) do
    with :ok <- known_keys(args),
         {:ok, slug} <- slug(args, String.trim(name)) do
      attrs = %{"name" => String.trim(name), "slug" => slug}

      case Project.changeset(%Project{}, attrs) do
        %Changeset{valid?: true} ->
          {:ok, attrs}

        changeset ->
          {:error, Enum.join(ProjectPresentation.error_sentences(changeset.errors), " ")}
      end
    end
  end

  def cast(_args), do: {:error, "Name the project as \"name\"."}

  defp known_keys(args) do
    case Map.keys(args) -- ~w(name slug) do
      [] -> :ok
      extra -> {:error, "Unknown arguments: #{Enum.join(Enum.sort(extra), ", ")}."}
    end
  end

  defp slug(%{"slug" => slug}, _name) when is_binary(slug), do: {:ok, String.trim(slug)}
  defp slug(%{"slug" => _not_text}, _name), do: {:error, "\"slug\" must be text."}

  defp slug(_args, name) do
    case ProjectPresentation.slug(name) do
      "" -> {:error, "The name makes no address; pass a \"slug\"."}
      slug -> {:ok, slug}
    end
  end

  @impl true
  def permitted?(scope, _params), do: Access.permitted_for?(scope, :operator_manage, nil)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def describe(_scope, %{"name" => name, "slug" => slug}) do
    if taken?(slug) do
      {:error, "That address is taken by another project: #{slug}."}
    else
      {:ok,
       %{
         label: "Create project",
         target: "project #{slug}",
         before: "—",
         after: "#{name} (#{slug})",
         consequences: ProjectPresentation.create_consequences(),
         fence: @fence,
         egress: []
       }}
    end
  end

  def describe(_scope, _params), do: {:error, "Name the project as \"name\"."}

  defp taken?(slug), do: Repo.exists?(from p in Project, where: p.slug == ^slug)

  @impl true
  def apply(scope, %{"name" => name, "slug" => slug}, @fence) do
    if taken?(slug),
      do:
        {:error,
         "The address #{slug} was taken after this plan was made; propose the plan again."},
      else: create(scope, name, slug)
  end

  def apply(_scope, _params, _fence),
    do: {:error, "The plan's fence does not match this operation."}

  defp create(scope, name, slug) do
    case Execution.create_project(scope, %{"name" => name, "slug" => slug}) do
      {:ok, %Project{} = project} ->
        {:ok, %{summary: "Created project #{project.name} (#{project.slug})"}}

      {:error, %Changeset{} = changeset} ->
        {:error,
         "Project #{slug} was not created: " <>
           Enum.join(ProjectPresentation.error_sentences(changeset.errors), " ")}

      {:error, reason} ->
        {:error, "Project #{slug} was not created: #{Refusal.sentence(reason)}."}
    end
  end
end
