defmodule Ixway.Admin.Operations.ModelsEnable do
  @moduledoc """
  Enable catalogue models on a provider.

  Tier 1. See `Ixway.Admin.Operation`.

  Candidates are the models the provider lists in the bundled catalogue that
  the backend does not serve yet (`Ixway.Operator.GatewayChanges.enable_candidates/2`).
  Live discovery is not offered: it calls the provider with its credential,
  which needs authority a token cannot hold. The fence maps each model to
  the review revision the Providers & Models page stages against, and the
  write is `GatewayChanges.enable_models/5`, the page's own checked path.
  `class` declares a quality class for each model, as Model specs does, so
  a routing profile can list them.

  It is described against the topology the plan's earlier operations leave
  (`describe/3`), so it can enable models on a provider a `provider.add`
  earlier in the same plan connects; `topology/2` lets later operations see
  the models it enables.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Admin.Operations
  alias Ixway.Operator.{GatewayChanges, GatewayEditor}

  @max_models 100
  @classes ~w(light standard frontier)

  @impl true
  def kind, do: "models.enable"

  @impl true
  def tier, do: 1

  @impl true
  def summary,
    do: "Enable exact catalogue models on an existing provider so clients can request them there."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["backend", "models"],
      "properties" => %{
        "backend" => %{"type" => "string", "description" => "The provider's backend ID."},
        "models" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "minItems" => 1,
          "maxItems" => @max_models,
          "description" => "Exact model IDs from the provider's catalogue."
        },
        "class" => %{
          "type" => "string",
          "enum" => @classes,
          "description" =>
            "Quality class to declare for each model, so routing profiles can use them."
        }
      }
    }
  end

  @impl true
  def cast(%{"backend" => backend, "models" => models} = args)
      when is_binary(backend) and backend != "" and is_list(models) do
    cond do
      problem = args_problem(args) ->
        {:error, problem}

      models == [] or length(models) > @max_models ->
        {:error, "Name between 1 and #{@max_models} models."}

      problem = model_problem(models) ->
        {:error, problem}

      true ->
        {:ok,
         %{"backend" => backend, "models" => models |> Enum.uniq() |> Enum.sort()}
         |> Map.merge(Map.take(args, ["class"]))}
    end
  end

  def cast(_args), do: {:error, "Pass backend (an ID) and models (a list of model IDs)."}

  defp args_problem(args) do
    cond do
      Map.keys(args) -- ["backend", "models", "class"] != [] ->
        "Pass only backend, models and class."

      Map.has_key?(args, "class") and args["class"] not in @classes ->
        "Give class as light, standard or frontier."

      true ->
        nil
    end
  end

  defp model_problem(models) do
    cond do
      not Enum.all?(models, &(is_binary(&1) and &1 != "")) -> "Give each model as its exact ID."
      Enum.any?(models, &String.contains?(&1, "*")) -> "Name exact model IDs, not a wildcard."
      true -> nil
    end
  end

  @impl true
  def permitted?(scope, _params), do: GatewayChanges.permitted?(scope)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(_scope, %{"backend" => backend, "models" => models} = params, prior) do
    document = Operations.planned_topology(prior)

    with {:ok, fence} <- GatewayChanges.check_enable(document, backend, models) do
      {:ok,
       %{
         label: "Enable models",
         target: backend,
         before: "off: " <> Enum.join(models, ", "),
         after: "on: " <> Enum.join(models, ", ") <> class_text(params["class"]),
         consequences: GatewayChanges.model_consequences(changes(params), %{"enabled" => false}),
         fence: fence,
         egress: []
       }}
    end
  end

  @impl true
  def topology(document, %{"backend" => backend, "models" => models} = params),
    do:
      GatewayEditor.save_model_specs(
        document,
        GatewayChanges.enable_specs(backend, models, params["class"])
      )

  defp changes(%{"class" => class}), do: %{"enabled" => true, "class" => class}
  defp changes(_params), do: %{"enabled" => true}

  defp class_text(nil), do: ""
  defp class_text(class), do: " (" <> String.capitalize(class) <> ")"

  @impl true
  def apply(scope, %{"backend" => backend, "models" => models} = params, fence)
      when is_map(fence) do
    case GatewayChanges.enable_models(scope, backend, models, fence, class: params["class"]) do
      {:ok, _document} ->
        {:ok, %{summary: "Enabled #{Enum.join(models, ", ")} on #{backend}."}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}
end
