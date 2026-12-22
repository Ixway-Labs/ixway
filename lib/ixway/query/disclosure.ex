defmodule Ixway.Query.Disclosure do
  @moduledoc """
  Disclosure checks before SQL, including dimensions used only in filters.
  Aggregate readers may use operational numeric/model/time dimensions, but
  cannot select, group, filter or join through people, free text or identifiers.
  """
  alias Ixway.Query.{Filter, Model, Problem, Scope, Spec}

  @aggregate_entities [:requests, :spend]
  @aggregate_fields ~w(time project model dialect stream status outcome http_status interrupted unpriced cost_usd total_input_tokens cache_miss_class prefix_break shape_arm shape_outcome policy_source cost_provenance baseline_model baseline_unpriced prompt_cache_arm prompt_cache_outcome routing_via dimension request_class served_model served_source served_service_tier)a

  @doc "Validates the requested entity and every referenced dimension against the reader's disclosure limits."
  @spec check(spec :: Spec.t(), scope :: Scope.t()) :: :ok | {:error, [Problem.t()]}
  def check(_spec, %Scope{system: true}), do: :ok

  def check(%Spec{} = spec, %Scope{} = scope) do
    fields = fields(spec)

    # An organization-wide entity the caller's role admits (`Scope`'s
    # `org_entities`, the price table) holds no person, content or project
    # rows, so the project, people and aggregate rules have nothing to guard.
    if spec.from in scope.org_entities do
      :ok
    else
      check_fields(spec, scope, fields)
    end
  end

  defp check_fields(spec, scope, fields) do
    if scope.projects == [] or self_entity_denied?(spec, scope) or
         fields_denied?(spec, scope, fields) or aggregate_denied?(spec, scope, fields),
       do: denied(),
       else: :ok
  end

  defp self_entity_denied?(spec, scope),
    do:
      not is_nil(scope.self_owner) and scope.aggregate_projects == [] and
        spec.from not in [:requests, :keys]

  defp fields_denied?(spec, scope, fields) do
    (not scope.people and Enum.any?(fields, &String.contains?(Atom.to_string(&1), "."))) or
      (not scope.content and Enum.any?(fields, &prose?(spec.from, &1)))
  end

  defp aggregate_denied?(_spec, %{people: true}, _fields), do: false

  defp aggregate_denied?(_spec, %{self_owner: owner, aggregate_projects: []}, _fields)
       when not is_nil(owner), do: false

  defp aggregate_denied?(spec, _scope, fields),
    do:
      spec.from not in @aggregate_entities or spec.aggregate == [] or
        Enum.any?(fields, &(&1 not in @aggregate_fields))

  @doc "Collects filter, group and raw ordering dimensions that need disclosure checks."
  @spec fields(spec :: Spec.t()) :: [atom()]
  def fields(%Spec{} = spec) do
    Filter.fields(spec.filter) ++
      Enum.flat_map(spec.group_by, fn
        {:time, _} -> [:time]
        name -> [name]
      end) ++ order_fields(spec)
  end

  defp order_fields(%Spec{aggregate: [], group_by: [], from: entity, order_by: order}),
    do:
      Enum.flat_map(order, fn {name, _} ->
        case Model.resolve_field(entity, name) do
          nil -> []
          field -> [field.name]
        end
      end)

  defp order_fields(_), do: []

  @content_fields ~w(work_project work_repository work_workspace purpose summary narrative description keyword keywords primary_activity primary_domain activity domain archetype repository locator path title feedback notes recurrence tool tool_name workspace branch value_text uri label node)a
  @doc """
  The fields `query.prose_visible` hides: `:prose`-typed ones. One predicate for
  the published model (`Query.describe/1`) and the planner's filter/group/order check.
  """
  @spec prose_typed?(field :: map() | nil) :: boolean()
  def prose_typed?(%{type: :prose}), do: true
  def prose_typed?(_), do: false

  @doc "Checks the model field's content restrictions, including fields reached through joins."
  @spec prose?(entity :: Model.entity(), name :: atom()) :: boolean()
  def prose?(entity, name), do: content_field?(Model.field(entity, name))

  @doc "Identifies fields that can expose free text or captured content."
  @spec content_field?(field :: map() | nil) :: boolean()
  def content_field?(%{type: :prose}), do: true

  def content_field?(%{control: :text, entity: entity})
      when entity in [:runs, :spans, :outcomes, :artifacts, :feedback], do: true

  def content_field?(%{name: name}),
    do:
      (name |> Atom.to_string() |> String.split(".") |> List.last()) in Enum.map(
        @content_fields,
        &Atom.to_string/1
      )

  def content_field?(_), do: false

  @doc "Returns the same disclosure error for all out-of-scope query dimensions."
  @spec denied() :: {:error, [Problem.t()]}
  def denied,
    do: {:error, [Problem.new("scope", "This query is outside your permitted disclosure.")]}

  @doc "Fields the current caller may discover in the query builder."
  @spec visible_field?(field :: map() | nil, scope :: Scope.t()) :: boolean()
  def visible_field?(field, %Scope{system: true}), do: not is_nil(field)

  def visible_field?(field, %Scope{content: false} = scope) do
    not content_field?(field) and disclosed_field?(field, scope)
  end

  def visible_field?(field, scope), do: disclosed_field?(field, scope)

  defp disclosed_field?(field, %Scope{people: true}), do: not is_nil(field)

  defp disclosed_field?(field, %Scope{self_owner: owner, aggregate_projects: []})
       when not is_nil(owner),
       do: not is_nil(field)

  defp disclosed_field?(%{name: name}, _scope), do: name in @aggregate_fields

  @doc "Published entities admitted by the current scope and individual-disclosure policy."
  @spec discoverable_entities(scope :: Scope.t(), gate :: Ixway.Org.Gate.t()) :: [Model.entity()]
  def discoverable_entities(scope, gate) do
    Enum.filter(Model.published(), fn entity ->
      (entity != :principals or gate.individual_level) and visible_entity?(entity, scope)
    end)
  end

  @doc "Checks whether the reader's population permits discovery of this entity."
  @spec visible_entity?(entity :: Model.entity(), scope :: Scope.t()) :: boolean()
  def visible_entity?(_entity, %Scope{system: true}), do: true

  def visible_entity?(entity, %Scope{self_owner: owner, aggregate_projects: []})
      when not is_nil(owner),
      do: entity in [:requests, :keys]

  def visible_entity?(_entity, %Scope{people: true}), do: true
  def visible_entity?(entity, _scope), do: entity in @aggregate_entities
end
