defmodule IxwayWeb.Configure.ProjectsTab do
  @moduledoc """
  Settings › Access › Projects (ADR-0250): each project's envelope, set by
  organization admins, and what its project admins set inside it.

  `IxwayWeb.AccessLive` renders `tab/1` and hands this module the tab's
  events. The state lives in one assign, `:projects_tab`, so the page's other
  tabs keep theirs.

  ## One save, through the review bar (ADR-0248 decision 2)

  Every control stages a change into the tab's draft; `IxwayWeb.Configure.Review`'s
  bar counts it and its dialog lists each change as before → after. Save runs
  the draft as one checked command (`Ixway.Commands.run_committed/5`): every
  write goes through its context's own authority check —
  `Ixway.Execution.update_envelope/4` for the envelope (organization admins
  only), `update_project/4` for the key ceilings (wider needs an
  organization admin), `update_project_default/4`, `ProjectProfiles` and
  `Ixway.Gateway.Keys.update_key/4` for what a project admin sets — so the
  first refusal rolls the whole review back and the dialog names it.

  Staging refuses a change the viewer's role cannot make, so the page says so
  at once; the server's refusal at save is what holds against a forged event.

  ## Who sees what

  An organization admin (`operator_manage`) sees every project, disabled ones
  included, and edits its envelope. A project admin (`project_configure` on a
  project) sees only their own projects, with the envelope read-only and the
  "inside the envelope" controls live. Nothing here reaches organization or
  instance settings. There are no allocation controls: they wait on
  hierarchical budgets.
  """

  use IxwayWeb, :html

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveView, only: [put_flash: 3]

  import IxwayWeb.Configure.ProjectsTab.Draft

  alias Ixway.{Access, Execution, Repo}
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Execution.{Project, ProjectPresentation, ProjectProfiles}
  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Operator.SettingPresentation
  alias Ixway.Query.Scope, as: QueryScope
  alias IxwayWeb.Configure.{ChangeLog, ProjectCreate, Review, Save}

  @windows [{"Daily", "daily"}, {"Weekly", "weekly"}, {"Monthly", "monthly"}]

  @doc "The events this tab answers, once `AccessLive` has routed them here."
  @spec events() :: [String.t()]
  def events, do: ["select" | Review.events()] ++ ProjectCreate.events()

  @doc "Loads the tab, keeping a draft and the selection across reloads."
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket) do
    previous = socket.assigns[:projects_tab] || %{}
    current = Access.current(socket.assigns.current_scope)
    org_admin? = role?(current, :operator_manage, nil)

    projects =
      if org_admin?,
        do: Execution.deployment_projects(),
        else:
          Enum.filter(Execution.deployment_projects(), &role?(current, :project_configure, &1.id))

    selected =
      case Enum.find(projects, &(&1.id == previous[:selected])) do
        nil ->
          projects
          |> Enum.find(&(&1.id == Project.default_id()))
          |> Kernel.||(List.first(projects))

        project ->
          project
      end

    assign(socket, :projects_tab, %{
      projects: projects,
      selected: selected && selected.id,
      org_admin?: org_admin?,
      admin_of:
        projects |> Enum.filter(&role?(current, :project_configure, &1.id)) |> MapSet.new(& &1.id),
      key_counts: key_counts(),
      admin_counts: admin_counts(),
      keys: selected_keys(socket.assigns.current_scope, selected),
      profiles: if(selected, do: ProjectProfiles.list(selected.id), else: []),
      history: if(selected, do: ChangeLog.history("project", selected.id), else: []),
      models: model_options(),
      org_profiles: org_profiles(),
      draft: Map.get(previous, :draft, %{}),
      errors: Map.get(previous, :errors, %{}),
      review: if(previous[:reopen_review], do: :review),
      review_trigger: false,
      refusal: nil
    })
  end

  defp role?(nil, _action, _project_id), do: false
  defp role?(current, action, project_id), do: Access.permitted_for?(current, action, project_id)

  defp key_counts do
    Repo.all(
      from k in Key,
        where: k.status == "active",
        group_by: k.project_id,
        select: {k.project_id, count(k.id)}
    )
    |> Map.new()
  end

  defp admin_counts do
    now = DateTime.utc_now()

    Repo.all(
      from g in AccessGrant,
        where: g.role == "project_admin" and (is_nil(g.expires_at) or g.expires_at > ^now),
        group_by: g.project_id,
        select: {g.project_id, count(g.id)}
    )
    |> Map.new()
  end

  defp selected_keys(_scope, nil), do: []

  defp selected_keys(scope, project) do
    scope
    |> Keys.list_keys()
    |> Enum.filter(&(&1.project_id == project.id and &1.status == "active"))
  end

  defp model_options, do: ProjectPresentation.served_models()

  defp org_profiles do
    owners = Registry.intent_owners()
    for intent <- Registry.intents(), not Map.has_key?(owners, intent.name), do: intent.name
  end

  ## Events

  @doc "Answers one of `events/0`."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event(event, params, socket)
      when event in ~w(new_project new_project_change new_project_cancel create_project),
      do: ProjectCreate.handle_event(event, params, socket)

  def handle_event("select", %{"kind" => "project", "id" => id}, socket) do
    state = socket.assigns.projects_tab

    if Enum.any?(state.projects, &(&1.id == id)),
      do: {:noreply, socket |> update_state(&Map.put(&1, :selected, id)) |> load()},
      else: {:noreply, put_flash(socket, :error, "That project is outside your access.")}
  end

  def handle_event("stage_setting", %{"project_change" => %{} = params}, socket),
    do: {:noreply, stage(socket, params)}

  def handle_event("stage_setting", %{"change" => _} = params, socket),
    do: {:noreply, stage(socket, params)}

  def handle_event("unstage_setting", %{"key" => key}, socket) do
    socket = update_state(socket, &%{&1 | draft: Map.delete(&1.draft, key), refusal: nil})
    state = socket.assigns.projects_tab

    {:noreply,
     if(state.draft == %{}, do: update_state(socket, &%{&1 | review: nil}), else: socket)}
  end

  def handle_event("discard_draft", _params, socket) do
    {:noreply,
     socket
     |> update_state(&%{&1 | draft: %{}, errors: %{}, review: nil, refusal: nil})
     |> put_flash(:info, "Changes discarded. Nothing was saved.")}
  end

  def handle_event("open_review", _params, socket) do
    state = socket.assigns.projects_tab

    {:noreply,
     if(state.draft == %{},
       do: socket,
       else: update_state(socket, &%{&1 | review: :review, refusal: nil})
     )}
  end

  def handle_event("close_review", _params, socket),
    do: {:noreply, update_state(socket, &%{&1 | review: nil, review_trigger: false})}

  def handle_event("verify_review", _params, socket) do
    {:noreply, update_state(socket, &%{&1 | review_trigger: &1.review == :verify})}
  end

  def handle_event("save_draft", _params, socket), do: {:noreply, save(socket)}

  def handle_event(_event, _params, socket),
    do:
      {:noreply, put_flash(socket, :error, "That change could not be read. Nothing was staged.")}

  defp update_state(socket, fun),
    do: assign(socket, :projects_tab, fun.(socket.assigns.projects_tab))

  ## Staging

  defp stage(socket, %{"change" => change} = params) do
    state = socket.assigns.projects_tab

    with {:ok, project} <- staged_project(state, params),
         :ok <- may_stage(state, project, change),
         {:ok, entry} <- entry(state, project, change, params) do
      put_entry(socket, entry)
    else
      {:error, :forbidden} ->
        put_flash(socket, :error, "That change is outside your role. Nothing was staged.")

      {:error, {key, sentence}} ->
        update_state(socket, &%{&1 | errors: Map.put(&1.errors, key, sentence)})

      _unreadable ->
        put_flash(socket, :error, "That change could not be read. Nothing was staged.")
    end
  end

  defp stage(socket, _params),
    do: put_flash(socket, :error, "That change could not be read. Nothing was staged.")

  defp staged_project(state, %{"project" => id}) do
    case Enum.find(state.projects, &(&1.id == id)) do
      nil -> {:error, :forbidden}
      project -> {:ok, project}
    end
  end

  defp staged_project(_state, _params), do: :error

  @envelope ~w(allowed_models profile_mode credential_rpm_limit content credential_max_days credential_tpm_limit credential_budget credential_allowed_intents status observe_only privacy_mode)
  @inside ~w(default_intent key_rpm_limit key_tpm_limit profile_add profile_remove)

  defp may_stage(%{org_admin?: true}, _project, change) when change in @envelope, do: :ok

  defp may_stage(state, project, change) when change in @inside do
    if state.org_admin? or MapSet.member?(state.admin_of, project.id),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp may_stage(_state, _project, change) when change in @envelope, do: {:error, :forbidden}
  defp may_stage(_state, _project, _change), do: :error

  defp put_entry(socket, {:unchanged, key}),
    do:
      update_state(
        socket,
        &%{&1 | draft: Map.delete(&1.draft, key), errors: Map.delete(&1.errors, key)}
      )

  defp put_entry(socket, entry) do
    update_state(socket, fn state ->
      %{
        state
        | draft: Map.put(state.draft, entry.key, entry),
          errors: Map.delete(state.errors, entry.key),
          review: if(state.review, do: :review),
          refusal: nil
      }
    end)
  end

  ## Saving

  defp save(socket) do
    state = socket.assigns.projects_tab
    scope = socket.assigns.current_scope

    cond do
      state.draft == %{} ->
        socket

      not assured?(scope) ->
        verify(socket)

      true ->
        commit(socket, scope, state)
    end
  end

  # A lapsed sign-in verifies inside the review dialog, and the draft rides
  # the return address through sign-in (ADR-0251 decision 4), the way
  # `IxwayWeb.Configure.Review.return_path/1` carries a settings draft.
  defp verify(socket) do
    case return_path(socket) do
      {:ok, path} ->
        update_state(
          socket,
          &Map.merge(&1, %{review: :verify, review_trigger: false, return_to: path})
        )

      {:error, :too_large} ->
        update_state(
          socket,
          &%{
            &1
            | review: :review,
              refusal:
                {nil,
                 "Your sign-in has lapsed, and this review is too large to carry through " <>
                   "signing in again. Unstage some changes, save, then stage them again."}
          }
        )
    end
  end

  @salt "projects review draft"
  @max_age 1800
  @max_token 2400
  @max_timeout_token 1600

  @doc "Builds an authentication return path carrying the current project review."
  @spec return_path(Phoenix.LiveView.Socket.t()) :: {:ok, String.t()} | {:error, :too_large}
  def return_path(socket) do
    payload =
      :erlang.term_to_binary(
        {socket.assigns.current_scope.user.id, socket.assigns.projects_tab.draft},
        compressed: 9
      )

    token = Plug.Crypto.encrypt(secret(socket), @salt, payload, max_age: @max_age)

    if byte_size(token) <= @max_token,
      do: {:ok, IxwayWeb.Configure.tab_path("access", "projects", draft: token)},
      else: {:error, :too_large}
  end

  @doc "Carries supported staged project controls through a browser timeout."
  @spec timeout_path(socket :: Phoenix.LiveView.Socket.t()) ::
          {:ok, String.t(), boolean()} | {:error, :unavailable} | :none
  def timeout_path(%{assigns: %{projects_tab: %{draft: draft} = state}} = socket)
      when map_size(draft) > 0 do
    review = Map.filter(draft, fn {_key, change} -> recoverable?(change) end)

    payload =
      :erlang.term_to_binary(
        {:timeout, socket.assigns.current_scope.user.id, state.selected, review},
        compressed: 9
      )

    token = Plug.Crypto.encrypt(secret(socket), @salt, payload, max_age: @max_age)

    if map_size(review) > 0 and byte_size(token) <= @max_timeout_token,
      do:
        {:ok, IxwayWeb.Configure.tab_path("access", "projects", draft: token),
         map_size(review) != map_size(draft)},
      else: {:error, :unavailable}
  end

  def timeout_path(_socket), do: :none

  defp recoverable?(%{kind: :ceilings, field: :credential_allowed_intents}), do: false
  defp recoverable?(%{kind: kind}) when kind in [:ceilings, :key, :profile_remove], do: true

  defp recoverable?(%{kind: :envelope, field: field}),
    do:
      field in [nil, :status, :observe_only, :privacy_mode, :profile_mode, :credential_rpm_limit]

  defp recoverable?(_change), do: false

  @doc """
  Puts a draft carried through sign-in back on the tab and saves it, once the
  page is connected, through the same checked command as Save. A token from
  another account, a tampered or an expired one restores nothing; a replayed
  one is harmless, because its staged revisions are stale once it has saved.
  """
  @spec restore(Phoenix.LiveView.Socket.t(), token :: String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def restore(socket, nil), do: socket

  def restore(socket, token) do
    with true <- Phoenix.LiveView.connected?(socket),
         true <- Review.token?(token),
         {:ok, payload} <- Plug.Crypto.decrypt(secret(socket), @salt, token, max_age: @max_age) do
      restored = Plug.Crypto.non_executable_binary_to_term(payload, [:safe])
      restore_payload(socket, socket.assigns.current_scope.user.id, restored)
    else
      false -> socket
      _invalid -> invalid_return(socket)
    end
  end

  defp restore_payload(socket, user_id, {user_id, %{} = draft}) do
    visible = visible_draft(socket.assigns.projects_tab, draft)
    complete? = map_size(visible) == map_size(draft)

    socket =
      update_state(socket, fn state ->
        Map.merge(state, %{draft: visible, reopen_review: not complete? and visible != %{}})
      end)

    socket = if complete?, do: save(socket), else: socket
    clear_return(socket)
  end

  defp restore_payload(socket, user_id, {:timeout, user_id, selected, %{} = draft}) do
    socket
    |> update_state(&%{&1 | selected: selected, draft: visible_draft(&1, draft)})
    |> load()
    |> clear_return()
  end

  defp restore_payload(socket, _user_id, _payload), do: invalid_return(socket)

  defp visible_draft(state, draft) do
    projects = MapSet.new(state.projects, & &1.id)

    Map.filter(draft, fn {_key, entry} ->
      MapSet.member?(projects, entry.project_id) and
        (state.org_admin? or
           (entry.kind in [:default, :key, :profile_add, :profile_remove] and
              MapSet.member?(state.admin_of, entry.project_id)))
    end)
  end

  defp clear_return(socket) do
    Phoenix.LiveView.push_patch(socket,
      to: IxwayWeb.Configure.tab_path("access", "projects"),
      replace: true
    )
  end

  defp invalid_return(socket),
    do: put_flash(socket, :error, "That saved review could not be restored. Nothing was saved.")

  defp secret(socket), do: socket.endpoint.config(:secret_key_base)

  defp assured?(scope) do
    case Access.current(scope) do
      nil -> false
      current -> Access.assured?(current)
    end
  end

  defp commit(socket, scope, state) do
    changes = state.draft |> Map.values() |> Enum.sort_by(&{&1.order, &1.key})

    result =
      Ixway.Commands.run_committed(
        scope,
        fn _current -> true end,
        fn -> apply_changes(scope, changes) end,
        fn -> {:error, nil, :forbidden} end,
        %{action: :project_configure}
      )

    case result do
      {:ok, :ok} ->
        socket
        |> refresh_authority(changes)
        |> update_state(&%{&1 | draft: %{}, errors: %{}, review: nil, refusal: nil})
        |> load()
        |> put_flash(:info, saved_message(length(changes)))

      {_status, {:error, key, reason}} ->
        update_state(socket, &%{&1 | review: :review, refusal: {key, describe(reason)}})

      {_status, _other} ->
        update_state(socket, &%{&1 | review: :review, refusal: {nil, describe(:forbidden)}})
    end
  end

  # Creating, disabling or restoring a project changes the population this
  # page's read scope was fingerprinted on, and the page would read its own
  # save as an access change and leave. Only this checked save may rebind
  # it, and only when the account, session, grants and global policy are
  # still the ones the event ran under (the Workspace editor's rule, moved
  # here with it).
  @doc "Rebinds the project read scope after a checked save if the same authority is still current."
  @spec refresh_authority(socket :: Phoenix.LiveView.Socket.t(), changes :: [map()]) ::
          Phoenix.LiveView.Socket.t()
  def refresh_authority(socket, changes) do
    original = socket.assigns.current_scope

    with true <- Enum.any?(changes, &(&1.kind == :create or &1.field == :status)),
         caller when not is_nil(caller) <- Access.current(original),
         true <- authority_identity(original) == authority_identity(caller),
         fresh = QueryScope.for_caller(caller),
         true <- fresh.read_policy == socket.assigns.authorization_read_scope.read_policy,
         true <- QueryScope.current?(fresh) do
      assign(socket, current_scope: caller, authorization_read_scope: fresh)
    else
      _unchanged_or_changed_elsewhere -> socket
    end
  end

  defp authority_identity(caller) do
    {
      Map.take(
        caller,
        ~w(actor_type actor_id role access_version self_content authenticated_at authenticated_method mfa_verified_at auth_session_id)a
      ),
      Map.take(
        caller.user,
        ~w(id status role access_version confirmed_at self_content people_read content_read export_aggregate export_content totp_secret)a
      ),
      Enum.sort_by(caller.project_grants, & &1.id)
    }
  end

  defp saved_message(1), do: "1 change saved and in effect."
  defp saved_message(count), do: "#{count} changes saved and in effect."

  defp describe(:stale_version),
    do: "it changed after you staged it; discard, review its current value and stage it again"

  defp describe(:not_found), do: "it no longer exists"

  defp describe({:credential_policy_exceeded, violations}),
    do: IxwayWeb.CredentialPolicy.message(violations)

  defp describe(reason), do: Save.describe_failure(reason)

  # In review order: each project's envelope and ceilings as one write
  # apiece, then profiles, the default and per-key ceilings.
  # The first refusal stops the review; the command rolls every earlier
  # write back with it.
  defp apply_changes(scope, changes) do
    with :ok <- fenced(changes), do: scope |> writes(changes) |> run_writes()
  end

  defp run_writes(writes) do
    Enum.reduce_while(writes, :ok, fn {change, write}, :ok ->
      case write.() do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, change.key, reason}}
      end
    end)
  end

  # A project changed since its changes were staged is refused before any
  # write, so the writes after the first can run against its current revision.
  defp fenced(changes) do
    changes
    |> Enum.filter(&(&1.project_id && &1.kind in [:envelope, :ceilings, :default]))
    |> Enum.find_value(:ok, fn change ->
      case Repo.get(Project, change.project_id) do
        %Project{revision: revision} when revision == change.revision -> nil
        _changed -> {:error, change.key, :stale_version}
      end
    end)
  end

  defp writes(scope, changes) do
    projects =
      changes
      |> Enum.filter(&(&1.kind in [:envelope, :ceilings]))
      |> Enum.group_by(&{&1.project_id, &1.kind})
      |> Enum.sort_by(fn {{project_id, kind}, _group} -> {kind == :ceilings, project_id} end)
      |> Enum.map(fn {{project_id, kind}, group} ->
        attrs = Enum.reduce(group, %{}, &Map.merge(&2, attrs(&1)))
        {hd(group), fn -> project_write(scope, kind, project_id, attrs) end}
      end)

    others =
      for change <- changes,
          change.kind in [:profile_remove, :profile_add, :default, :key],
          do: {change, fn -> other_write(scope, change) end}

    projects ++ others
  end

  defp attrs(%{field: nil, value: %{} = value}), do: value
  defp attrs(%{field: field, value: value}), do: %{field => value}

  defp project_write(scope, :envelope, project_id, attrs),
    do: Execution.update_envelope(scope, project_id, attrs, :current)

  defp project_write(scope, :ceilings, project_id, attrs),
    do: Execution.update_project(scope, project_id, attrs, :current)

  defp other_write(scope, %{kind: :default} = change),
    do: Execution.update_project_default(scope, change.project_id, change.value, :current)

  defp other_write(scope, %{kind: :profile_add} = change),
    do: ProjectProfiles.put(scope, change.project_id, change.value)

  defp other_write(scope, %{kind: :profile_remove} = change),
    do: ProjectProfiles.delete(scope, change.project_id, change.value_name)

  defp other_write(scope, %{kind: :key} = change),
    do:
      Keys.update_key(scope, change.key_name, %{change.field => change.value}, change.key_version)

  ## Rendering

  attr :state, :map, required: true
  attr :scope, :any, required: true
  attr :members, :map, default: nil, doc: "`IxwayWeb.Configure.ProjectMembers.section/1`'s"

  @doc "The tab: the project list, the selected project's envelope and what is set inside it."
  @spec tab(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tab(assigns) do
    state = assigns.state
    project = Enum.find(state.projects, &(&1.id == state.selected))

    assigns =
      assign(assigns,
        project: project,
        envelope?: state.org_admin?,
        inside?: project && (state.org_admin? or MapSet.member?(state.admin_of, project.id)),
        entries: review_entries(state.draft)
      )

    ~H"""
    <section id="access-projects-tab" class="space-y-4">
      <div class="flex justify-end">
        <ProjectCreate.new_button state={@state} />
      </div>
      <p class="max-w-prose text-sm text-muted">
        The default project holds everyone's day-to-day agent use; other projects separate
        agentic and application work.
        <.link
          id="projects-docs"
          href={Ixway.Docs.url("access#projects")}
          target="_blank"
          class="link"
        >How projects work</.link>
      </p>

      <div :if={@state.projects == []} id="projects-empty">
        <.empty_state reason={:withheld} title="No projects to configure">
          <p>Organization admins set projects up; a project admin sees their own here.</p>
        </.empty_state>
      </div>

      <div :if={@project} class="grid gap-4 lg:grid-cols-[16rem_minmax(0,1fr)]">
        <ul
          id="projects-list"
          class="menu w-full self-start rounded-box border border-base-300 bg-base-100 p-2"
        >
          <li :for={item <- @state.projects} id={"project-item-#{item.id}"}>
            <button
              type="button"
              phx-click="select"
              phx-value-kind="project"
              phx-value-id={item.id}
              class={["flex flex-col items-start gap-0.5", item.id == @project.id && "menu-active"]}
              aria-current={item.id == @project.id && "true"}
            >
              <span class="flex items-center gap-2 font-medium">
                {item.name}
                <span :if={item.id == Project.default_id()} class="badge badge-ghost badge-sm">default</span>
                <span :if={item.status != "active"} class="badge badge-warning badge-sm">disabled</span>
                <span
                  :if={item.observe_only}
                  id={"project-observe-only-#{item.id}"}
                  class="badge badge-info badge-sm"
                >
                  observe only
                </span>
                <span
                  :if={item.privacy_mode}
                  id={"project-private-#{item.id}"}
                  class="badge badge-warning badge-sm"
                >
                  private
                </span>
              </span>
              <span class={[
                "text-xs",
                if(item.id == @project.id, do: "opacity-80", else: "text-muted")
              ]}>
                {count(@state.key_counts, item.id, "key")} · {mode_text(item.profile_mode)}
              </span>
            </button>
          </li>
        </ul>

        <div id={"project-#{@project.id}"} class="min-w-0 space-y-4">
          <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1">
            <h2 class="text-lg font-semibold">{@project.name}</h2>
            <code class="text-sm text-muted">{@project.slug}</code>
            <span class="text-sm text-muted">
              {count(@state.admin_counts, @project.id, "project admin")} · {count(
                @state.key_counts,
                @project.id,
                "key"
              )}
            </span>
          </div>

          <details id="project-envelope" class="ix-group" open>
            <summary>
              <span class="ix-group-title">Envelope</span>
              <span class="ix-tag">set by organization admins</span>
            </summary>

            <.row
              :let={field_attrs}
              state={@state}
              project={@project}
              change="allowed_models"
              label="Models it may use"
              help="Built profiles and the models keys name directly stay within these."
              blocked={!@envelope? && "Set by organization admins"}
            >
              <% models = shown(@state, @project, "allowed_models", @project.allowed_models) %>
              <Controls.segmented
                id={"envelope-models-mode-#{@project.id}"}
                name="project_change[mode]"
                value={if(is_nil(models), do: "any", else: "only")}
                options={[{"Any model", "any"}, {"Only these", "only"}]}
                disabled={!@envelope?}
                {field_attrs}
              />
              <Controls.chip_select
                :if={!is_nil(models)}
                id={"envelope-models-#{@project.id}"}
                aria-label="Allowed models"
                name="project_change[models]"
                value={models}
                options={@state.models}
                placeholder="Add a model…"
                disabled={!@envelope?}
              />
            </.row>

            <.row
              :let={field_attrs}
              state={@state}
              project={@project}
              change="profile_mode"
              label="Project admins may"
              help={"Built profiles are named #{@project.slug}/… and use only the models above. New projects start on pick."}
              blocked={!@envelope? && "Set by organization admins"}
            >
              <Controls.segmented
                id={"envelope-mode-#{@project.id}"}
                name="project_change[value]"
                value={shown(@state, @project, "profile_mode", @project.profile_mode)}
                options={[{"Pick", "pick"}, {"Pick or build", "build"}]}
                disabled={!@envelope?}
                {field_attrs}
              />
            </.row>

            <.row
              :let={field_attrs}
              state={@state}
              project={@project}
              change="credential_rpm_limit"
              label="Request rate ceiling"
              help={
                if @project.id == Project.default_id(),
                  do: "Leave blank for no project ceiling.",
                  else: "Each key's requests per minute. A key's own limit can only be lower."
              }
              blocked={!@envelope? && "Set by organization admins"}
            >
              <Controls.number
                id={"envelope-rate-#{@project.id}"}
                name="project_change[value]"
                value={shown(@state, @project, "credential_rpm_limit", @project.credential_rpm_limit)}
                control={%{unit: "per minute, each key", min: 1, step: 1}}
                disabled={!@envelope?}
                {field_attrs}
              />
            </.row>

            <.row
              :let={field_attrs}
              state={@state}
              project={@project}
              change="content"
              label="Most content it may keep"
              help="The content tier and retention of the project's execution telemetry."
              blocked={!@envelope? && "Set by organization admins"}
            >
              <% content =
                shown(@state, @project, "content", %{
                  content_tier: @project.content_tier,
                  content_days: @project.content_days
                }) %>
              <Controls.segmented
                id={"envelope-content-#{@project.id}"}
                name="project_change[tier]"
                value={content.content_tier}
                options={tiers()}
                disabled={!@envelope?}
                {field_attrs}
              />
              <Controls.number
                :if={content.content_tier == "time_boxed"}
                id={"envelope-content-days-#{@project.id}"}
                aria-label="Content retention in days"
                name="project_change[days]"
                value={content.content_days}
                control={%{unit: "days", min: 1, step: 1}}
                disabled={!@envelope?}
              />
            </.row>

            <.row
              :let={field_attrs}
              state={@state}
              project={@project}
              change="observe_only"
              label="Observe only"
              help="Requests pass through unchanged; ixway records and prices them but never reroutes, compresses or caches."
              docs={Ixway.Docs.url("access#observe-only")}
              blocked={!@envelope? && "Set by organization admins"}
            >
              <Controls.toggle
                id={"envelope-observe-only-#{@project.id}"}
                name="project_change[value]"
                checked={shown(@state, @project, "observe_only", @project.observe_only)}
                disabled={!@envelope?}
                {field_attrs}
              />
              <p id={"envelope-observe-only-note-#{@project.id}"} class="text-xs text-muted">
                A routing profile a client names itself is still used.
              </p>
            </.row>

            <.row
              :let={field_attrs}
              state={@state}
              project={@project}
              change="privacy_mode"
              label="Privacy mode"
              help="No stored bodies and no labels for any key in this project."
              docs={Ixway.Docs.url("data-and-privacy#privacy-mode")}
              blocked={!@envelope? && "Set by organization admins"}
            >
              <Controls.toggle
                id={"envelope-privacy-mode-#{@project.id}"}
                name="project_change[value]"
                checked={shown(@state, @project, "privacy_mode", @project.privacy_mode)}
                disabled={!@envelope?}
                {field_attrs}
              />
              <p
                :if={shown(@state, @project, "privacy_mode", @project.privacy_mode)}
                id={"envelope-privacy-warning-#{@project.id}"}
                class="text-xs text-warning"
              >
                {SettingPresentation.privacy_mode_warning()}
              </p>
            </.row>

            <details id={"project-key-ceilings-#{@project.id}"} class="ix-advanced">
              <summary>Per-key ceilings: lifetime, tokens, budget, routing profiles</summary>

              <.row
                :let={field_attrs}
                state={@state}
                project={@project}
                change="credential_max_days"
                label="Key lifetime"
                help={
                  if @project.id == Project.default_id(),
                    do: "Leave blank for no project ceiling.",
                    else: "A key issued here expires within this many days."
                }
                blocked={!@envelope? && "Set by organization admins"}
              >
                <Controls.number
                  id={"ceiling-days-#{@project.id}"}
                  name="project_change[value]"
                  value={shown(@state, @project, "credential_max_days", @project.credential_max_days)}
                  control={%{unit: "days", min: 1, max: 365, step: 1}}
                  disabled={!@envelope?}
                  {field_attrs}
                />
              </.row>

              <.row
                :let={field_attrs}
                state={@state}
                project={@project}
                change="credential_tpm_limit"
                label="Tokens per minute"
                help={
                  if @project.id == Project.default_id(),
                    do: "Leave blank for no project ceiling.",
                    else: "Each key's token ceiling per minute."
                }
                blocked={!@envelope? && "Set by organization admins"}
              >
                <Controls.number
                  id={"ceiling-tpm-#{@project.id}"}
                  name="project_change[value]"
                  value={
                    shown(@state, @project, "credential_tpm_limit", @project.credential_tpm_limit)
                  }
                  control={%{unit: "tokens per minute", min: 1, step: 1000}}
                  disabled={!@envelope?}
                  {field_attrs}
                />
              </.row>

              <.row
                :let={field_attrs}
                state={@state}
                project={@project}
                change="credential_budget"
                label="Budget per key"
                help="Each key's own dollar ceiling. Leave it empty for none."
                blocked={!@envelope? && "Set by organization admins"}
              >
                <% budget =
                  shown(@state, @project, "credential_budget", %{
                    credential_budget_usd: @project.credential_budget_usd,
                    credential_budget_window: @project.credential_budget_window
                  }) %>
                <Controls.money
                  id={"ceiling-budget-#{@project.id}"}
                  name="project_change[amount]"
                  value={budget.credential_budget_usd}
                  disabled={!@envelope?}
                  phx-debounce="blur"
                  {field_attrs}
                >
                  <:periods>
                    <Controls.segmented
                      id={"ceiling-budget-window-#{@project.id}"}
                      aria-label="Budget period per key"
                      name="project_change[window]"
                      value={budget.credential_budget_window}
                      options={windows()}
                      disabled={!@envelope?}
                    />
                  </:periods>
                </Controls.money>
              </.row>

              <.row
                :let={field_attrs}
                state={@state}
                project={@project}
                change="credential_allowed_intents"
                label="Routing profiles keys may use"
                help="Keys may name only these. All also allows a model by name."
                blocked={!@envelope? && "Set by organization admins"}
              >
                <% allowed =
                  shown(
                    @state,
                    @project,
                    "credential_allowed_intents",
                    @project.credential_allowed_intents
                  ) %>
                <Controls.segmented
                  id={"ceiling-profiles-mode-#{@project.id}"}
                  name="project_change[mode]"
                  value={allowed_mode(allowed)}
                  options={[{"All", "all"}, {"Selected", "selected"}, {"None", "none"}]}
                  disabled={!@envelope?}
                  {field_attrs}
                />
                <Controls.chip_select
                  :if={is_list(allowed) and allowed != []}
                  id={"ceiling-profiles-#{@project.id}"}
                  aria-label="Allowed routing profiles"
                  name="project_change[profiles]"
                  value={allowed}
                  options={profile_options(@state, @project)}
                  placeholder="Add a profile…"
                  disabled={!@envelope?}
                />
              </.row>

              <.row
                :let={field_attrs}
                state={@state}
                project={@project}
                change="status"
                label="Project status"
                help="A disabled project's keys stop authenticating."
                blocked={!@envelope? && "Set by organization admins"}
              >
                <Controls.segmented
                  id={"ceiling-status-#{@project.id}"}
                  name="project_change[value]"
                  value={shown(@state, @project, "status", @project.status)}
                  options={[{"Active", "active"}, {"Disabled", "disabled"}]}
                  disabled={!@envelope?}
                  {field_attrs}
                />
              </.row>
            </details>
          </details>

          <details id="project-inside" class="ix-group" open>
            <summary>
              <span class="ix-group-title">Inside the Envelope</span>
              <span class="ix-tag">project admins</span>
            </summary>

            <.row
              :let={field_attrs}
              state={@state}
              project={@project}
              change="default_intent"
              label="Default routing profile"
              help="Used when neither the key, its person nor their team sets one."
              docs={Ixway.Docs.url("routing-policy#descent")}
              blocked={!@inside? && "Set by this project's admins"}
            >
              <Controls.picker
                id={"inside-default-#{@project.id}"}
                name="project_change[value]"
                value={shown(@state, @project, "default_intent", @project.default_intent)}
                options={[
                  {"None — the organization's applies", ""} | default_options(@state, @project)
                ]}
                placeholder="None — the organization's applies"
                disabled={!@inside?}
                {field_attrs}
              />
            </.row>

            <div
              :if={@project.profile_mode == "build"}
              id={"project-profiles-#{@project.id}"}
              class="space-y-2 px-4 py-3"
            >
              <div class="flex flex-wrap items-baseline justify-between gap-2">
                <h3 class="text-sm font-semibold">Built Profiles</h3>
                <.link
                  href={Ixway.Docs.url("access#built-profiles")}
                  target="_blank"
                  class="link text-sm"
                >About built profiles</.link>
              </div>
              <div
                class="min-w-0 overflow-x-auto"
                tabindex="0"
                role="region"
                aria-label="Built profiles"
              >
                <%!-- sort: none — a short list in name order --%>
                <%!-- drill: none — one project's built profiles; the profile editor is not a page of its own yet --%>
                <table id={"project-profiles-table-#{@project.id}"} class="table table-sm">
                  <thead>
                    <tr>
                      <th>Profile</th><th>Routes to</th><th>State</th><th scope="col">
                        <span class="sr-only">Actions</span>
                      </th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :for={profile <- @state.profiles} id={"profile-#{dom(profile.name)}"}>
                      <% status = ProjectProfiles.status(@project, profile) %>
                      <td><code>{profile.name}</code></td>
                      <td class="font-mono text-xs">
                        {if(status.routes_to == [], do: "—", else: Enum.join(status.routes_to, ", "))}
                      </td>
                      <td>
                        <span :if={status.state == :valid} class="badge badge-success badge-sm">✓ valid</span>
                        <span :if={status.state == :invalid} class="badge badge-error badge-sm">✕ invalid</span>
                        <p :for={reason <- status.reasons} class="text-xs text-muted">{reason}</p>
                      </td>
                      <td>
                        <button
                          :if={@inside?}
                          type="button"
                          id={"profile-remove-#{dom(profile.name)}"}
                          class="btn btn-ghost btn-xs"
                          phx-click="stage_setting"
                          phx-value-change="profile_remove"
                          phx-value-project={@project.id}
                          phx-value-name={profile.name}
                        >Remove</button>
                      </td>
                    </tr>
                    <tr :if={@state.profiles == []}>
                      <td colspan="4" class="text-muted">—</td>
                    </tr>
                  </tbody>
                </table>
              </div>
              <.form
                :if={@inside?}
                for={%{}}
                as={:project_change}
                id={"profile-new-#{@project.id}"}
                phx-submit="stage_setting"
                class="grid gap-3 rounded-box border border-base-300 p-3 sm:grid-cols-2"
              >
                <input type="hidden" name="project_change[change]" value="profile_add" />
                <input type="hidden" name="project_change[project]" value={@project.id} />
                <label class="ix-field" for={"profile-new-suffix-#{@project.id}"}>
                  <span class="label">Name</span>
                  <span class="input input-sm w-full">
                    <span class="font-mono text-muted">{@project.slug}/</span>
                    <input
                      id={"profile-new-suffix-#{@project.id}"}
                      name="project_change[suffix]"
                      class="font-mono"
                      required
                    />
                  </span>
                </label>
                <div class="ix-field">
                  <span id={"profile-new-class-label-#{@project.id}"} class="label">Quality class</span>
                  <Controls.segmented
                    id={"profile-new-class-#{@project.id}"}
                    aria-labelledby={"profile-new-class-label-#{@project.id}"}
                    name="project_change[class]"
                    value="standard"
                    options={[{"Light", "light"}, {"Standard", "standard"}, {"Frontier", "frontier"}]}
                  />
                </div>
                <div class="ix-field sm:col-span-2">
                  <label for={"profile-new-models-#{@project.id}"} class="label">Models, in order</label>
                  <Controls.chip_select
                    id={"profile-new-models-#{@project.id}"}
                    name="project_change[models]"
                    value={[]}
                    options={envelope_models(@state, @project)}
                    placeholder="Choose models…"
                  />
                </div>
                <p class="ix-setting-help sm:col-span-2">
                  Fallbacks stay out of normal routing. Choose from the models above and keep at least
                  one primary.
                </p>
                <div
                  :for={
                    {trigger, label} <- [
                      {"safety", "Safety refusal fallback"},
                      {"capacity", "Provider unavailable fallback"}
                    ]
                  }
                  class="ix-field"
                >
                  <Controls.field_picker
                    id={"profile-new-fallback-#{trigger}-#{@project.id}"}
                    name={"project_change[fallbacks][#{trigger}]"}
                    label={label}
                    value=""
                    options={[{"Off", ""} | envelope_models(@state, @project)]}
                  />
                </div>
                <p
                  :if={@state.errors[stage_key(@project, "profile_add")]}
                  class="ix-setting-error sm:col-span-2"
                >
                  {@state.errors[stage_key(@project, "profile_add")]}
                </p>
                <div class="sm:col-span-2">
                  <button id={"profile-new-stage-#{@project.id}"} class="btn btn-sm">Stage profile</button>
                </div>
              </.form>
            </div>

            <div id={"project-keys-#{@project.id}"} class="space-y-2 px-4 py-3">
              <h3 class="text-sm font-semibold">Per-Key Ceilings</h3>
              <p class="ix-setting-help">
                Project request limit: {rate_text(@project.credential_rpm_limit)}. Project token limit: {tokens_text(
                  @project.credential_tpm_limit
                )}.
              </p>
              <div
                class="min-w-0 overflow-x-auto"
                tabindex="0"
                role="region"
                aria-label="Per-key ceilings"
              >
                <%!-- sort: none — a short list in name order --%>
                <%!-- drill: none — each row edits its key in place --%>
                <table id={"project-keys-table-#{@project.id}"} class="table table-sm">
                  <thead>
                    <tr>
                      <th scope="col">Key</th>
                      <th id="project-key-rpm_limit" scope="col">Requests per minute</th>
                      <th id="project-key-tpm_limit" scope="col">Tokens per minute</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :for={key <- @state.keys} id={"project-key-#{key.id}"}>
                      <th id={"key-name-#{key.id}"} scope="row" class="font-medium">{key.name}</th>
                      <td :for={
                        {change, field, unit} <- [
                          {"key_rpm_limit", :rpm_limit, "per minute"},
                          {"key_tpm_limit", :tpm_limit, "tokens"}
                        ]
                      }>
                        <form
                          id={"#{change}-#{key.id}"}
                          phx-change="stage_setting"
                          phx-submit="stage_setting"
                          data-dirty={
                            @state.draft[stage_key(@project, "#{change}:#{key.id}")] && "true"
                          }
                        >
                          <input type="hidden" name="project_change[change]" value={change} />
                          <input type="hidden" name="project_change[project]" value={@project.id} />
                          <input type="hidden" name="project_change[key_id]" value={key.id} />
                          <Controls.number
                            id={"#{change}-value-#{key.id}"}
                            aria-labelledby={"key-name-#{key.id} project-key-#{field}"}
                            name="project_change[value]"
                            value={
                              shown(@state, @project, "#{change}:#{key.id}", Map.get(key, field))
                            }
                            control={%{unit: unit, min: 1, step: 1}}
                            disabled={!@inside?}
                            phx-debounce="blur"
                          />
                          <p
                            :if={@state.errors[stage_key(@project, "#{change}:#{key.id}")]}
                            class="ix-setting-error"
                          >
                            {@state.errors[stage_key(@project, "#{change}:#{key.id}")]}
                          </p>
                        </form>
                      </td>
                    </tr>
                    <tr :if={@state.keys == []}>
                      <td colspan="3" class="text-muted">—</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </div>

            <p id="project-allocation-note" class="flex gap-2 px-4 py-3 text-sm text-muted">
              <span class="font-mono" aria-hidden="true">◌</span>
              <span>
                Allocations require the budget capability. Until it ships, each key keeps its own budget ceiling.
              </span>
            </p>
          </details>

          <IxwayWeb.Configure.ProjectMembers.section project={@project} members={@members} />

          <details id="project-history" class="ix-group">
            <summary>
              <span class="ix-group-title">History</span>
              <span class="ix-tag">project, envelope and profiles</span>
            </summary>
            <div class="px-4 py-3">
              <ChangeLog.history_list
                id="project-history-list"
                changes={@state.history}
              />
            </div>
          </details>
        </div>
      </div>

      <ProjectCreate.dialog state={@state} scope={@scope} />

      <Review.bar
        :if={@state.draft != %{}}
        id="review-bar"
        count={map_size(@state.draft)}
        label="Access › Projects"
      />
      <Review.dialog
        :if={@state.review}
        mode={@state.review}
        entries={@entries}
        refusal={@state.refusal}
        return_to={@state[:return_to] || IxwayWeb.Configure.tab_path("access", "projects")}
        trigger={@state.review_trigger}
        scope={@scope}
      />
    </section>
    """
  end

  attr :state, :map, required: true
  attr :project, :map, required: true
  attr :change, :string, required: true
  attr :label, :string, required: true
  attr :help, :string, required: true
  attr :blocked, :any, default: nil
  attr :docs, :string, default: nil
  slot :inner_block, required: true

  # One envelope or inside row, in the setting row's anatomy (`SettingRow`).
  defp row(assigns) do
    key = stage_key(assigns.project, assigns.change)

    assigns =
      assign(assigns,
        dom: dom(key),
        staged: Map.has_key?(assigns.state.draft, key),
        stage_key: key,
        error: assigns.state.errors[key]
      )

    ~H"""
    <form
      id={"project-row-#{@change}"}
      phx-change="stage_setting"
      phx-submit="stage_setting"
      class="settings-row ix-setting"
      data-setting-row
      data-dirty={@staged && "true"}
    >
      <input type="hidden" name="project_change[change]" value={@change} />
      <input type="hidden" name="project_change[project]" value={@project.id} />
      <div class="ix-setting-main min-w-0 space-y-2">
        <div class="ix-setting-head">
          <span id={"label-#{@dom}"} class="ix-setting-label">{@label}</span>
        </div>
        <p id={"help-#{@dom}"} class="ix-setting-help !mt-1">
          {@help}
          <.link :if={@docs} href={@docs} target="_blank" class="link">More</.link>
        </p>
      </div>
      <div class="ix-setting-control">
        <div class="ix-setting-input">
          <div class="min-w-0 flex-1 space-y-2">
            {render_slot(@inner_block,
              "aria-labelledby": "label-#{@dom}",
              "aria-describedby": "help-#{@dom}"
            )}
          </div>
          <button
            :if={@staged}
            id={"unstage-#{@dom}"}
            type="button"
            class="btn btn-ghost btn-sm"
            phx-click="unstage_setting"
            phx-value-key={@stage_key}
          >
            Undo
          </button>
        </div>
        <p :if={@blocked} id={"blocked-#{@dom}"} class="ix-setting-blocked">
          <.icon name="hero-lock-closed" class="size-3.5" />{@blocked}
        </p>
        <p :if={@error} id={"stage-error-#{@dom}"} class="ix-setting-error">{@error}</p>
        <span class="ix-setting-dirty">● unsaved</span>
      </div>
    </form>
    """
  end

  defp shown(state, project, change, default) do
    case state.draft[stage_key(project, change)] do
      %{value: value} -> value
      nil -> default
    end
  end

  defp windows, do: @windows

  defp allowed_mode(nil), do: "all"
  defp allowed_mode([]), do: "none"
  defp allowed_mode(_names), do: "selected"

  defp profile_options(state, project) do
    own = Enum.map(state.profiles, & &1.name)
    names = Enum.uniq(state.org_profiles ++ own ++ (project.credential_allowed_intents || []))
    Enum.map(names, &{&1, &1})
  end

  # What a project's keys may be routed through: an organization profile on
  # its allowed list, or one of its own built profiles.
  defp default_options(state, project) do
    org =
      case project.credential_allowed_intents do
        nil -> state.org_profiles
        allowed -> Enum.filter(state.org_profiles, &(&1 in allowed))
      end

    Enum.map(org ++ Enum.map(state.profiles, & &1.name), &{&1, &1})
  end

  defp envelope_models(state, %Project{allowed_models: nil}), do: state.models

  defp envelope_models(state, %Project{allowed_models: allowed}),
    do: Enum.filter(state.models, fn {_label, key} -> key in allowed end)

  defp count(counts, id, noun) do
    case Map.get(counts, id, 0) do
      1 -> "1 #{noun}"
      n -> "#{n} #{noun}s"
    end
  end

  defp dom(key), do: String.replace(key, ~r/[^A-Za-z0-9_-]/, "-")

  defp review_entries(draft) do
    draft
    |> Map.values()
    |> Enum.sort_by(&{&1.order, &1.key})
    |> Enum.map(fn entry ->
      %{
        key: entry.key,
        dom: dom(entry.key),
        label:
          if(entry[:project_name],
            do: "#{entry.project_name} · #{entry.label}",
            else: entry.label
          ),
        scope: entry.scope,
        before: entry.before,
        after: entry.after,
        consequences: consequences(entry)
      }
    end)
  end

  defp consequences(entry),
    do:
      ProjectPresentation.consequences(
        entry.kind,
        entry[:field],
        entry[:before_value],
        entry[:value]
      )
end
