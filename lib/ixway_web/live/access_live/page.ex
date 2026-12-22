defmodule IxwayWeb.AccessLive.Page do
  @moduledoc "Access tabs, account actions, invitations and project grant forms."

  use IxwayWeb, :html

  import IxwayWeb.AccessLive.Options
  import IxwayWeb.RoleMatrix, only: [role_label: 1]

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  alias Ixway.Access
  alias Ixway.Access.Presets
  alias Ixway.Accounts.{AccessGrant, Invitation, User}

  alias IxwayWeb.Configure.AccessAudit
  alias IxwayWeb.Configure.AccessCredentials
  alias IxwayWeb.Configure.AccessSignin
  alias IxwayWeb.Configure.ProjectsTab
  alias IxwayWeb.Configure.Review
  alias IxwayWeb.Configure.TabNav
  alias Phoenix.HTML.Form

  @doc "Renders access tabs and the current editor from authorized assigns."
  @spec render(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:cfg_access}
      from={assigns[:nav_from]}
    >
      <.page_heading
        title="Access"
        scope={"#{@user_count} accounts · #{length(@projects)} projects · #{@invitation_count} pending"}
        ask={%{page: "Access"}}
        current_scope={@current_scope}
      >
        <:guide>
          <.guide_button id="access-docs" href={Ixway.Docs.guide_url("access", @tab)} />
        </:guide>
        <:info label="About Access">{IxwayWeb.Configure.area("access").description}.</:info>
        <:aside>
          <span class="badge badge-outline badge-sm">
            {role_label(@current_scope.user.role)}
          </span>
        </:aside>
      </.page_heading>

      <p :if={@externally_managed} id="access-external-management" class="mb-6 text-sm text-muted">
        Your organization manages membership, ownership and recovery. Manage local roles, project access and disclosure here.
      </p>

      <%!-- The Configure workspace (SettingsLayout): the area's section nav
      beside the open section, stacked above it below 64rem. Each section
      is one element, so it lands in the second column. --%>
      <div
        id="access-page"
        class="grid grid-cols-1 items-start gap-6 lg:grid-cols-[13rem_minmax(0,1fr)] [&>*]:min-w-0"
      >
        <TabNav.nav
          id="access-tabs"
          area="access"
          label="Access"
          tabs={
            tabs(%{
              credential_admin?: @credential_admin?,
              secret_manager?: @secret_manager?,
              signin_manager?: @signin_manager?,
              access_manager?: @access_manager?,
              audit_allowed?: @audit_allowed?
            })
          }
          current={@tab}
          drafts={@drafts}
          tab_id="access-tab"
        />

        <AccessCredentials.credentials
          :if={@tab == "credentials"}
          current_scope={@current_scope}
          flash={@flash}
          minted={@minted}
          keys={@keys}
          key_status={@key_status}
          key_form={@key_form}
          key_history_ids={@key_history_ids}
          key_budgets={@key_budgets}
          key_principals={@key_principals}
          key_units={@key_units}
          focus_key={@focus_key}
          editing_key_id={@editing_key_id}
          mint_open={@mint_open}
          routing_profiles={@routing_profiles}
          mint_project={@mint_project}
          ephemeral_tier?={@ephemeral_tier?}
          instance_capture?={@instance_capture?}
          can_issue_keys={@can_issue_keys}
          can_switch_policy={@can_switch_policy}
          capture_lock={@capture_lock}
        />

        <AccessCredentials.secrets
          :if={@tab == "secrets"}
          secrets={@secrets}
          secret_form={@secret_form}
          secret_editing={@secret_editing}
          flash={@flash}
          can_manage_secrets={@can_manage_secrets}
        />

        <AccessSignin.tab
          :if={@tab == "security"}
          rows={@signin_rows}
          draft={Review.draft(@drafts, @area, @tab)}
          stage_errors={@stage_errors}
          review={@review}
          review_refusal={@review_refusal}
          review_return={@review_return}
          review_trigger={@review_trigger}
          scope={@current_scope}
        />

        <ProjectsTab.tab
          :if={@tab == "projects" and assigns[:projects_tab]}
          state={@projects_tab}
          scope={@current_scope}
          members={
            %{
              grants: @project_members,
              managed: MapSet.new(@projects, & &1.id),
              user_index: @user_index,
              can_write: @can_write_access
            }
          }
        />

        <AccessAudit.tab
          :if={@tab == "audit"}
          streams={@streams}
          filters={@audit_filters}
          entry={@audit_entry}
          count={@audit_count}
          next={@audit_next}
          accounts={@audit_accounts}
          scope={@current_scope}
        />

        <IxwayWeb.RoleMatrix.table :if={@tab == "permissions"} />
        <div :if={@tab == "accounts"} id="access-accounts-tab" class="space-y-6">
          <div
            :if={!@can_write_access}
            id="access-reauthenticate"
            class="rounded-box border border-info/30 bg-info/5 p-4"
            role="status"
          >
            <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
              <div class="flex items-start gap-3">
                <.icon name="hero-lock-closed" class="mt-0.5 size-5 shrink-0 text-info" />
                <div>
                  <p class="text-sm font-semibold">Changes require recent authentication</p>
                  <p class="mt-1 text-sm text-base-content/60">
                    You can review access. Sign in again to invite people or change permissions.
                  </p>
                </div>
              </div>
              <.link
                href={IxwayWeb.AccessPolicy.authentication_path(@current_scope, "/configure/access")}
                class="btn btn-sm btn-outline shrink-0"
              >Sign in again</.link>
            </div>
          </div>

          <.panel
            :if={@invitation}
            id="access-invitation"
            title="Invitation ready to share"
            subtitle="Private · shown once"
          >
            <:info label="About this invitation">
              Send this invitation to its intended recipient. The link expires after 7 days and can be accepted once.
            </:info>
            <:actions>
              <.button
                id="access-dismiss-invitation"
                type="button"
                class="btn btn-ghost btn-xs"
                phx-click="dismiss_token"
              >Dismiss</.button>
            </:actions>
            <div class="space-y-3 p-4">
              <.copy_block
                id="access-invitation-link"
                value={url(~p"/users/register?invitation=#{@invitation}")}
                label="invitation link"
                wrap
              />
              <p :if={@invitation_delivery == :accepted} role="status">
                Mail provider accepted the invitation. Inbox delivery is unconfirmed.
              </p>
              <p :if={@invitation_delivery in [:failed, :unavailable]} role="status">
                Email submission failed. Copy the private link or replace it after checking mail settings.
              </p>
              <.link href={~p"/users/register?invitation=#{@invitation}"} class="link text-sm">Open invitation link</.link>
            </div>
          </.panel>

          <.panel id="access-account-panel" class="min-w-0" aria-labelledby="access-tab-accounts">
            <div class="flex flex-wrap items-center justify-between gap-2 px-4 pt-3">
              <span class="text-sm text-muted">{if @owner?,
                do: "Your organization",
                else: "Accounts in your projects"}</span>
              <Controls.add_button
                :if={!@externally_managed}
                id="access-invite-open"
                label="Invite"
                click="open_invite"
              />
            </div>
            <div class="border-b border-base-300 px-4 py-3">
              <.form for={@search_form} id="access-search" phx-change="filter">
                <.input
                  field={@search_form[:query]}
                  type="search"
                  label="Find an account"
                  placeholder="Search by email, role, or status"
                  phx-debounce="200"
                />
              </.form>
            </div>
            <div :if={@users_page.total > 0} class="min-w-0 max-w-full overflow-x-auto">
              <%!-- sort: none — accounts in email order, searchable above --%>
              <IxwayWeb.DataTable.stream_table
                id="access-users"
                rows={@streams.users}
              >
                <:col :let={user} label="Account">
                  <.link
                    :if={manageable_by?(@viewer, user)}
                    id={"access-user-#{user.id}-open"}
                    phx-click="select"
                    phx-value-kind="account"
                    phx-value-id={user.id}
                    data-row-link
                    class="block max-w-44 truncate text-sm font-medium"
                    title={user.email}
                  >{user.email}</.link>
                  <span
                    :if={!manageable_by?(@viewer, user)}
                    class="block max-w-44 truncate text-sm font-medium"
                    title={user.email}
                  >{user.email}</span>
                  <span
                    :if={user.id == @current_scope.user.id}
                    class="mt-1 inline-block text-xs text-base-content/50"
                  >Your account</span>
                </:col>
                <:col :let={user} label="Role">
                  <span class="text-xs">{role_label(user.role)}</span>
                </:col>
                <:col :let={user} label="Projects">
                  <.account_projects
                    id={"access-user-#{user.id}-projects"}
                    user={user}
                    grants={Map.get(@user_grants, user.id, [])}
                    projects={@projects}
                  />
                </:col>
                <:col :let={user} :if={@owner?} label="Person">
                  <span id={"access-user-#{user.id}-person"} class="text-sm">
                    <%= case Map.get(@people, user.id) do %>
                      <% nil -> %>
                        —
                      <% person -> %>
                        <span class="block max-w-48 truncate">{person.name}</span>
                        <span class="block text-xs text-muted">{person.unit || "No unit"}</span>
                    <% end %>
                  </span>
                </:col>
                <:col :let={user} label="Status"><.account_status status={user.status} /></:col>
                <:action :let={user}>
                  <Controls.row_menu
                    id={"access-user-#{user.id}-menu"}
                    label={"Actions for #{user.email}"}
                  >
                    <:item
                      :if={manageable_by?(@viewer, user)}
                      id={"access-edit-user-#{user.id}"}
                      label="Edit access"
                      icon="hero-pencil-square"
                      click="select"
                      values={%{kind: "account", id: user.id}}
                    />
                    <:item
                      :if={
                        @projects != [] and
                          manageable_by?(@viewer, user)
                      }
                      id={"access-add-project-#{user.id}"}
                      label="Add to project…"
                      icon="hero-folder-plus"
                      click="open_grant"
                      values={%{user_id: user.id}}
                    />
                    <:item
                      :if={@audit_allowed?}
                      id={"access-offboarding-#{user.id}"}
                      label="Offboarding impact"
                      icon="hero-arrow-right-start-on-rectangle"
                      click="offboarding"
                      values={%{id: user.id}}
                    />
                    <:item
                      :if={
                        @owner? and
                          manageable_by?(@viewer, user) and
                          user.status == "active" and
                          user.id != @current_scope.user.id
                      }
                      id={"access-suspend-user-#{user.id}"}
                      label="Suspend account"
                      icon="hero-no-symbol"
                      click="suspend"
                      values={%{id: user.id, version: user.access_version}}
                      disabled={!@can_write_access}
                      danger
                      confirm={"Suspend #{user.email}? This ends sign-in and personal access. App keys may continue serving."}
                    />
                  </Controls.row_menu>
                </:action>
              </IxwayWeb.DataTable.stream_table>
            </div>
            <div :if={@users_page.total == 0} id="access-accounts-empty">
              <.empty_state reason={:filtered} title="No matching accounts" clear_event={nil}>
                Try another email, role, or status.
              </.empty_state>
            </div>
            <.pager meta={@users_page} table="access-users" />
          </.panel>

          <.editor_surface
            :if={@selected_user}
            id="access-account-editor"
            title="Edit Access"
            subtitle={@selected_user.email}
            cancel_id="access-close-account"
            cancel={JS.push("select", value: %{kind: "account", id: ""})}
            error={if(@grant_open?, do: nil, else: @flash["error"])}
          >
            <div :if={@owner?} id="access-account-person" class="pb-4 text-sm">
              <span class="text-base-content/60">Person</span>
              <%= case Map.get(@people, @selected_user.id) do %>
                <% nil -> %>
                  <p>
                    Not linked to a person. Link one in <.link
                      navigate={IxwayWeb.Configure.tab_path("organization", "people")}
                      class="link"
                    >Organization › People</.link>.
                  </p>
                <% person -> %>
                  <p>
                    <span class="font-medium">{person.name}</span>
                    <span class="text-base-content/60"> · {person.unit || "No unit"}</span>
                  </p>
              <% end %>
            </div>

            <.form
              :if={
                @owner? and
                  manageable_by?(@viewer, @selected_user)
              }
              for={@account_form}
              id={"account-update-#{@selected_user.id}"}
              phx-change="validate"
              phx-submit="update_user"
              class="space-y-4 border-t border-base-300 py-4"
            >
              <.input field={@account_form[:id]} type="hidden" />
              <input type="hidden" name="account[version]" value={@selected_user.access_version} />
              <div class="grid gap-4 sm:grid-cols-2">
                <Controls.field_picker
                  id={"account-#{@selected_user.id}_preset"}
                  name="account[preset]"
                  label="Preset"
                  value={@account_preset}
                  options={preset_options(@current_scope)}
                />
                <div>
                  <.input
                    field={@account_form[:status]}
                    type="select"
                    label="Account status"
                    options={status_options(@selected_user.id == @current_scope.user.id)}
                    prompt={
                      if @selected_user.id == @current_scope.user.id,
                        do: nil,
                        else: "Choose a status"
                    }
                    required
                    disabled={@selected_user.id == @current_scope.user.id}
                  />
                  <input
                    :if={@selected_user.id == @current_scope.user.id}
                    type="hidden"
                    name="account[status]"
                    value="active"
                  />
                  <p
                    :if={@selected_user.id == @current_scope.user.id}
                    id="access-self-status"
                    class="text-xs text-base-content/60"
                  >
                    Your account stays active. Another owner can suspend or close it.
                  </p>
                </div>
              </div>
              <dl
                id="account-preset-bits"
                class="grid grid-cols-2 gap-x-4 gap-y-1 text-xs sm:grid-cols-4"
              >
                <div :for={{label, value} <- preset_summary(@account_form)}>
                  <dt class="text-base-content/60">{label}</dt>
                  <dd class="font-medium">{value}</dd>
                </div>
              </dl>
              <details id="account-adjust-bits" class="rounded-box border border-base-300">
                <summary class="cursor-pointer px-3 py-3 text-sm font-medium">
                  Adjust permissions
                </summary>
                <div class="space-y-4 border-t border-base-300 p-3">
                  <Controls.field_picker
                    field={@account_form[:role]}
                    label="Organization role"
                    options={role_options(assignable_roles(@current_scope))}
                    prompt="Choose a role"
                    disabled={@externally_managed and @selected_user.role == "owner"}
                    required
                  />
                  <.disclosure_fields form={@account_form} id="account-disclosures" />
                  <div class="rounded-box border border-base-300 p-3">
                    <.input
                      field={@account_form[:self_content]}
                      type="checkbox"
                      label="View own request content"
                    />
                    <p class="text-xs text-base-content/60">
                      Allows this account to read its own captured requests in projects where it is a member.
                    </p>
                  </div>
                  <div
                    :if={@account_form[:role].value in Access.unit_roles()}
                    class="rounded-box border border-base-300 p-3"
                  >
                    <.input
                      field={@account_form[:unit_scoped]}
                      type="checkbox"
                      label="Limit to business units"
                    />
                    <p class="text-xs text-base-content/60">
                      Reads only the units granted below instead of every project.
                    </p>
                  </div>
                </div>
              </details>
              <div
                data-editor-actions
                class="flex items-center justify-between gap-3 border-t border-base-300 pt-4"
              >
                <p class="text-xs text-base-content/60">
                  Changes apply to existing sessions and credentials.
                </p>
                <.button
                  id="access-save-account"
                  variant="primary"
                  disabled={!@can_write_access}
                  phx-disable-with="Saving…"
                  data-confirm="Save this account's role, status, and disclosure permissions?"
                >Save account</.button>
              </div>
            </.form>
            <p
              :if={
                @owner? and
                  !manageable_by?(@viewer, @selected_user)
              }
              id="access-account-unmanaged"
              class="border-t border-base-300 py-4 text-sm text-base-content/60"
            >
              An organization owner manages this account's role.
            </p>

            <div id="access-account-projects" class="space-y-3 border-t border-base-300 py-4">
              <div class="flex flex-wrap items-center justify-between gap-3">
                <h3 class="text-sm font-semibold">Projects</h3>
                <Controls.add_button
                  :if={
                    @projects != [] and
                      manageable_by?(@viewer, @selected_user)
                  }
                  id="access-account-add-project"
                  label="Add to project"
                  click="open_grant"
                  values={%{user_id: @selected_user.id}}
                />
              </div>
              <p :if={org_wide?(@selected_user)} class="text-xs text-base-content/60">
                Reads every project through the organization role. A project grant adds that
                project's disclosures.
              </p>
              <div
                :if={(grants = Map.get(@user_grants, @selected_user.id, [])) != []}
                class="min-w-0 overflow-x-auto"
              >
                <%!-- sort: none — a few grants, in project order --%>
                <%!-- drill: none — this account's grants; each row's actions edit it here --%>
                <table class="table table-sm">
                  <thead>
                    <tr>
                      <th>Project</th><th>Role</th><th>Expires</th><th>
                        <span class="sr-only">Actions</span>
                      </th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :for={grant <- grants} id={"access-account-grant-#{grant.id}"}>
                      <td class="text-sm">
                        <.link
                          phx-click="open_grant"
                          phx-value-id={grant.id}
                          data-row-link
                          class="break-all"
                        >{project_name(@projects, grant.project_id)}</.link>
                      </td>
                      <td class="whitespace-nowrap text-xs">{role_label(grant.role)}</td>
                      <td class="whitespace-nowrap text-xs text-base-content/60">
                        {expiry_label(grant.expires_at)}
                      </td>
                      <td class="text-right">
                        <Controls.row_menu
                          id={"access-account-grant-#{grant.id}-menu"}
                          label={"Actions for #{project_name(@projects, grant.project_id)}"}
                        >
                          <:item
                            id={"access-edit-grant-#{grant.id}"}
                            label="Edit project access"
                            icon="hero-pencil-square"
                            click="open_grant"
                            values={%{id: grant.id}}
                          />
                          <:item
                            id={"access-revoke-grant-#{grant.id}"}
                            label="Remove from project"
                            icon="hero-x-mark"
                            click="revoke_grant"
                            values={%{id: grant.id, version: grant.lock_version}}
                            disabled={!@can_write_access}
                            danger
                            confirm={"Remove #{@selected_user.email} from #{project_name(@projects, grant.project_id)}?"}
                          />
                        </Controls.row_menu>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
              <p
                :if={Map.get(@user_grants, @selected_user.id, []) == []}
                id="access-account-projects-empty"
                class="text-xs text-base-content/60"
              >
                No project access in projects you manage.
              </p>
            </div>

            <div
              :if={@selected_user.role in Access.unit_roles() and @unit_grants_visible?}
              id="access-unit-grants"
              class="space-y-3 border-t border-base-300 py-4"
            >
              <h3 class="text-sm font-semibold">Business Unit Grants</h3>
              <ul :if={@unit_grants != []} id="access-unit-grant-list" class="space-y-1">
                <li
                  :for={grant <- @unit_grants}
                  id={"access-unit-grant-#{grant.id}"}
                  class="flex items-center justify-between gap-3 text-sm"
                >
                  <span class="break-all">{unit_label(@unit_index, grant.org_unit_id)}</span>
                  <span class="whitespace-nowrap text-xs text-base-content/60">{expiry_label(
                    grant.expires_at
                  )}</span>
                  <.button
                    id={"access-revoke-unit-grant-#{grant.id}"}
                    type="button"
                    class="btn btn-ghost btn-xs text-error"
                    phx-click="revoke_unit_grant"
                    phx-value-id={grant.id}
                    disabled={!@can_write_access}
                  >Revoke</.button>
                </li>
              </ul>
              <p
                :if={@unit_grants == []}
                id="access-unit-grants-empty"
                class="text-xs text-base-content/60"
              >
                No units granted —
              </p>
              <.form
                for={@unit_grant_form}
                id="access-unit-grant"
                phx-submit="put_unit_grant"
                class="flex flex-wrap items-end gap-3"
              >
                <Controls.field_picker
                  field={@unit_grant_form[:org_unit_id]}
                  label="Unit"
                  options={@unit_options}
                  prompt="Choose a unit"
                  required
                />
                <.button
                  id="access-save-unit-grant"
                  class="btn btn-soft btn-sm"
                  disabled={!@can_write_access}
                  phx-disable-with="Saving…"
                >Grant unit</.button>
              </.form>
            </div>

            <div :if={@audit_allowed?} class="space-y-3 border-t border-base-300 pt-4">
              <.button
                id={"access-offboarding-open-#{@selected_user.id}"}
                type="button"
                class="btn btn-ghost btn-sm"
                phx-click="offboarding"
                phx-value-id={@selected_user.id}
              >Offboarding impact</.button>
              <div :if={@offboarding} id="access-offboarding" class="space-y-2 text-sm">
                <p id="access-offboarding-summary" class="font-medium">
                  {@offboarding.user.email} · {length(@offboarding.keys)} keys · {length(
                    @offboarding.sessions
                  )} active browser {if length(@offboarding.sessions) == 1,
                    do: "session",
                    else: "sessions"}
                </p>
                <h3 class="font-medium">Effects of suspension</h3>
                <ul class="list-disc space-y-1 ps-5">
                  <li>Browser sessions end and outstanding sign-in links expire.</li>
                  <li>Suspension revokes active personal MCP tokens ({@offboarding.mcp_tokens}).</li>
                  <li>
                    Access through {length(@offboarding.project_grants)} active project grants and {length(
                      @offboarding.unit_grants
                    )} active unit grants stops while the account is inactive.
                  </li>
                </ul>
                <ul id="access-offboarding-keys" class="list-disc space-y-1 ps-5">
                  <li :for={key <- @offboarding.keys} id={"access-impact-key-#{key.id}"}>
                    <b class="break-all">{key.name}</b>
                    · {offboarding_relationship(key.relation)}
                    <.link
                      :if={
                        key.relation == :custodian and key.project_id in @offboarding.handoff_projects
                      }
                      id={"access-handoff-#{key.id}"}
                      navigate={~p"/me/keys?#{[handoff: key.id, custodian: @offboarding.user.id]}"}
                      class="link"
                    >Reassign responsible person<span class="sr-only"> for {key.name}</span></.link>
                  </li>
                  <li :for={key <- @offboarding.automation_keys}>
                    <b class="break-all">{key.name}</b>
                    · Platform key. It loses this account’s authority while the account is inactive.
                  </li>
                </ul>
                <ul id="access-offboarding-subscriptions" class="list-disc space-y-1 ps-5">
                  <li :for={account <- @offboarding.subscriptions}>
                    <b>{account.label}</b>
                    · Contributed subscription · {if account.state == "paused",
                      do: "already paused",
                      else: "pauses on suspension"}.
                  </li>
                </ul>
              </div>
            </div>
          </.editor_surface>

          <.editor_surface
            :if={@invite_open? and !@externally_managed}
            id="access-invite-dialog"
            narrow
            title={if @replacing_invitation, do: "Replace private link", else: "Invite Someone"}
            subtitle="Their email is verified before access"
            cancel_id="access-close-invite"
            cancel={JS.push("close_invite")}
            error={@flash["error"]}
          >
            <.form
              for={@invite_form}
              id="access-invite"
              phx-change="validate"
              phx-submit="invite"
              class="space-y-4"
            >
              <div :if={@replacing_invitation} class="space-y-2">
                <p>
                  Issue a new link for {@replacing_invitation.email}. The previous link will stop working.
                </p>
                <IxwayWeb.UserLive.Confirmation.invitation_review
                  review={@replacing_invitation.review}
                  show_deadline={false}
                />
                <input type="hidden" name="invite[review]" value="replacement" />
              </div>
              <div :if={!@replacing_invitation} class="space-y-4">
                <.input
                  field={@invite_form[:email]}
                  type="email"
                  label="Email address"
                  placeholder="teammate@example.com"
                  autocomplete="email"
                  required
                />
                <Controls.field_picker
                  field={@invite_form[:role]}
                  label="Role"
                  options={
                    role_options(
                      if @owner?, do: assignable_roles(@current_scope), else: @project_roles
                    )
                  }
                />
                <div>
                  <Controls.field_picker
                    field={@invite_form[:project_id]}
                    value={@invite_form[:project_id].value || ""}
                    label={
                      if invite_requires_project?(@owner?, @invite_form[:role].value),
                        do: "Project",
                        else: "Access scope"
                    }
                    options={
                      if(invite_requires_project?(@owner?, @invite_form[:role].value),
                        do: project_options(@projects),
                        else: [{"Organization", ""} | project_options(@projects)]
                      )
                    }
                    prompt={
                      if invite_requires_project?(@owner?, @invite_form[:role].value),
                        do: "Choose a project",
                        else: "Organization"
                    }
                    required={invite_requires_project?(@owner?, @invite_form[:role].value)}
                    disabled={@invite_form[:role].value in org_roles()}
                  />
                  <input
                    :if={@invite_form[:role].value in org_roles()}
                    type="hidden"
                    name="invite[project_id]"
                    value=""
                  />
                  <p class="text-xs text-base-content/60">
                    {invitation_scope_hint(
                      @invite_form[:role].value in org_roles(),
                      invite_requires_project?(@owner?, @invite_form[:role].value)
                    )}
                  </p>
                </div>
                <.disclosure_fields form={@invite_form} id="invite-disclosures" />
              </div>
              <.input
                :if={Ixway.Accounts.UserNotifier.invitation_delivery?()}
                field={@invite_form[:email_link]}
                type="checkbox"
                id="access-email-invitation"
                label="Email private link to recipient"
              />
              <div
                data-editor-actions
                class="flex flex-col gap-3 border-t border-base-300 pt-4 sm:flex-row sm:items-center sm:justify-between"
              >
                <p class="text-xs text-base-content/60">
                  You will receive a private link to share with the recipient.
                </p>
                <.button
                  id="access-create-invitation"
                  variant="primary"
                  disabled={
                    !@can_write_access or
                      (invite_requires_project?(@owner?, @invite_form[:role].value) and
                         @projects == [])
                  }
                  phx-disable-with="Creating…"
                >{if @replacing_invitation, do: "Replace invitation", else: "Create invitation"}</.button>
              </div>
            </.form>
          </.editor_surface>

          <.panel
            id="access-invitations-panel"
            title="Invitations Awaiting Acceptance"
            subtitle="Single use · 7 days"
          >
            <:info label="About invitation links">
              Links are private, single use, and valid for 7 days. Existing links cannot be retrieved.
            </:info>
            <div :if={@invitation_count > 0} class="min-w-0 max-w-full overflow-x-auto">
              <.live_component
                module={IxwayWeb.DataTable}
                id="access-invitations"
                rows={@invitations}
                row_id={& &1.id}
                label="Pending invitations"
              >
                <:col :let={invite} label="Recipient" sort={:email} width={360} min_width={280}>
                  <span class="block truncate text-sm" title={invite.email}>{invite.email}</span>
                </:col>
                <:col :let={invite} label="Role" field={:role} sort={&role_label(&1.role)}>
                  <span class="whitespace-nowrap text-xs">{role_label(invite.role)}</span>
                </:col>
                <:col
                  :let={invite}
                  label="Scope"
                  field={:project}
                  sort={
                    fn invite ->
                      if invite.project_id,
                        do: project_name(@projects, invite.project_id),
                        else: "Organization"
                    end
                  }
                >
                  <span class="text-sm">{if invite.project_id,
                    do: project_name(@projects, invite.project_id),
                    else: "Organization"}</span>
                </:col>
                <:col :let={invite} label="Expires" sort={:expires_at} width={224} min_width={224}>
                  <span class="whitespace-nowrap text-xs text-base-content/60">{expiry_label(
                    invite.expires_at
                  )}</span>
                </:col>
                <:col :let={invite} label="Actions">
                  <.invitation_actions invite={invite} can_write_access={@can_write_access} />
                </:col>
              </.live_component>
            </div>
            <div :if={@invitation_count == 0} id="access-invitations-empty">
              <.empty_state reason={:none_yet} title="No pending invitations">
                Use Invite when you are ready to add someone.
              </.empty_state>
            </div>
            <details :if={@expired_invitations != []} id="access-expired-invitations" class="mt-3">
              <summary class="cursor-pointer">
                Expired invitations ({length(@expired_invitations)})
              </summary>
              <ul class="divide-y divide-base-300">
                <li
                  :for={invite <- @expired_invitations}
                  class="flex flex-wrap items-center gap-3 py-2"
                >
                  <span>{invite.email} · {role_label(invite.role)} · {if invite.project_id,
                    do: project_name(@projects, invite.project_id),
                    else: "Organization"}</span>
                  <.invitation_actions invite={invite} can_write_access={@can_write_access} />
                </li>
              </ul>
            </details>
          </.panel>
        </div>

        <.editor_surface
          :if={@grant_open?}
          id="access-grant-editor"
          narrow
          title={grant_title(@selected_grant, @grant_prefill)}
          subtitle={
            if @selected_grant,
              do:
                account_email(@user_index, @selected_grant.user_id) <>
                  " · " <> project_name(@projects, @selected_grant.project_id)
          }
          cancel_id="access-close-grant"
          cancel={JS.push("close_grant")}
          error={@flash["error"]}
        >
          <.form
            for={@grant_form}
            id={if @selected_grant, do: "grant-update-#{@selected_grant.id}", else: "access-grant"}
            phx-change="validate"
            phx-submit="put_grant"
            class="space-y-4"
          >
            <div :if={!@selected_grant} class="grid gap-4 sm:grid-cols-2">
              <div :if={@grant_prefill["user_id"]}>
                <span class="label text-sm">Account</span>
                <p id="access-grant-account" class="break-all text-sm font-medium">
                  {account_email(@user_index, @grant_prefill["user_id"])}
                </p>
                <.input field={@grant_form[:user_id]} type="hidden" />
              </div>
              <Controls.field_picker
                :if={!@grant_prefill["user_id"]}
                field={@grant_form[:user_id]}
                label="Account"
                options={@user_options}
                prompt="Choose an account"
                required
              />
              <div :if={@grant_prefill["project_id"]}>
                <span class="label text-sm">Project</span>
                <p id="access-grant-project" class="break-all text-sm font-medium">
                  {project_name(@projects, @grant_prefill["project_id"])}
                </p>
                <.input field={@grant_form[:project_id]} type="hidden" />
              </div>
              <Controls.field_picker
                :if={!@grant_prefill["project_id"]}
                field={@grant_form[:project_id]}
                label="Project"
                options={project_options(@projects)}
                prompt="Choose a project"
                required
              />
            </div>
            <div :if={@selected_grant}>
              <.input field={@grant_form[:user_id]} type="hidden" />
              <.input field={@grant_form[:project_id]} type="hidden" />
              <input type="hidden" name="grant[version]" value={@selected_grant.lock_version} />
            </div>
            <div class="grid gap-4 sm:grid-cols-2">
              <.input
                field={@grant_form[:role]}
                type="select"
                label="Project role"
                options={role_options(@project_roles)}
              />
              <div>
                <.input
                  field={@grant_form[:expires_at]}
                  value={expiry_input(@grant_form[:expires_at].value)}
                  type="datetime-local"
                  label="Expires at (UTC)"
                />
                <p class="text-xs text-base-content/60">
                  Optional unless your own project access expires. You cannot grant access beyond your own expiry.
                </p>
              </div>
            </div>
            <.disclosure_fields form={@grant_form} id="grant-disclosures" />
            <div
              data-editor-actions
              class="flex flex-col gap-3 border-t border-base-300 pt-4 sm:flex-row sm:items-center sm:justify-between"
            >
              <p class="text-xs text-base-content/60">
                Project administrators can grant only permissions they currently hold.
              </p>
              <.button
                id="access-save-grant"
                variant="primary"
                disabled={!@can_write_access or @projects == [] or @user_count == 0}
                phx-disable-with="Saving…"
              >{if @selected_grant,
                do: "Save project access",
                else: grant_title(nil, @grant_prefill)}</.button>
            </div>
          </.form>
        </.editor_surface>
      </div>
    </Layouts.app>
    """
  end

  attr :invite, Invitation, required: true
  attr :can_write_access, :boolean, required: true

  defp invitation_actions(assigns) do
    ~H"""
    <Controls.row_menu
      id={"pending-invite-#{@invite.id}-menu"}
      label={"Actions for the invitation to #{@invite.email}"}
    >
      <:item
        id={"access-replace-invite-#{@invite.id}"}
        label="Replace private link"
        icon="hero-arrow-path"
        click="open_invite"
        values={%{id: @invite.id}}
        disabled={!@can_write_access}
      />
      <:item
        id={"access-revoke-invite-#{@invite.id}"}
        label="Revoke invitation"
        icon="hero-x-mark"
        click="revoke_invitation"
        values={%{id: @invite.id}}
        disabled={!@can_write_access}
        danger
        confirm={"Revoke the invitation for #{@invite.email}? The link will stop working."}
      />
    </Controls.row_menu>
    """
  end

  attr :form, Phoenix.HTML.Form, required: true
  attr :id, :string, required: true

  defp disclosure_fields(assigns) do
    assigns = assign(assigns, :fields, disclosures())

    ~H"""
    <details id={@id} class="rounded-box border border-base-300">
      <summary class="cursor-pointer px-3 py-3 text-sm font-medium">
        Disclosure permissions
        <span class="ml-1 text-xs font-normal text-base-content/50">Optional</span>
      </summary>
      <div class="space-y-3 border-t border-base-300 p-3">
        <p class="text-xs text-base-content/60">
          Roles do not automatically grant these permissions. Leave them off to limit sensitive data access.
        </p>
        <div :for={field <- @fields}>
          <.input field={@form[field]} type="checkbox" label={disclosure_label(field)} />
          <p class="pl-6 text-xs text-base-content/60">{disclosure_hint(field)}</p>
        </div>
      </div>
    </details>
    """
  end

  attr :status, :string, required: true

  defp account_status(assigns) do
    ~H"""
    <span class={[
      "badge badge-sm badge-outline whitespace-nowrap text-base-content",
      @status == "active" && "badge-success",
      @status == "suspended" && "badge-warning",
      @status == "closed" && "badge-error"
    ]}>{String.capitalize(@status)}</span>
    """
  end

  attr :id, :string, required: true
  attr :user, User, required: true
  attr :grants, :list, required: true
  attr :projects, :list, required: true

  # An account's projects on its row: "All projects" for an organization-wide
  # role, a chip per grant for two or fewer, a count beyond that.
  defp account_projects(assigns) do
    ~H"""
    <div id={@id} class="flex max-w-xs flex-wrap gap-1 text-xs">
      <%= cond do %>
        <% org_wide?(@user) -> %>
          <span class="badge badge-sm badge-outline whitespace-nowrap">All projects</span>
        <% @grants == [] -> %>
          <span class="text-base-content/60">—</span>
        <% length(@grants) <= 2 -> %>
          <span
            :for={grant <- @grants}
            class="badge badge-sm badge-ghost whitespace-nowrap"
            title={"#{project_name(@projects, grant.project_id)} · #{role_label(grant.role)}"}
          >
            {project_name(@projects, grant.project_id)} · {grant_role_short(grant.role)}
          </span>
        <% true -> %>
          <span title={Enum.map_join(@grants, ", ", &project_name(@projects, &1.project_id))}>
            {length(@grants)} projects
          </span>
      <% end %>
    </div>
    """
  end

  # A security administrator places accounts in any role but the two that
  # administer authority; the core refuses the rest, so the form omits them.
  defp assignable_roles(scope) do
    if actor_role(scope) == "security_admin",
      do: Access.security_delegable_roles(),
      else: Access.roles()
  end

  defp preset_options(scope) do
    names =
      if actor_role(scope) == "security_admin",
        do: Presets.names() -- [:owner, :security_admin, :platform_operator],
        else: Presets.names()

    for name <- names ++ [:custom] do
      {preset_label(name), Atom.to_string(name)}
    end
  end

  defp preset_label(:custom), do: "Custom"

  defp preset_label(name) do
    {:ok, %{label: label}} = Presets.resolve(name)
    label
  end

  # Roles that read every project without a project grant.
  defp org_wide?(user),
    do:
      user.role in ~w(owner operator) or
        (user.role in Access.org_reader_roles() and not user.unit_scoped)

  defp preset_summary(form) do
    yes = fn field ->
      if Ecto.Type.cast(:boolean, form[field].value) == {:ok, true}, do: "Yes", else: "No"
    end

    [
      {"Role", role_label(to_string(form[:role].value))},
      {"People", yes.(:people_read)},
      {"Content", yes.(:content_read)},
      {"Export aggregate", yes.(:export_aggregate)},
      {"Export content", yes.(:export_content)},
      {"Own content", yes.(:self_content)},
      {"Unit scope", yes.(:unit_scoped)}
    ]
  end

  defp offboarding_relationship(:owner),
    do: "Personal key. Stops authenticating while its owner is inactive."

  defp offboarding_relationship(:custodian),
    do:
      "App key. Can keep serving during suspension within its existing project access. Reassign before closing the account."

  defp offboarding_relationship(:issuer),
    do: "Issued by this account. Suspension alone does not change its current custody."

  defp invite_requires_project?(owner?, role), do: not owner? or role in ~w(project_admin analyst)

  defp unit_label(index, id), do: Map.get(index, id, "Unavailable unit")

  defp grant_title(%AccessGrant{}, _prefill), do: "Edit project access"
  defp grant_title(nil, %{"project_id" => _}), do: "Add member"
  defp grant_title(nil, %{"user_id" => _}), do: "Add to project"
  defp grant_title(nil, _prefill), do: "Add project access"

  defp role_options(roles), do: Enum.map(roles, &{role_label(&1), &1})
  # A project badge on an account's row is short; its title carries the full role.
  defp grant_role_short("project_admin"), do: "Admin"
  defp grant_role_short(role), do: role_label(role)

  defp status_options(true), do: [{"Active", "active"}]
  defp status_options(false), do: Enum.map(Access.statuses(), &{String.capitalize(&1), &1})
  defp project_options(projects), do: Enum.map(projects, &{&1.name, &1.id})

  defp invitation_scope_hint(true, _),
    do: "Owners and operators have an organization role. Project grants are managed separately."

  defp invitation_scope_hint(_, true),
    do: "Choose a project you manage. This role applies only to that project."

  defp invitation_scope_hint(_, _),
    do:
      "Choose Organization for an account role, or a project for access limited to that project."

  defp disclosure_label(:people_read), do: "Identify people in reports"
  defp disclosure_label(:content_read), do: "Read captured request content"
  defp disclosure_label(:export_aggregate), do: "Export usage and spend reports"
  defp disclosure_label(:export_content), do: "Export captured request content"

  defp disclosure_hint(:people_read),
    do: "Reveal account and key identities behind usage; aggregate totals remain separate."

  defp disclosure_hint(:content_read),
    do: "View stored prompts, responses, and other captured content."

  defp disclosure_hint(:export_aggregate),
    do: "Download aggregate reports within the account's accessible scope."

  defp disclosure_hint(:export_content),
    do:
      "Download captured content within the account's accessible scope. Content read permission is also required."

  defp expiry_label(nil), do: "No expiry"

  defp expiry_label(value) do
    label = IxwayWeb.TimeText.display(value, :minute)

    if DateTime.compare(value, DateTime.utc_now(:second)) == :gt,
      do: label,
      else: ["Expired · ", label]
  end

  defp expiry_input(%DateTime{} = value) do
    "datetime-local" |> Form.normalize_value(value) |> Phoenix.HTML.safe_to_string()
  end

  defp expiry_input(value), do: value
end
