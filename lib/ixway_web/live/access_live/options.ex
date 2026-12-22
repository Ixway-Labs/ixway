defmodule IxwayWeb.AccessLive.Options do
  @moduledoc "Shared choices and labels for opening, validating and rendering the access editor."

  alias Ixway.Access

  @doc "Fields shown and cast together for invitations, accounts and grants."
  @spec disclosures() :: [atom()]
  def disclosures, do: ~w(people_read content_read export_aggregate export_content)a

  # The roles that hold an organization-wide account rather than a project's.
  @doc "Roles that do not attach a project to an invitation."
  @spec org_roles() :: [String.t()]
  def org_roles, do: ~w(owner operator) ++ Access.org_reader_roles()

  @doc "Reads the viewer’s current organization role."
  @spec actor_role(scope :: Ixway.Accounts.Scope.t()) :: String.t() | nil
  def actor_role(scope) do
    case Access.current(scope) do
      %{role: role} -> role
      _ -> nil
    end
  end

  # `manageable?/2` for a viewer read once per render (`{role, account id}`).
  @doc "Checks whether an account is available to this viewer in the editor."
  @spec manageable_by?(viewer :: {String.t() | nil, String.t()}, user :: map()) :: boolean()
  def manageable_by?({"security_admin", viewer_id}, user),
    do: user.role not in ~w(owner security_admin) and user.id != viewer_id

  def manageable_by?(_viewer, _user), do: true

  # Access's tabs (`IxwayWeb.Configure`), without the audit log for a reader
  # who may not read it.
  @doc "Returns the tabs available under the current access checks."
  @spec tabs(assigns :: map()) :: [map()]
  def tabs(assigns) do
    for tab <- IxwayWeb.Configure.tabs("access"), tab_visible?(tab.id, assigns), do: tab
  end

  # Credentials and Secrets open to who manages keys and the vault, Security
  # to who sets sign-in policy; the account tabs to who manages access
  # (`IxwayWeb.AccessPolicy.access_page?/1`).
  defp tab_visible?("credentials", assigns), do: assigns.credential_admin?
  defp tab_visible?("secrets", assigns), do: assigns.secret_manager?
  defp tab_visible?("security", assigns), do: assigns.signin_manager?

  defp tab_visible?("audit", assigns), do: assigns.access_manager? and assigns.audit_allowed?
  defp tab_visible?(_account_tab, assigns), do: assigns.access_manager?

  @doc "Looks up a grant recipient in the accounts visible to the viewer."
  @spec account_email(index :: map(), id :: String.t()) :: String.t()
  def account_email(index, id) do
    case Map.get(index, id) do
      nil -> "Unavailable account"
      user -> user.email
    end
  end

  @doc "Looks up a grant target in the projects visible to the viewer."
  @spec project_name(projects :: [map()], id :: String.t()) :: String.t()
  def project_name(projects, id),
    do:
      Enum.find_value(projects, "Unavailable project", fn project ->
        if project.id == id, do: project.name
      end)
end
