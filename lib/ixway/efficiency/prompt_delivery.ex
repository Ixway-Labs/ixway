defmodule Ixway.Efficiency.PromptDelivery do
  @moduledoc """
  User-initiated improvement prompt previews (ADR-0205, ADR-0305).

  Library templates require a current authenticated caller. Populated prompts
  additionally require current finding access. A prompt filled in from the
  caller's own work needs nothing more: the recommendation is held for them, or
  the finding is on their personal key. Any other prompt also needs
  aggregate-export permission for its project. Authority is captured before
  selection and checked again at delivery. Only the renderer's explicit metadata projection is exported;
  captured content and derived narratives are never included or persisted.
  """
  import Ecto.Query

  alias Ixway.{Access, Efficiency, Repo}
  alias Ixway.Efficiency.{Catalog, Finding, Issue, Prompts}
  alias Ixway.Efficiency.Scope, as: Visibility
  alias Ixway.Query.Scope

  @doc "Prepares a template or an authorized improvement prompt for the caller to review."
  @spec preview(term(), :type | :issue | :finding, String.t()) ::
          {:ok, map()} | {:error, atom()}
  def preview(caller, kind, id)
      when kind in [:type, :issue, :finding] and is_binary(id) and byte_size(id) in 1..200 do
    scope = caller |> Access.current() |> Scope.for_caller()

    if is_nil(scope.caller),
      do: {:error, :forbidden},
      else: prepare(scope, kind, id)
  end

  def preview(_caller, _kind, _id), do: {:error, :invalid_target}

  defp prepare(scope, :type, id) do
    with {:ok, definition} <- definition(scope.caller, id, nil) do
      Efficiency.deliver(scope, {:ok, Prompts.for_definition(definition)})
    end
  end

  defp prepare(scope, kind, id) do
    case fetch(scope.caller, kind, id) do
      {:ok, detail} ->
        row = Map.fetch!(detail, kind)
        result = populated(scope, kind, detail, row)

        Access.audit(
          scope.caller,
          if(own?(scope.caller, kind, id), do: :efficiency_self_export, else: :export_aggregate),
          id,
          if(match?({:ok, _}, result), do: :allowed, else: :denied),
          %{project_id: row.project_id, reason: "efficiency_improvement_prompt"}
        )

        with :ok <- authorize(scope, kind, row), do: result

      {:error, _} = error ->
        Access.audit(scope.caller, :export_aggregate, id, :denied, %{
          reason: "efficiency_improvement_prompt"
        })

        error
    end
  end

  defp populated(scope, kind, detail, row) do
    with :ok <- authorize(scope, kind, row),
         true <- retained?(kind, detail),
         {:ok, definition} <- definition(scope.caller, row.type_id, Map.get(row, :type_version)) do
      detail = Map.put(detail, :snapshot_at, DateTime.utc_now())

      prompt =
        case kind do
          :issue -> Prompts.for_issue(definition, detail)
          :finding -> Prompts.for_finding(definition, detail)
        end

      with :ok <- authorize(scope, kind, row), do: {:ok, prompt}
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp authorize(scope, kind, row) do
    if Scope.current?(scope) and
         (own?(scope.caller, kind, row.id) or
            Access.allowed?(scope.caller, :export_aggregate, row.project_id)),
       do: :ok,
       else: {:error, :forbidden}
  end

  # Custody read from the stored row, never from what a detail displays.
  # `own_key?/2` also answers for people who can read the whole project.
  defp own?(caller, :finding, id) do
    key_id = Repo.one(from f in Finding, where: f.id == ^id, select: f.virtual_key_id)
    not is_nil(key_id) and Visibility.own_key?(caller, key_id)
  end

  defp own?(%{actor_type: :human, actor_id: actor_id}, :issue, id) when is_binary(actor_id) do
    Repo.exists?(
      from i in Issue,
        where: i.id == ^id,
        where: i.scope_kind == "individual" and i.scope_subject_id == ^actor_id
    )
  end

  defp own?(_caller, _kind, _id), do: false

  defp retained?(:issue, detail), do: positive_requests?(detail.issue)

  defp retained?(:finding, detail),
    do: positive_requests?(detail.finding) and detail.occurrences != []

  defp positive_requests?(row) do
    count = row.metrics["distinct_requests"]
    is_integer(count) and count > 0
  end

  defp fetch(caller, :issue, id), do: Efficiency.issue(caller, id)
  defp fetch(caller, :finding, id), do: Efficiency.get(caller, id)

  # A finding cites the type version it was established under, which may be
  # from an earlier catalog release than the library shows.
  defp definition(caller, id, version) do
    with {:ok, _current} <- Efficiency.library(caller) do
      case Catalog.definition(id, version) do
        nil -> {:error, :not_found}
        definition -> {:ok, definition}
      end
    end
  end
end
