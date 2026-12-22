defmodule Ixway.MCP.Toolsets.AdminSetup.Reach do
  @moduledoc """
  What the admin toolset's caller may read: the Configure areas, the Access
  tabs and the projects, computed from the holder's current scope.

  ## Why this is not `IxwayWeb.AccessPolicy.configure_areas/1`

  Configure decides which areas a reader may open in the web layer
  (`IxwayWeb.AccessPolicy.configure_areas/1` and
  `IxwayWeb.Configure.readable_pages/1`), and `.reach.exs` forbids the core
  from calling the web layer. Ask gets the list handed to it by the page that
  starts a question. The control MCP has no page, so this module restates
  the same rule over the same core predicate: an area opens when the role
  holds the area's Configure action, with no fresh assurance
  (`Ixway.Access` `permitted_for?/3`), exactly as a lapsed sign-in keeps a
  Configure page readable. The admin toolset test holds the two
  in agreement for every role, so a change to one fails a test until the
  other follows.

  Writes are not decided here. Every Configure action is sensitive, so
  `Ixway.Access.allowed?/3` refuses them to a sessionless scope.

  Access is never a readable settings area through the control MCP. Its
  settings are the sign-in policy, and ADR-0281 decision 7 keeps sign-in
  and OIDC out of the MCP. Its Credentials and Security tabs still admit the
  Setup rows that point at them, as Settings › Setup does.
  """

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Execution
  alias Ixway.MCP.Grant
  alias Ixway.Setup.Readiness

  # `IxwayWeb.AccessPolicy`'s `@area_action`: the settings areas and the
  # capability that opens each.
  @area_action [
    {"providers", :configure_gateway},
    {"routing", :configure_gateway},
    {"optimization", :configure_gateway},
    {"pricing", :configure_pricing},
    {"organization", :configure_organization},
    {"data", :configure_privacy},
    {"intelligence", :configure_intelligence},
    {"instance", :operate_instance}
  ]

  @doc "The settings areas the holder's role opens, in Configure's order. Never Access."
  @spec settings_areas(scope :: Scope.t() | nil) :: [String.t()]
  def settings_areas(scope) do
    case Access.current(scope) do
      %Scope{actor_type: :human} = fresh ->
        for {slug, action} <- @area_action, Access.permitted_for?(fresh, action, nil), do: slug

      _not_a_person ->
        []
    end
  end

  @doc "Readiness rows reachable through the caller's currently open Configure areas and Access tabs."
  @spec setup_row_ids(scope :: Scope.t() | nil, open :: [String.t()]) :: [Readiness.id()]
  def setup_row_ids(scope, open) do
    Enum.filter(Readiness.ids(), &row_open?(Readiness.where(&1), open, scope))
  end

  # Settings › Setup's own rule (`IxwayWeb.Configure.SetupArea`).
  defp row_open?({"access", "credentials"}, _open, scope), do: credential_admin?(scope)
  defp row_open?({"access", "security"}, _open, scope), do: signin_manager?(scope)
  defp row_open?({area, _tab}, open, _scope), do: area in open

  @doc "Whether the holder may open Settings › Setup: any settings area opens it."
  @spec setup?(scope :: Scope.t() | nil) :: boolean()
  def setup?(scope), do: settings_areas(scope) != []

  @doc """
  Access › Credentials: the role holds `credential_issue` and administers
  keys in at least one project (`IxwayWeb.AccessPolicy.credential_admin?/1`).
  """
  @spec credential_admin?(scope :: Scope.t() | nil) :: boolean()
  def credential_admin?(scope),
    do: role_holds?(scope, :credential_issue) and Access.projects(scope, :project_configure) != []

  @doc "Access › Security: the role sets sign-in policy (`configure_signin`)."
  @spec signin_manager?(scope :: Scope.t() | nil) :: boolean()
  def signin_manager?(scope), do: role_holds?(scope, :configure_signin)

  @doc "Access › Secrets: the role holds `secret_manage`. Reads metadata only."
  @spec secret_manager?(scope :: Scope.t() | nil) :: boolean()
  def secret_manager?(scope), do: role_holds?(scope, :secret_manage)

  @doc """
  The projects Access › Projects lists, narrowed by the grant: every
  project, disabled ones included, for an organization admin
  (`operator_manage`), else the active projects whose `project_configure`
  the role holds.
  """
  @spec administered_projects(scope :: Scope.t() | nil, grant :: Grant.t()) :: [
          Execution.Project.t()
        ]
  def administered_projects(scope, grant) do
    case Access.current(scope) do
      %Scope{actor_type: :human} = fresh ->
        projects =
          if Access.permitted_for?(fresh, :operator_manage, nil),
            do: Execution.deployment_projects(),
            else:
              Enum.filter(
                Execution.deployment_projects(),
                &(&1.status == "active" and
                    Access.permitted_for?(fresh, :project_configure, &1.id))
              )

        allowed = MapSet.new(Grant.narrow(grant, Enum.map(projects, & &1.id)))
        Enum.filter(projects, &MapSet.member?(allowed, &1.id))

      _not_a_person ->
        []
    end
  end

  @doc "Whether the holder's role holds `action` org-wide, as Configure's page admission asks."
  @spec role_holds?(scope :: Scope.t() | nil, action :: atom()) :: boolean()
  def role_holds?(scope, action) do
    case Access.current(scope) do
      %Scope{actor_type: :human} = fresh -> Access.permitted_for?(fresh, action, nil)
      _not_a_person -> false
    end
  end
end
