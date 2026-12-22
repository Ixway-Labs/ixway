defmodule IxwayWeb.RoleMatrix do
  @moduledoc "Read-only reference for account roles and their scoped permissions."
  use IxwayWeb, :html
  alias Ixway.Access

  @labels %{
    aggregate_read: "Read aggregate reports",
    people_read: "Read people and identities",
    content_read: "Read captured content",
    export_aggregate: "Export aggregates",
    export_content: "Export captured content",
    credential_issue: "Issue credentials",
    project_configure: "Configure projects",
    access_manage: "Manage account or project access",
    secret_manage: "Manage secrets",
    maintenance_run: "Run maintenance",
    operator_read: "Read operator data",
    operator_manage: "Manage gateway operations",
    query_read: "Query authorized data",
    self_read: "Read personal data",
    configure_gateway: "Configure the gateway",
    configure_pricing: "Configure pricing",
    configure_organization: "Configure the organization",
    configure_privacy: "Configure privacy",
    configure_intelligence: "Configure intelligence",
    configure_signin: "Configure sign-in policy",
    operate_instance: "Configure the instance"
  }

  @doc "Name of an account or project role."
  @spec role_label(role :: String.t() | atom()) :: String.t()
  def role_label("project_admin"), do: "Project administrator"
  def role_label("security_admin"), do: "Security administrator"
  def role_label(role), do: Phoenix.Naming.humanize(role)

  @doc "Shows the permission granted to each role for every supported action."
  @spec table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def table(assigns) do
    roles = Access.roles()

    rows =
      for action <- Access.actions() do
        cells = for role <- roles, do: {role, Access.role_permission(role, action)}
        {action, Map.fetch!(@labels, action), cells}
      end

    assigns = assign(assigns, roles: roles, rows: Enum.sort_by(rows, &permission_order/1))

    ~H"""
    <.panel id="role-permissions" aria-labelledby="access-tab-permissions">
      <p id="role-permissions-legend" class="px-4 py-3 text-sm text-muted">
        Check marks mean allowed within scope. Asterisks require a disclosure grant. Dashes mean unavailable.
        <.info label="Permission scope">
          Project roles apply within assigned projects. Unit limits and recent sign-in requirements still apply.
        </.info>
      </p>
      <div class="overflow-x-auto" tabindex="0" role="region" aria-label="Role permissions">
        <%!-- sort: none — widely available permissions first --%>
        <%!-- drill: none — each cell describes a role capability --%>
        <table class="table table-sm" aria-describedby="role-permissions-legend">
          <caption class="sr-only">Permissions by account role</caption>
          <thead>
            <tr>
              <th scope="col" class="sticky left-0 z-10 bg-base-100">Permission</th>
              <th :for={role <- @roles} scope="col" class="text-center">{role_label(role)}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{action, label, cells} <- @rows} id={"permission-#{action}"}>
              <th scope="row" class="sticky left-0 z-10 bg-base-100 font-medium">{label}</th>
              <td
                :for={{role, state} <- cells}
                data-role={role}
                data-permission={state}
                class="text-center"
              >
                <span aria-hidden="true" class={if state == :unavailable, do: "text-muted"}>
                  {case state do
                    :allowed -> "✓"
                    :grant -> "✓*"
                    :unavailable -> "—"
                  end}
                </span>
                <span class="sr-only">{status(state)}</span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </.panel>
    """
  end

  defp permission_order({_action, label, cells}) do
    available = Enum.count(cells, fn {_role, state} -> state != :unavailable end)
    included = Enum.count(cells, fn {_role, state} -> state == :allowed end)
    {-available, -included, label}
  end

  defp status(:allowed), do: "Allowed"
  defp status(:grant), do: "Requires a disclosure grant"
  defp status(:unavailable), do: "Unavailable"
end
