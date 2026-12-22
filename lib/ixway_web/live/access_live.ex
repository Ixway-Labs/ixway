defmodule IxwayWeb.AccessLive do
  @moduledoc "Current scoped access inspection and freshly authorized account lifecycle actions."
  use IxwayWeb, :live_view

  import Ecto.Query
  import IxwayWeb.AccessLive.Options
  import IxwayWeb.RoleMatrix, only: [role_label: 1]

  alias Ecto.Changeset
  alias Ixway.{Access, Execution, Org}
  alias Ixway.Access.Presets
  alias Ixway.Accounts.{AccessGrant, Admission, Invitation, User}
  alias Ixway.Org.Unit
  alias Ixway.Repo
  alias IxwayWeb.Configure.AccessAudit
  alias IxwayWeb.Configure.AccessCredentials
  alias IxwayWeb.Configure.AccessSignin
  alias IxwayWeb.Configure.ProjectsTab
  alias IxwayWeb.Configure.Review
  alias IxwayWeb.Pagination

  @project_roles ~w(project_admin analyst member)
  # `IxwayWeb.Configure.AccessCredentials.events/0`, stated here so the guard
  # below needs no compile-time call into it; a test holds the two equal.
  @credential_events ~w(mint minted_view update_key dismiss_minted revoke filter_keys save_secret delete_secret)
  @projects_events ~w(select stage_setting stage_reset unstage_setting discard_draft open_review close_review save_draft verify_review new_project new_project_change new_project_cancel create_project)
  # `IxwayWeb.Configure.AccessSignin.events/0`, held equal by a test.
  @signin_events ~w(stage_setting stage_reset unstage_setting discard_draft open_review close_review save_draft verify_review restore_setting)
  # `IxwayWeb.Configure.AccessAudit.events/0`, held equal by a test.
  @audit_events ~w(audit_filter audit_more audit_show audit_drop audit_clear)

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if IxwayWeb.AccessPolicy.access_page?(scope) do
      {:ok,
       socket
       |> assign(
         externally_managed: Ixway.ManagedPolicy.managed?(),
         access_manager?: can_manage?(scope),
         credential_admin?: AccessCredentials.credentials?(scope),
         secret_manager?: AccessCredentials.secrets?(scope),
         signin_manager?: AccessSignin.visible?(scope)
       )
       |> assign(
         page_title: "Access",
         invitation: nil,
         invitation_delivery: :manual,
         replacing_invitation: nil,
         selected_user_id: nil,
         selected_grant_id: nil,
         search: "",
         paging: Pagination.new(),
         tab: "accounts",
         offboarding: nil,
         invite_form: invite_form(%{}),
         invite_open?: false,
         grant_open?: false,
         grant_prefill: %{},
         grant_form: grant_form(nil)
       )
       |> refresh_write_access(scope)
       |> AccessAudit.init()
       |> AccessCredentials.init()
       |> AccessSignin.init()
       |> refresh()}
    else
      {:ok,
       socket
       |> put_flash(:error, "Access management is outside your permissions.")
       |> redirect(to: IxwayWeb.AccessPolicy.landing_path(socket.assigns.current_scope))}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    visible = Enum.map(tabs(socket.assigns), & &1.id)
    # A retired tab's address (`?tab=signin`) opens the tab that replaced it.
    requested = IxwayWeb.Configure.tab_for("access", params["tab"])
    tab = if requested in visible, do: requested, else: List.first(visible)

    # Security's draft stays while the reader visits another tab; only the
    # review dialog closes (`IxwayWeb.Configure.Review`). The audit log's
    # rows leave the page with its tab, so it reads them again on return.
    socket =
      if tab == socket.assigns.tab,
        do: socket,
        else: socket |> Review.close() |> AccessAudit.leave()

    socket = assign(socket, :tab, tab)

    {:noreply, open_tab(socket, tab, params)}
  end

  defp open_tab(socket, "audit", params), do: AccessAudit.open(socket, params)
  defp open_tab(socket, "credentials", params), do: AccessCredentials.open(socket, params)
  defp open_tab(socket, "secrets", params), do: AccessCredentials.open_secrets(socket, params)
  defp open_tab(socket, "security", params), do: AccessSignin.open(socket, params)

  defp open_tab(socket, "projects", params),
    do: socket |> ProjectsTab.load() |> ProjectsTab.restore(params["draft"])

  defp open_tab(socket, _other, _params), do: socket

  @impl true
  defdelegate render(assigns), to: IxwayWeb.AccessLive.Page

  @impl true
  # Access › Credentials and Secrets answer their own events; each write is
  # checked again by the context it calls (`Keys`, `Secrets`).
  def handle_event(event, params, socket) when event in @credential_events,
    do: AccessCredentials.handle_event(event, params, socket)

  # Access › Projects answers its own events (ADR-0250); every write behind
  # them is checked by its context.
  def handle_event(event, params, %{assigns: %{tab: "projects", projects_tab: _}} = socket)
      when event in @projects_events,
      do: ProjectsTab.handle_event(event, params, socket)

  # Access › Security stages setting rows into the one review bar; each write
  # is `Settings.put_checked/5` under `configure_signin`.
  def handle_event(event, params, %{assigns: %{tab: "security", signin_manager?: true}} = socket)
      when event in @signin_events,
      do: AccessSignin.handle_event(event, params, socket)

  # Access › Audit log reads only; each event and each read checks the
  # reader may see the log.
  def handle_event(event, params, socket) when event in @audit_events,
    do: AccessAudit.handle_event(event, params, socket)

  # An account opens for whoever manages it: an owner's full editor, or a
  # project administrator's view of the account's grants in their projects.
  def handle_event("select", %{"kind" => "account", "id" => id}, socket) do
    socket = refresh(socket)
    user = Map.get(socket.assigns.user_index, id)

    user =
      if (socket.assigns.access_manager? and user) &&
           manageable?(socket.assigns.current_scope, user),
         do: user

    {:noreply, assign_account_editor(socket, user)}
  end

  def handle_event("select", %{"kind" => "grant", "id" => id}, socket),
    do: handle_event("open_grant", %{"id" => id}, socket)

  # The project access dialog, for one grant or a new one. A new grant may
  # arrive with its account or its project chosen (an account's "Add to
  # project", a project's "Add member"); either must be one this page lists
  # for the viewer, and `Access.put_grant/4` checks the write again.
  def handle_event("open_grant", %{"id" => id}, socket) when is_binary(id) do
    socket = refresh(socket)

    case socket.assigns.access_manager? && Map.get(socket.assigns.grant_index, id) do
      %AccessGrant{} = grant ->
        {:noreply,
         socket |> assign(grant_open?: true, grant_prefill: %{}) |> assign_grant_editor(grant)}

      _ ->
        grant_refused(socket)
    end
  end

  def handle_event("open_grant", params, socket) when is_map(params) do
    socket = refresh(socket)

    prefill =
      for {key, value} <- Map.take(params, ~w(user_id project_id)),
          value != "",
          into: %{},
          do: {key, value}

    if socket.assigns.access_manager? and socket.assigns.projects != [] and
         offered_prefill?(socket.assigns, prefill) do
      {:noreply,
       socket
       |> assign(grant_open?: true, grant_prefill: prefill, selected_grant_id: nil)
       |> assign_grant_editor(nil)}
    else
      grant_refused(socket)
    end
  end

  def handle_event("close_grant", _params, socket),
    do:
      {:noreply,
       socket
       |> assign(grant_open?: false, grant_prefill: %{})
       |> assign_grant_editor(nil)}

  def handle_event("open_invite", %{"id" => id}, socket) do
    rows = socket.assigns.invitations ++ socket.assigns.expired_invitations

    case Enum.find(rows, &(&1.id == id)) do
      nil ->
        invalid_event(socket)

      invite ->
        replacement = %{id: id, email: invite.email, review: Admission.review(invite)}

        {:noreply,
         assign(socket,
           invite_open?: true,
           replacing_invitation: replacement,
           invite_form: invite_form(%{})
         )}
    end
  end

  def handle_event("open_invite", _params, socket) do
    {:noreply,
     if(socket.assigns.access_manager? and not Ixway.ManagedPolicy.managed?(),
       do:
         assign(socket,
           invite_open?: true,
           replacing_invitation: nil,
           invite_form: invite_form(%{})
         ),
       else: socket
     )}
  end

  def handle_event("close_invite", _params, socket),
    do: {:noreply, assign(socket, invite_open?: false, invite_form: invite_form(%{}))}

  # From the row menu it opens the account first, so the impact reads beside
  # the account it describes.
  def handle_event("offboarding", %{"id" => id}, socket) do
    user = Map.get(socket.assigns.user_index, id)

    socket =
      if (socket.assigns.audit_allowed? and user) && socket.assigns.selected_user_id != id,
        do: assign_account_editor(socket, user),
        else: socket

    scope = socket.assigns.current_scope

    case user && socket.assigns.selected_user_id == id && Access.offboarding_impact(scope, id) do
      {:ok, impact} ->
        handoff_projects = Access.projects(scope, :project_configure)

        {:noreply,
         assign(socket, :offboarding, Map.put(impact, :handoff_projects, handoff_projects))}

      _ ->
        {:noreply,
         socket
         |> assign(:offboarding, nil)
         |> put_flash(:error, "Offboarding impact is outside your permissions.")}
    end
  end

  def handle_event("put_unit_grant", %{"unit_grant" => %{"org_unit_id" => unit_id}}, socket) do
    user = socket.assigns.selected_user

    case user && Access.put_unit_grant(socket.assigns.current_scope, user.id, unit_id) do
      {:ok, _} ->
        {:noreply, socket |> refresh() |> put_flash(:info, "Business unit granted.")}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Unit access could not be granted. It needs a unit-capable account and your current permissions."
         )}
    end
  end

  def handle_event("revoke_unit_grant", %{"id" => id}, socket) do
    case Access.revoke_unit_grant(socket.assigns.current_scope, id) do
      {:ok, _} ->
        {:noreply, socket |> refresh() |> put_flash(:info, "Business unit access revoked.")}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Unit access changed or this action is outside your permissions. Reload before retrying."
         )}
    end
  end

  def handle_event("dismiss_token", _params, socket),
    do: {:noreply, assign(socket, :invitation, nil)}

  def handle_event("filter", %{"search" => %{"query" => query}}, socket) when is_binary(query) do
    {:noreply,
     socket
     |> assign(
       search: String.slice(query, 0, 160),
       paging: Pagination.to_page(socket.assigns.paging, 1)
     )
     |> page_users()}
  end

  def handle_event(event, params, socket) when event in ~w(paginate page_size) do
    state = Pagination.apply_event(%{"access-users" => socket.assigns.paging}, params)
    {:noreply, socket |> assign(:paging, state["access-users"]) |> page_users()}
  end

  def handle_event(event, %{"invite" => params}, socket) when event in ~w(validate invite),
    do: dispatch_form(event, :invite, params, socket)

  def handle_event(
        "validate",
        %{"account" => params, "_target" => ["account", "preset"]},
        socket
      ),
      do: dispatch_form("validate", :account, apply_preset(params, socket), socket)

  def handle_event(event, %{"account" => params}, socket) when event in ~w(validate update_user),
    do: dispatch_form(event, :account, params, socket)

  def handle_event(event, %{"grant" => params}, socket) when event in ~w(validate put_grant),
    do: dispatch_form(event, :grant, params, socket)

  def handle_event("suspend", %{"id" => id, "version" => version}, socket) do
    with version when is_integer(version) <- parse_version(version),
         {:ok, _} <-
           Access.update_user(socket.assigns.current_scope, id, %{status: "suspended"}, version) do
      {:noreply,
       socket
       |> refresh()
       |> put_flash(
         :info,
         "Account suspended. Its browser sessions ended and personal MCP tokens were revoked. " <>
           "App keys can continue serving within existing project access. Review their responsible person."
       )}
    else
      {:error, :self_deactivation} ->
        self_deactivation(socket)

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Access changed or the last active owner cannot be suspended. Reload before retrying."
         )}
    end
  end

  def handle_event("revoke_grant", %{"id" => id, "version" => version}, socket) do
    with version when is_integer(version) <- parse_version(version),
         {:ok, _} <- Access.revoke_grant(socket.assigns.current_scope, id, version) do
      {:noreply, socket |> refresh() |> put_flash(:info, "Project access revoked.")}
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Project access changed or this action is outside your permissions. Reload before retrying."
         )}
    end
  end

  def handle_event("revoke_invitation", %{"id" => id}, socket) do
    case Admission.revoke_invitation(socket.assigns.current_scope, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> refresh()
         |> put_flash(:info, "Invitation revoked. The link is no longer valid.")}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Invitation changed or this action is outside your permissions. Reload before retrying."
         )}
    end
  end

  def handle_event(_event, _params, socket), do: invalid_event(socket)

  @impl true
  # A draft carried through sign-in saves through the same checked command as
  # the Save button (`IxwayWeb.Configure.Review.restore/2`).
  def handle_info(:resume_review, socket),
    do: AccessSignin.handle_event("save_draft", %{}, socket)

  def handle_info({Ixway.Operator.SettingsCache, _origin, {:changed, key}}, socket),
    do: {:noreply, AccessSignin.refresh(socket, key)}

  # A project created on the Projects tab joins the grantable projects.
  def handle_info(:refresh_access, socket), do: {:noreply, refresh(socket)}

  def handle_info(message, socket), do: AccessCredentials.handle_info(message, socket)

  defp dispatch_form(event, kind, params, socket) do
    if scalar_form?(params),
      do: handle_form_event(event, kind, params, socket),
      else: invalid_event(socket)
  end

  defp scalar_form?(params) when is_map(params) do
    Enum.all?(params, fn {key, value} ->
      is_binary(key) and
        (is_binary(value) or is_boolean(value) or is_number(value) or is_nil(value))
    end)
  end

  defp scalar_form?(_params), do: false

  defp invalid_event(socket),
    do:
      {:noreply,
       put_flash(socket, :error, "This action contains invalid values. Check the form and retry.")}

  defp handle_form_event("validate", :invite, params, socket),
    do: {:noreply, assign(socket, :invite_form, invite_form(normalize_invite(params)))}

  defp handle_form_event("validate", :account, params, socket),
    do: {:noreply, assign_account_form(socket, params)}

  defp handle_form_event("validate", :grant, params, socket),
    do: {:noreply, assign(socket, :grant_form, grant_form(socket.assigns.selected_grant, params))}

  defp handle_form_event("invite", :invite, params, socket) do
    params = normalize_invite(params)
    socket = assign(socket, :invite_form, invite_form(params))

    scope = socket.assigns.current_scope

    result =
      case socket.assigns.replacing_invitation do
        %{id: id} -> Admission.replace_invitation(scope, id)
        nil -> invite(scope, params, socket.assigns.owner?)
      end

    case result do
      {:ok, {_invitation, token}} ->
        delivery =
          if params["email_link"] == "true",
            do:
              Admission.deliver_invitation(
                scope,
                token,
                &url(~p"/users/register?invitation=#{&1}")
              ),
            else: :manual

        message =
          if socket.assigns.replacing_invitation,
            do: "New invitation created. The previous link no longer works.",
            else: "Invitation created. Keep the private link for the recipient."

        {:noreply,
         socket
         |> refresh()
         |> assign(
           invitation: token,
           invitation_delivery: delivery,
           replacing_invitation: nil,
           invite_form: invite_form(%{}),
           invite_open?: false
         )
         |> put_flash(:info, message)}

      {:error, :project_required} ->
        {:noreply, put_flash(socket, :error, "Choose a project for this invitation.")}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Invitation could not be created. Check the email, scope, and permissions; your entries have been kept."
         )}
    end
  end

  defp handle_form_event("update_user", :account, params, socket) do
    socket = assign_account_form(socket, params)

    with version when is_integer(version) <- parse_version(params["version"]),
         {:ok, _} <- save_account(socket, params, version) do
      {:noreply,
       socket
       |> assign(selected_user_id: nil)
       |> refresh()
       |> put_flash(:info, "Account permissions saved.")}
    else
      {:error, :self_deactivation} ->
        self_deactivation(socket)

      {:error, %Changeset{}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Account permissions could not be saved. Check the highlighted fields; your entries have been kept."
         )}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Account access changed or this action is outside your permissions. Your entries have been kept; reload before retrying."
         )}
    end
  end

  defp handle_form_event("put_grant", :grant, params, socket) do
    socket = assign(socket, :grant_form, grant_form(socket.assigns.selected_grant, params))
    params = normalize_expiry(params)

    with {:ok, version} <- grant_version(params),
         {:ok, _} <-
           Access.put_grant(socket.assigns.current_scope, params["user_id"], params, version) do
      {:noreply,
       socket
       |> assign(selected_grant_id: nil, grant_open?: false, grant_prefill: %{})
       |> refresh()
       |> put_flash(:info, "Project access saved.")}
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Project access changed or exceeds your permissions. Your entries have been kept; reload before retrying."
         )}
    end
  end

  defp grant_refused(socket),
    do:
      {:noreply,
       socket
       |> assign(grant_open?: false, grant_prefill: %{})
       |> assign_grant_editor(nil)
       |> put_flash(:error, "That account or project is outside your access.")}

  defp offered_prefill?(assigns, prefill) do
    Enum.all?(prefill, fn
      {"user_id", id} -> Map.has_key?(assigns.user_index, id)
      {"project_id", id} -> Enum.any?(assigns.projects, &(&1.id == id))
    end)
  end

  defp self_deactivation(socket),
    do:
      {:noreply,
       put_flash(
         socket,
         :error,
         "You cannot deactivate your own account. Ask another organization owner."
       )}

  defp can_manage?(scope), do: IxwayWeb.AccessPolicy.access_management_read?(scope)

  # An account the signed-in security administrator may not touch is not offered.
  defp viewer(scope), do: {actor_role(scope), scope.user.id}
  defp manageable?(scope, user), do: manageable_by?(viewer(scope), user)

  # Picking a preset fills the role and every bit it resolves to, which the
  # form then shows. An owner keeps the bits the account already holds: they
  # are "as granted", not a bundle.
  defp apply_preset(params, socket) do
    case Presets.resolve(params["preset"]) do
      {:ok, %{role: "owner"}} ->
        Map.put(params, "role", "owner")

      {:ok, settings} ->
        bits = Map.new(settings.user_bits, fn {bit, on} -> {Atom.to_string(bit), on} end)

        params
        |> Map.merge(bits)
        |> Map.merge(%{
          "role" => settings.role,
          "self_content" => settings.self_content,
          "unit_scoped" => keep_unit_scope(settings.role, socket.assigns.selected_user)
        })

      _ ->
        params
    end
  end

  defp keep_unit_scope(role, user),
    do: role in Access.unit_roles() and not is_nil(user) and user.unit_scoped

  # A preset the owner picked, left unadjusted, is applied as one audited
  # command. Any adjusted bit is written as typed.
  defp save_account(socket, params, version) do
    scope = socket.assigns.current_scope

    case chosen_preset(socket, params) do
      nil ->
        Access.update_user(scope, params["id"], params, version)

      arg ->
        with {:ok, updated} <-
               Presets.apply(scope, %User{id: params["id"], access_version: version}, arg),
             do: follow_status(scope, updated, params["status"])
    end
  end

  defp follow_status(_scope, updated, status) when status in [nil, updated.status],
    do: {:ok, updated}

  defp follow_status(scope, updated, status),
    do: Access.update_user(scope, updated.id, %{status: status}, updated.access_version)

  defp chosen_preset(socket, params) do
    user = socket.assigns.selected_user
    picked = params["preset"]
    changed? = picked not in [nil, "", "custom", "owner", socket.assigns.account_preset_stored]

    with true <- changed?,
         {:ok, settings} <- Presets.resolve(picked),
         ^picked <- Atom.to_string(detect_applied(user, params, socket)) do
      if params["unit_scoped"] in ["true", true] and settings.role in Access.unit_roles(),
        do: {picked, unit_scoped: true},
        else: picked
    else
      _ -> nil
    end
  end

  defp detect_applied(user, params, socket),
    do: Presets.detect(apply_account_params(user, params), user_grants(socket, user))

  defp apply_account_params(user, params) do
    user
    |> Changeset.cast(params, [:role, :self_content, :unit_scoped] ++ disclosures(),
      empty_values: []
    )
    |> Changeset.apply_changes()
  end

  defp user_grants(socket, user),
    do: for({_id, grant} <- socket.assigns.grant_index, grant.user_id == user.id, do: grant)

  @doc "Refresh the access editor's write controls after the current scope is checked."
  @spec refresh_write_access(
          socket :: Phoenix.LiveView.Socket.t(),
          scope :: Ixway.Accounts.Scope.t()
        ) ::
          Phoenix.LiveView.Socket.t()
  def refresh_write_access(socket, scope),
    do: assign(socket, can_write_access: can_write?(scope), viewer: viewer(scope))

  defp can_write?(scope),
    do:
      Access.allowed?(scope, :access_manage) or
        Enum.any?(
          Access.projects(scope, :access_manage),
          &Access.allowed?(scope, :access_manage, &1)
        )

  defp refresh(socket) do
    scope = socket.assigns.current_scope
    owner? = Access.delegation_allowed?(scope, nil)
    projects = Execution.list_projects(scope, :access_manage)
    ids = Enum.map(projects, & &1.id)
    users = users(owner?, ids)
    grants = Access.project_grants(scope)

    invitations =
      Repo.all(
        from i in Invitation,
          where: is_nil(i.accepted_at) and is_nil(i.revoked_at),
          where: ^owner? or i.project_id in ^ids,
          order_by: [desc: i.inserted_at]
      )

    now = DateTime.utc_now(:second)

    {pending, expired} =
      Enum.split_with(invitations, &(DateTime.compare(&1.expires_at, now) == :gt))

    units = unit_options()
    user_index = Map.new(users, &{&1.id, &1})
    grant_index = Map.new(grants, &{&1.id, &1})

    socket
    |> assign(
      projects: projects,
      user_index: user_index,
      user_options: Enum.map(users, &{&1.email, &1.id}),
      user_count: length(users),
      grant_index: grant_index,
      user_grants:
        grants
        |> Enum.sort_by(&project_name(projects, &1.project_id))
        |> Enum.group_by(& &1.user_id),
      project_members:
        grants
        |> Enum.sort_by(&account_email(user_index, &1.user_id))
        |> Enum.group_by(& &1.project_id),
      people: if(owner?, do: Org.people_for_users(Enum.map(users, & &1.id)), else: %{}),
      invitation_count: length(pending),
      invitations: pending,
      expired_invitations: expired,
      owner?: owner?,
      audit_allowed?: Access.org_access_manager?(scope),
      unit_options: units,
      unit_grant_form: to_form(%{"org_unit_id" => ""}, as: "unit_grant"),
      project_roles: @project_roles
    )
    |> assign(:unit_index, Map.new(units, fn {label, id} -> {id, label} end))
    |> assign_account_editor(Map.get(user_index, socket.assigns.selected_user_id))
    |> keep_grant_editor()
    |> page_users()
  end

  defp users(true, _ids), do: Repo.all(from u in User, order_by: u.email)

  defp users(false, ids),
    do:
      Repo.all(
        from u in User,
          join: g in AccessGrant,
          on: g.user_id == u.id,
          where: g.project_id in ^ids,
          distinct: true,
          order_by: u.email
      )

  defp page_users(socket) do
    query = String.downcase(socket.assigns.search)

    users =
      socket.assigns.user_index
      |> Map.values()
      |> Enum.sort_by(& &1.email)
      |> Enum.filter(&account_matches?(&1, query))

    {visible, meta} = Pagination.page(users, socket.assigns.paging)

    socket
    |> assign(
      users_page: meta,
      search_form: to_form(%{"query" => socket.assigns.search}, as: "search")
    )
    |> stream(:users, visible, reset: true, dom_id: &"access-user-#{&1.id}")
  end

  defp account_matches?(user, query),
    do:
      Enum.any?(
        [user.email, user.role, role_label(user.role), user.status],
        &String.contains?(String.downcase(&1), query)
      )

  defp assign_account_editor(socket, user) do
    socket
    |> assign(selected_user: user, selected_user_id: user && user.id)
    |> assign(:account_preset_stored, user && stored_preset(socket, user))
    |> assign(:offboarding, nil)
    |> assign_unit_grants(user)
    |> assign_account_form(%{})
  end

  defp stored_preset(socket, user),
    do: user |> Presets.detect(user_grants(socket, user)) |> Atom.to_string()

  defp assign_unit_grants(socket, user) do
    grants =
      with %User{role: role} when role in ~w(analyst finance leader) <- user,
           {:ok, grants} <- Access.unit_grants(socket.assigns.current_scope, user.id) do
        grants
      else
        _ -> nil
      end

    assign(socket, unit_grants: grants || [], unit_grants_visible?: not is_nil(grants))
  end

  defp unit_options do
    Repo.all(
      from u in Unit, where: u.status == "active", order_by: u.path, select: {u.path, u.id}
    )
  end

  defp assign_account_form(%{assigns: %{selected_user: nil}} = socket, _params),
    do: assign(socket, :account_form, nil)

  defp assign_account_form(socket, params) do
    user = socket.assigns.selected_user

    changeset =
      user
      |> Changeset.cast(params, [:role, :status, :self_content, :unit_scoped] ++ disclosures(),
        empty_values: []
      )
      |> Changeset.validate_required([:role, :status])
      |> Changeset.validate_inclusion(:role, Access.roles())
      |> Changeset.validate_inclusion(:status, Access.statuses())

    action = if map_size(params) == 0, do: nil, else: :validate
    applied = Changeset.apply_changes(changeset)

    preset = applied |> Presets.detect(user_grants(socket, user)) |> Atom.to_string()
    socket = assign(socket, :account_preset, preset)

    assign(
      socket,
      :account_form,
      to_form(changeset, as: "account", id: "account-#{user.id}", action: action)
    )
  end

  defp assign_grant_editor(socket, grant),
    do:
      assign(socket,
        selected_grant: grant,
        selected_grant_id: grant && grant.id,
        grant_form: grant_form(grant, if(grant, do: %{}, else: socket.assigns.grant_prefill))
      )

  # A refresh keeps the open grant dialog, closing it if its grant is gone.
  defp keep_grant_editor(%{assigns: %{selected_grant_id: nil}} = socket),
    do: assign_grant_editor(socket, nil)

  defp keep_grant_editor(socket) do
    case Map.get(socket.assigns.grant_index, socket.assigns.selected_grant_id) do
      nil -> socket |> assign(grant_open?: false, grant_prefill: %{}) |> assign_grant_editor(nil)
      grant -> assign_grant_editor(socket, grant)
    end
  end

  defp invite_form(params),
    do:
      to_form(
        Map.merge(
          Map.new(disclosures(), &{to_string(&1), false})
          |> Map.merge(%{"email" => "", "role" => "member", "project_id" => ""}),
          params
        ),
        as: "invite",
        id: "invite"
      )

  defp grant_form(grant, params \\ %{}),
    do:
      to_form(AccessGrant.changeset(grant || %AccessGrant{}, normalize_expiry(params)),
        as: "grant",
        id: if(grant, do: "grant-#{grant.id}", else: "grant")
      )

  defp invite(scope, params, owner?) do
    if is_nil(params["project_id"]) and
         (not owner? or params["role"] in ~w(project_admin analyst)),
       do: {:error, :project_required},
       else: Access.invite(scope, params)
  end

  defp normalize_invite(params) do
    cond do
      params["role"] in org_roles() -> Map.delete(params, "project_id")
      params["project_id"] == "" -> Map.delete(params, "project_id")
      true -> params
    end
  end

  defp parse_version(value) when is_binary(value) do
    case Integer.parse(value) do
      {version, ""} when version > 0 -> version
      _ -> nil
    end
  end

  defp parse_version(_value), do: nil

  defp grant_version(params) do
    case Map.fetch(params, "version") do
      :error -> {:ok, nil}
      {:ok, value} -> validate_grant_version(parse_version(value))
    end
  end

  defp validate_grant_version(version) when is_integer(version), do: {:ok, version}
  defp validate_grant_version(_version), do: {:error, :invalid_version}

  defp normalize_expiry(%{"expires_at" => ""} = params), do: Map.put(params, "expires_at", nil)

  defp normalize_expiry(%{"expires_at" => expiry} = params)
       when is_binary(expiry) and byte_size(expiry) == 16,
       do: Map.put(params, "expires_at", expiry <> ":00Z")

  defp normalize_expiry(params), do: params
end
