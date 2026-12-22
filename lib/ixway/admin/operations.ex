defmodule Ixway.Admin.Operations do
  @moduledoc """
  The operations a control-MCP plan may carry, in a fixed order (ADR-0281
  decision 5). An unknown kind is refused. Never-list operations (decision 7) have
  no module here, and none may be added.

  The list is fixed. Tests may replace it with
  `config :ixway, Ixway.Admin.Operations, modules: [...]`; nothing else should.
  """

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations
  alias Ixway.Operator.Connections

  @modules [
    Operations.SettingChange,
    Operations.SettingDocument,
    Operations.ProjectCreate,
    Operations.ProjectModelsAdd,
    Operations.ModelsEnable,
    Operations.PricesSeed,
    Operations.PricesOverride,
    Operations.ProviderAdd,
    Operations.ProviderUpdate,
    Operations.BackendLifecycle,
    Operations.KeyCreate,
    Operations.HarnessBundleCreate,
    Operations.JudgePut,
    Operations.RoutingProfilePut,
    Operations.RoutingProfileDelete,
    Operations.SubscriptionOwnerPut,
    Operations.SubscriptionPoolDelete,
    Operations.RoutingPolicyDefault,
    Operations.MailConfigure,
    Operations.LabelingConfigure,
    Operations.ChangeRestore
  ]

  # Operations that act inside one named project. A token narrowed to some
  # projects may plan only these; everything else is
  # organization-wide and needs an all-projects token.
  @project_bound ~w(key.create harness.bundle.create project.models.add routing.policy.default)

  @doc "Whether an operation kind acts inside one named project, so a project-narrowed token may plan it."
  @spec project_bound?(kind :: String.t()) :: boolean()
  def project_bound?(kind), do: kind in @project_bound

  @doc "Operation modules, in display order."
  @spec modules() :: [module()]
  def modules do
    :ixway
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:modules, @modules)
  end

  @doc "The operation module for a kind."
  @spec fetch(kind :: String.t()) :: {:ok, module()} | :error
  def fetch(kind) when is_binary(kind) do
    case Enum.find(modules(), &(&1.kind() == kind)) do
      nil -> :error
      module -> {:ok, module}
    end
  end

  def fetch(_kind), do: :error

  @doc """
  The `gateway.topology` document as `prior` operations of one plan would
  leave it: the stored document with each prior operation's `topology/2`
  applied in order (`Ixway.Admin.Operation`). An operation without one, or
  one whose topology is refused (its own description fails first), leaves
  the document as it was. Each step is normalised through JSON, as storing
  it would.
  """
  @spec planned_topology(prior :: [map()]) :: map()
  def planned_topology(prior) when is_list(prior) do
    Enum.reduce(prior, Connections.stored_document(), fn operation, document ->
      with %{"kind" => kind, "params" => params} <- operation,
           {:ok, module} <- fetch(kind),
           true <- Code.ensure_loaded?(module) and function_exported?(module, :topology, 2),
           {:ok, next} <- module.topology(document, params) do
        next |> Jason.encode!() |> Jason.decode!()
      else
        _no_topology_change -> document
      end
    end)
  end

  @doc "`describe/3` when `module` defines it, otherwise `describe/2` (`Ixway.Admin.Operation`)."
  @spec describe(
          module :: module(),
          scope :: Ixway.Accounts.Scope.t(),
          params :: map(),
          prior :: [map()]
        ) :: {:ok, map()} | {:error, String.t()}
  def describe(module, scope, params, prior) do
    if Code.ensure_loaded?(module) and function_exported?(module, :describe, 3),
      do: module.describe(scope, params, prior),
      else: module.describe(scope, params)
  end

  @doc """
  The actions some operation's `permitted?/2` may need: every Configure
  action except `configure_privacy` (never automated, ADR-0281 decision 7)
  and `configure_signin` (sign-in stays a person's), plus
  `operator_manage`, `credential_issue` and `project_configure`.

  A person may plan only while their role holds at least one of these
  (`planner?/2`). Assurance is not required, since a token's scope never
  has it; each operation's own `permitted?/2` decides the rest.
  """
  @spec planning_actions() :: [atom()]
  def planning_actions,
    do:
      (Access.configure_actions() -- [:configure_privacy, :configure_signin]) ++
        [:operator_manage, :credential_issue, :project_configure]

  @doc """
  Whether the scope's role holds a planning action, globally or in one of
  `project_ids` (`:all` for any project). Assurance is not required.
  """
  @spec planner?(scope :: Scope.t() | nil, project_ids :: :all | [Ecto.UUID.t()]) :: boolean()
  def planner?(scope, project_ids \\ :all) do
    case Access.current(scope) do
      %Scope{actor_type: :human} = current ->
        Enum.any?(planning_actions(), &holds?(current, &1, project_ids))

      _other ->
        false
    end
  end

  # Key issuance and project configuration are held per project (with nil,
  # `permitted_for?/3` means "in some project"), so they count only in a
  # project the caller covers. The rest are organization-wide.
  defp holds?(scope, action, project_ids)
       when action in [:credential_issue, :project_configure] do
    scope
    |> Access.projects(action)
    |> Enum.any?(&(project_ids == :all or &1 in project_ids))
  end

  defp holds?(scope, action, _project_ids), do: Access.permitted_for?(scope, action, nil)

  @doc """
  Whether the scope may plan `module` at all, before its arguments are known:
  the module's optional `may_plan?/1`, or `:unknown` for a module without
  one. `Ixway.Admin.Plans.propose/3` checks `permitted?/2` with the
  arguments either way.
  """
  @spec plannable(module :: module(), scope :: Scope.t()) :: boolean() | :unknown
  def plannable(module, scope) do
    if Code.ensure_loaded?(module) and function_exported?(module, :may_plan?, 1),
      do: module.may_plan?(scope),
      else: :unknown
  end
end
