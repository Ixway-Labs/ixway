defmodule Ixway.Query do
  @moduledoc """
  The query surface (ADR-0068): a published semantic model over read-only
  `ixq_*` views, a structured spec as the canonical question, and execution
  on `Ixway.QueryRepo` under a caller's `Ixway.Query.Scope`.

  `describe/0` is the document the explorer's builder and Ask's tool schema
  read; `run/2` is the one way a question becomes an answer — parse
  (`Ixway.Query.Spec`), plan (`Ixway.Query.Planner`, which injects the
  scope's predicate), execute (`Ixway.Query.Executor`, bounded), present
  (`Ixway.Query.Presenter`). Effective read policy is resolved from the
  primary control store before execution and checked again before delivery;
  analytics execute only on the separate read-only query pool.

  This module never calls `Ixway.Repo` directly (`.reach.exs`). Current
  authority and policy use their owning contexts; saved-query writes live
  in `Ixway.SavedQueries`.
  """

  alias Ixway.Query.{
    Disclosure,
    Executor,
    Model,
    Planner,
    Presenter,
    Problem,
    ReadPolicy,
    Roster,
    Scope,
    Spec,
    UnitScope,
    Viz
  }

  alias Ixway.Query.Presenter.Result

  @type error :: {:invalid, [Problem.t()]} | :busy | :timeout | :disabled | {:error, term()}

  @doc """
  The published model, with the content policy applied and every option
  list resolved: the JSON-serialisable map a client plans against.
  """
  @spec describe() :: map()
  def describe do
    policy = ReadPolicy.current()
    prose_visible = policy["query.prose_visible"]
    gate = ReadPolicy.gate(policy)
    model = Model.describe()

    entities =
      model.entities
      |> Enum.reject(&(&1.name == :principals and not gate.individual_level))
      |> Enum.map(fn entity ->
        dimensions =
          entity.dimensions
          |> Enum.reject(
            &((Disclosure.prose_typed?(&1) and not prose_visible) or
                (&1.name == :principal and not gate.individual_level))
          )
          |> Enum.map(fn dim ->
            Map.update!(dim, :options, &(&1 || Model.options(Model.field(entity.name, dim.name))))
          end)

        Map.put(entity, :dimensions, dimensions)
      end)

    model
    |> Map.put(:entities, entities)
    |> Map.put(:limits, limits(policy))
  end

  @doc "The discoverable model under a caller's disclosure; options never read another population."
  @spec describe(scope :: Scope.t()) :: map()
  def describe(%Scope{system: true}), do: describe()

  def describe(%Scope{} = scope) do
    scope = Scope.refresh(scope)
    model = Model.describe()
    policy = scope.read_policy || ReadPolicy.current()
    gate = ReadPolicy.gate(policy)
    prose_visible = policy["query.prose_visible"]

    published = Disclosure.discoverable_entities(scope, gate)

    entities =
      model.entities
      |> Enum.filter(&(&1.name in published))
      |> Enum.map(fn entity ->
        dimensions =
          entity.dimensions
          |> Enum.reject(
            &((Disclosure.prose_typed?(&1) and not prose_visible) or
                (&1.name == :principal and not gate.individual_level))
          )
          |> Enum.filter(&Disclosure.visible_field?(Model.field(entity.name, &1.name), scope))
          |> Enum.map(&Map.put(&1, :options, scoped_options(Model.field(entity.name, &1.name))))

        entity |> Map.put(:dimensions, dimensions) |> scoped_description()
      end)

    model
    |> Map.put(:entities, entities)
    |> Map.put(:limits, limits(policy))
  end

  defp limits(policy) do
    %{
      row_cap: policy["query.row_cap"],
      max_window_days: policy["query.max_window_days"],
      rollup_max_window_days:
        max(policy["query.max_window_days"], Planner.rollup_max_window_days()),
      window_cap_note:
        "Entities read from raw rows (rollup_served: false) are capped at max_window_days; " <>
          "entities every measure of which is read from a rollup (rollup_served: true) " <>
          "may span rollup_max_window_days.",
      last_presets: Spec.last_presets()
    }
  end

  defp scoped_options(%{options: {:static, values}}), do: values
  defp scoped_options(_field), do: nil

  defp scoped_description(%{name: :spend} = entity),
    do:
      Map.update!(
        entity,
        :description,
        &(&1 <>
            " Project scopes support only proven key-partition rollups " <>
            "(group or filter by project). Use requests for spend by model, backend or person.")
      )

  defp scoped_description(entity), do: entity

  @doc """
  Answers a spec — a `%Spec{}` or its wire map — under a scope. Options:
  `now`, `statement_timeout_ms`, and `prose_chars` (the length a prose
  cell is cut to; `:infinity` for a fixed-spec caller that reads a
  narrative whole).
  """
  @spec run(spec :: Spec.t() | map(), scope :: Scope.t(), opts :: keyword()) ::
          {:ok, Result.t()} | {:error, error()}
  def run(spec, scope, opts \\ [])

  def run(%Spec{} = spec, %Scope{} = scope, opts) do
    caller = scope.caller
    scope = scope |> Scope.refresh() |> Scope.bind_policy()

    result =
      with :ok <- enabled(scope.read_policy),
           :ok <- check_disclosure(spec, scope),
           {:ok, spec} <- force_units(spec, scope),
           {gate, units} = gate_and_units(spec, scope),
           {:ok, plan} <- plan(Roster.expand(spec, units), scope, Keyword.put(opts, :gate, gate)),
           {:ok, run} <- Executor.run(plan, Keyword.take(opts, [:statement_timeout_ms])),
           true <- Scope.current?(scope) do
        {:ok,
         Presenter.present(
           run,
           [gate: gate, units: units] ++ Keyword.take(opts, [:prose_chars])
         )}
      else
        false ->
          {:error,
           {:invalid, [Problem.new("scope", "Your access changed. Run the query again.")]}}

        other ->
          other
      end

    if caller &&
         (scope.people or scope.content or not is_nil(scope.self_owner) or
            match?({:error, _}, result)) do
      Ixway.Access.audit(
        caller,
        :query_read,
        Atom.to_string(spec.from),
        if(match?({:ok, _}, result), do: :allowed, else: :denied)
      )
    end

    result
  end

  def run(map, %Scope{} = scope, opts) when is_map(map) do
    case Spec.parse(map) do
      {:ok, spec} -> run(spec, scope, opts)
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  defp check_disclosure(spec, scope) do
    case Disclosure.check(spec, scope) do
      :ok -> :ok
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  defp force_units(spec, scope) do
    case UnitScope.force(spec, scope) do
      {:ok, spec} -> {:ok, spec}
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  # The tree is read only when the spec names a unit — a filter to widen to
  # a subtree, or a grain the floor applies to.
  defp gate_and_units(%Spec{} = spec, scope) do
    gate = ReadPolicy.gate(scope.read_policy)
    org = Roster.org_fields(spec)
    units = if Enum.any?(org, &match?({:org_unit, _}, &1)), do: Roster.load(scope), else: %{}
    {gate, units}
  end

  @doc """
  The chart that answers a spec, by the R2 rules (`Ixway.Query.Viz`): never a
  stacked or donut chart of a non-additive measure.
  """
  @spec choose_viz(spec :: Spec.t(), requested :: atom() | String.t()) ::
          {:ok, Viz.viz()} | {:error, Problem.t()}
  defdelegate choose_viz(spec, requested), to: Viz, as: :choose

  @doc "The plan for a spec under a scope, with the settings applied — for the SQL view and the tests."
  @spec plan(spec :: Spec.t(), scope :: Scope.t(), opts :: keyword()) ::
          {:ok, Planner.Plan.t()} | {:error, {:invalid, [Problem.t()]}}
  def plan(%Spec{} = spec, %Scope{} = scope, opts \\ []) do
    planner_opts =
      (scope.read_policy || ReadPolicy.current())
      |> ReadPolicy.planner_options()
      |> Keyword.merge(Keyword.take(opts, [:now, :gate]))

    case Planner.plan(spec, scope, planner_opts) do
      {:ok, plan} -> {:ok, plan}
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  defp enabled(policy) do
    if policy["query.enabled"], do: :ok, else: {:error, :disabled}
  end
end
