defmodule Ixway.Efficiency.PromptDelivery do
  @moduledoc """
  User-initiated improvement prompt previews (ADR-0205).

  Library templates require a current authenticated caller. Populated prompts
  additionally require current finding access and aggregate-export permission
  for their project. Authority is captured before selection and checked again
  at delivery. Only the renderer's explicit metadata projection is exported;
  captured content and derived narratives are never included or persisted.
  """
  alias Ixway.{Access, Efficiency}
  alias Ixway.Efficiency.{Catalog, Prompts}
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
          :export_aggregate,
          id,
          if(match?({:ok, _}, result), do: :allowed, else: :denied),
          %{project_id: row.project_id, reason: "efficiency_improvement_prompt"}
        )

        with :ok <- authorize_export(scope, row.project_id), do: result

      {:error, _} = error ->
        Access.audit(scope.caller, :export_aggregate, id, :denied, %{
          reason: "efficiency_improvement_prompt"
        })

        error
    end
  end

  defp populated(scope, kind, detail, row) do
    with :ok <- authorize_export(scope, row.project_id),
         true <- retained?(kind, detail),
         {:ok, definition} <- definition(scope.caller, row.type_id, Map.get(row, :type_version)) do
      detail = Map.put(detail, :snapshot_at, DateTime.utc_now())

      prompt =
        case kind do
          :issue -> Prompts.for_issue(definition, detail)
          :finding -> Prompts.for_finding(definition, detail)
        end

      with :ok <- authorize_export(scope, row.project_id), do: {:ok, prompt}
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp authorize_export(scope, project_id) do
    if Scope.current?(scope) and
         Access.authorize(scope.caller, :export_aggregate, project_id) == :ok,
       do: :ok,
       else: {:error, :forbidden}
  end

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
