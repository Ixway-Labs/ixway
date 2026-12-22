defmodule IxwayWeb.Configure.ProjectMembers do
  @moduledoc """
  Settings › Access › Projects: who holds access to the selected project,
  with "Add member", "Change role…" and "Remove".

  `IxwayWeb.Configure.ProjectsTab` renders `section/1`; `IxwayWeb.AccessLive`
  reads the grants (`Ixway.Access.project_grants/1`, scoped to the projects
  whose access the viewer manages) and answers every event here with its
  own project access dialog and handlers (`open_grant`, `revoke_grant`), so
  each write is `Ixway.Access.put_grant/4` or `revoke_grant/3`. A project
  the viewer does not manage access for shows no members.
  """
  use IxwayWeb, :html

  attr :project, :map, required: true

  attr :members, :map,
    default: nil,
    doc:
      "`%{grants: %{project_id => [grant]}, managed: MapSet of project ids, user_index: %{id => user}, can_write: boolean}`"

  @doc "The project's members, in an expandable group."
  @spec section(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def section(assigns) do
    assigns =
      assign(assigns,
        grants: grants(assigns.members, assigns.project.id)
      )

    ~H"""
    <details
      :if={@grants != :unmanaged}
      id={"project-members-#{@project.id}"}
      class="ix-group"
    >
      <summary>
        <span class="ix-group-title">Members ({length(@grants)})</span>
        <span class="ix-tag">project access</span>
      </summary>
      <div class="space-y-3 px-4 py-3">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <p class="ix-setting-help">
            Accounts granted this project. Organization-wide roles read it without a grant.
          </p>
          <Controls.add_button
            id={"project-members-add-#{@project.id}"}
            label="Add member"
            click="open_grant"
            values={%{project_id: @project.id}}
          />
        </div>
        <div :if={@grants != []} class="min-w-0 overflow-x-auto">
          <%!-- sort: none — members in email order --%>
          <%!-- drill: none — membership rows; each row's menu changes or removes it --%>
          <table id={"project-members-table-#{@project.id}"} class="table table-sm">
            <thead>
              <tr>
                <th>Account</th>
                <th>Role</th>
                <th>Expires</th>
                <th><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={grant <- @grants} id={"project-member-#{grant.id}"}>
                <td class="text-sm">
                  <.link
                    phx-click="open_grant"
                    phx-value-id={grant.id}
                    data-row-link
                    class="block max-w-40 truncate"
                    title={email(@members.user_index, grant.user_id)}
                  >{email(@members.user_index, grant.user_id)}</.link>
                </td>
                <td class="whitespace-nowrap text-xs">{role_label(grant.role)}</td>
                <td class="whitespace-nowrap text-xs text-base-content/60">
                  {expiry_label(grant.expires_at)}
                </td>
                <td class="text-right">
                  <Controls.row_menu
                    id={"project-member-#{grant.id}-menu"}
                    label={"Actions for #{email(@members.user_index, grant.user_id)}"}
                  >
                    <:item
                      id={"project-member-#{grant.id}-role"}
                      label="Change role…"
                      icon="hero-pencil-square"
                      click="open_grant"
                      values={%{id: grant.id}}
                    />
                    <:item
                      id={"project-member-#{grant.id}-remove"}
                      label="Remove from project"
                      icon="hero-x-mark"
                      click="revoke_grant"
                      values={%{id: grant.id, version: grant.lock_version}}
                      disabled={!@members.can_write}
                      danger
                      confirm={"Remove #{email(@members.user_index, grant.user_id)} from #{@project.name}?"}
                    />
                  </Controls.row_menu>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <p :if={@grants == []} id={"project-members-empty-#{@project.id}"} class="text-sm text-muted">
          No members yet. Organization-wide roles read this project without a grant.
        </p>
      </div>
    </details>
    """
  end

  defp grants(nil, _project_id), do: :unmanaged

  defp grants(members, project_id) do
    if MapSet.member?(members.managed, project_id),
      do: Map.get(members.grants, project_id, []),
      else: :unmanaged
  end

  defp email(index, id) do
    case Map.get(index, id) do
      nil -> "Unavailable account"
      user -> user.email
    end
  end

  defp role_label("project_admin"), do: "Project administrator"
  defp role_label(role), do: role |> String.replace("_", " ") |> String.capitalize()

  defp expiry_label(nil), do: "No expiry"

  defp expiry_label(value) do
    label = IxwayWeb.TimeText.display(value, :minute)

    if DateTime.compare(value, DateTime.utc_now(:second)) == :gt,
      do: label,
      else: ["Expired · ", label]
  end
end
