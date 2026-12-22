defmodule Ixway.Query.Scope do
  @moduledoc """
  Trusted read constraints derived from the current caller (ADR-0149).

  Browser and delegated callers use `for_user/1` or `for_caller/1`.
  `universal/0` is an explicit trusted system capability, never a fallback
  for a missing identity. Project filters cannot enlarge these constraints.
  Authority is refreshed before execution and delivery.

  An entity with no project column (the price table) belongs to the whole
  organization, so a project list cannot admit it. `org_entities` names the
  ones the caller's role admits instead, by the action that opens the
  Configure page showing them (`configure_pricing` for prices), checked
  without fresh assurance as a Configure page read is. Every other caller
  reads none of their rows.
  """

  alias Ixway.Access
  alias Ixway.Query.ReadPolicy

  @type projects :: :all | [Ecto.UUID.t()]
  @type user :: struct() | %{id: Ecto.UUID.t()} | nil
  @type t :: %__MODULE__{}

  defstruct user: nil,
            caller: nil,
            projects: [],
            people: false,
            content: false,
            self_owner: nil,
            aggregate_projects: [],
            self_projects: [],
            revision: nil,
            requested_projects: nil,
            read_policy: nil,
            org_entities: [],
            system: false

  # Organization-wide entities and the role action that admits each.
  @org_entities [prices: :configure_pricing]

  @doc "Explicit trusted system scope for bounded internal work and operator CLI tools."
  @spec universal() :: t()
  def universal,
    do: %__MODULE__{projects: :all, people: true, content: true, system: true}

  @doc "Resolve a persisted active account. A missing or deleted account grants nothing."
  @spec for_user(user :: user()) :: t()
  def for_user(user), do: user |> Access.scope() |> for_caller()

  @doc "Convert current account authority to read constraints."
  @spec for_caller(caller :: Ixway.Accounts.Scope.t() | nil) :: t()
  def for_caller(nil), do: %__MODULE__{}

  def for_caller(caller) do
    # Share the account reload within this derivation only. Execution and
    # delivery refreshes each start a new pass and read current authority.
    # Inside an enclosing pass (one read decision), every refresh of the same
    # caller derives the same population, so derive it once for the pass.
    Access.pass(fn -> Access.pass_shared({__MODULE__, caller}, fn -> derive(caller) end) end)
  end

  defp derive(caller) do
    projects = Access.projects(caller, :query_read)
    people = complete?(caller, :people_read, projects)
    content = complete?(caller, :content_read, projects)
    self_projects = Access.self_projects(caller)
    aggregate_projects = Access.aggregate_projects(caller)

    org_entities =
      for {entity, action} <- @org_entities,
          Access.permitted_for?(caller, action, nil),
          do: entity

    %__MODULE__{
      user: caller.user,
      caller: caller,
      projects: projects,
      people: people,
      content: content,
      self_owner: if(self_projects != [], do: caller.actor_id),
      aggregate_projects: aggregate_projects,
      self_projects: self_projects,
      org_entities: org_entities,
      revision: Access.revision(caller),
      read_policy: ReadPolicy.current()
    }
  end

  defp complete?(caller, action, projects) when is_list(projects),
    do: projects != [] and Enum.all?(projects, &Access.allowed?(caller, action, &1))

  @doc "Refresh at execution/delivery; old structs never retain revoked authority."
  @spec refresh(scope :: t()) :: t()
  def refresh(%__MODULE__{system: true, read_policy: nil} = scope), do: scope
  def refresh(%__MODULE__{system: true} = scope), do: bind_policy(scope)
  def refresh(%__MODULE__{caller: nil}), do: %__MODULE__{}

  def refresh(%__MODULE__{caller: caller, requested_projects: requested}) do
    fresh = for_caller(Access.current(caller))
    if requested, do: restrict(fresh, requested), else: fresh
  end

  @doc "Bind the effective global policy used by this read or question."
  @spec bind_policy(scope :: t()) :: t()
  def bind_policy(%__MODULE__{} = scope), do: %{scope | read_policy: ReadPolicy.current()}

  @doc "A caller-selected project boundary only narrows authorized projects."
  @spec restrict(scope :: t(), projects :: [Ecto.UUID.t()]) :: t()
  def restrict(%__MODULE__{} = scope, projects) when is_list(projects) do
    permitted =
      if scope.projects == :all,
        do: projects,
        else: Enum.filter(scope.projects, &(&1 in projects))

    self_projects = Enum.filter(scope.self_projects, &(&1 in projects))

    %{
      scope
      | projects: permitted,
        requested_projects: projects,
        people:
          if(scope.caller,
            do: complete?(scope.caller, :people_read, permitted),
            else: scope.people
          ),
        content:
          if(scope.caller,
            do: complete?(scope.caller, :content_read, permitted),
            else: scope.content
          ),
        self_owner: if(self_projects != [], do: scope.self_owner),
        aggregate_projects: Enum.filter(scope.aggregate_projects, &(&1 in projects)),
        self_projects: self_projects
    }
  end

  @doc "Whether delivery still has the population and disclosure execution used."
  @spec current?(scope :: t()) :: boolean()
  def current?(scope), do: fingerprint(scope) == fingerprint(refresh(scope))

  @doc """
  `current?/1` and the scope it compared against, from one derivation.

  Re-deriving the scope after the comparison reads the account and the global
  policy a second time, so a change committed between the two reads is accepted
  into the held scope without ever having been compared. Hold the returned
  scope, never a second `for_caller/1`. With `rebind_policy: true` the held
  scope's global policy is taken from that same derivation, for pages that
  reload configuration rather than retain results.
  """
  @spec verify(scope :: t(), opts :: [rebind_policy: boolean()]) :: {boolean(), t()}
  def verify(%__MODULE__{} = scope, opts \\ []) do
    fresh = refresh(scope)
    held = if opts[:rebind_policy], do: %{scope | read_policy: fresh.read_policy}, else: scope
    {fingerprint(held) == fingerprint(fresh), fresh}
  end

  @doc "Current read authority, including a nonempty authorized population."
  @spec current_read?(scope :: t()) :: boolean()
  def current_read?(%__MODULE__{system: true} = scope), do: current?(scope)
  def current_read?(%__MODULE__{} = scope), do: scope.projects != [] and current?(scope)

  defp fingerprint(scope),
    do:
      {scope.projects, scope.people, scope.content, scope.self_owner, scope.aggregate_projects,
       scope.self_projects, scope.revision, scope.read_policy}

  @doc "The per-caller query semaphore key."
  @spec key(scope :: t()) :: {:service | :user, Ecto.UUID.t()} | :anonymous
  def key(%__MODULE__{
        caller: %Ixway.Accounts.Scope{actor_type: :service, actor_id: id}
      }) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:service, id}
      _ -> :anonymous
    end
  end

  def key(%__MODULE__{user: %{id: id}}), do: {:user, id}
  def key(%__MODULE__{user: nil}), do: :anonymous
end
