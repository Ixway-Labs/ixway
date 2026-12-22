defmodule IxwayWeb.Configure.ProjectCreate do
  @moduledoc """
  Settings › Access › Projects' "New project" dialog.

  Creating a project is an immediate command, like every other "Add" dialog:
  Create project runs `Ixway.Execution.create_project/2` (organization admins
  only, with a recent sign-in) inside `Ixway.Commands.run_committed/5`, the
  checked path the review bar's save used to run for a staged project. The
  new project is then selected; its envelope is edited through the review
  bar as before.

  The dialog's state rides in the Projects tab's assign
  (`socket.assigns.projects_tab.create`), and `IxwayWeb.Configure.ProjectsTab`
  hands it these events.
  """
  use IxwayWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ecto.Changeset
  alias Ixway.{Commands, Execution}
  alias Ixway.Execution.{Project, ProjectPresentation}
  alias IxwayWeb.Configure.ProjectsTab

  @doc "The events this dialog answers."
  @spec events() :: [String.t()]
  def events, do: ~w(new_project new_project_change new_project_cancel create_project)

  @doc "Answers one of `events/0`."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("new_project", _params, socket) do
    if socket.assigns.projects_tab.org_admin?,
      do:
        {:noreply,
         put_create(socket, %{form: project_form(%{}), touched?: false, refused?: false})},
      else: refused(socket)
  end

  def handle_event("new_project_cancel", _params, socket),
    do: {:noreply, put_create(socket, nil)}

  def handle_event("new_project_change", %{"project" => %{} = params} = event, socket) do
    case create(socket) do
      %{} = create ->
        touched? = create.touched? or event["_target"] == ["project", "slug"]
        params = fill_slug(params, touched?)

        {:noreply,
         put_create(socket, %{create | form: project_form(params, :validate), touched?: touched?})}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("create_project", %{"project" => %{} = params}, socket) do
    if socket.assigns.projects_tab.org_admin? and create(socket),
      do: {:noreply, run(socket, attrs(params))},
      else: refused(socket)
  end

  def handle_event(_event, _params, socket), do: refused(socket)

  defp run(socket, attrs) do
    scope = socket.assigns.current_scope

    result =
      Commands.run_committed(
        scope,
        fn _current -> true end,
        fn -> Execution.create_project(scope, attrs) end,
        fn -> {:error, :forbidden} end,
        %{action: :project_configure}
      )

    case result do
      {:ok, {:ok, %Project{} = project}} ->
        socket
        |> ProjectsTab.refresh_authority([%{kind: :create, field: nil}])
        |> put_create(nil)
        |> update_tab(&Map.put(&1, :selected, project.id))
        |> ProjectsTab.load()
        |> put_flash(:info, "Created #{project.name}")
        |> tap(fn _ -> send(self(), :refresh_access) end)

      {_status, {:error, %Changeset{} = changeset}} ->
        put_create(socket, %{
          create(socket)
          | form: to_form(changeset, as: :project, action: :insert),
            refused?: false
        })

      _refused ->
        put_create(socket, %{
          create(socket)
          | form: project_form(attrs, :validate),
            refused?: true
        })
    end
  end

  defp refused(socket),
    do: {:noreply, put_flash(socket, :error, "Creating a project is outside your role.")}

  defp create(socket), do: socket.assigns.projects_tab[:create]

  defp put_create(socket, create), do: update_tab(socket, &Map.put(&1, :create, create))

  defp update_tab(socket, fun),
    do: Phoenix.Component.assign(socket, :projects_tab, fun.(socket.assigns.projects_tab))

  defp attrs(params),
    do: %{"name" => text(params["name"]), "slug" => text(params["slug"])}

  defp project_form(params, action \\ nil) do
    %Project{}
    |> Project.changeset(attrs(params))
    |> to_form(as: :project, action: action)
  end

  # Until the reader edits the address, it follows the name.
  defp fill_slug(params, true), do: params
  defp fill_slug(params, false), do: Map.put(params, "slug", slug(params["name"]))

  @doc false
  @spec slug(name :: term()) :: String.t()
  defdelegate slug(name), to: ProjectPresentation

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  ## Rendering

  attr :state, :map, required: true, doc: "the Projects tab's state"

  @doc "The New project button, for organization admins."
  @spec new_button(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def new_button(assigns) do
    ~H"""
    <Controls.add_button
      :if={@state.org_admin?}
      id="projects-new"
      label="New project"
      click="new_project"
    />
    """
  end

  attr :state, :map, required: true, doc: "the Projects tab's state"
  attr :scope, :any, required: true

  @doc "The New project dialog, while it is open."
  @spec dialog(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def dialog(assigns) do
    assigns = assign(assigns, :create, assigns.state[:create])

    ~H"""
    <.editor_surface
      :if={@create}
      id="projects-new-dialog"
      narrow
      title="New Project"
      cancel={JS.push("new_project_cancel")}
    >
      <.form
        for={@create.form}
        id="projects-new-form"
        phx-change="new_project_change"
        phx-submit="create_project"
        class="space-y-4"
      >
        <p class="text-sm text-base-content/70">
          A project is the boundary keys, grants and telemetry live inside, separate from the
          default project's day-to-day agent use.
        </p>
        <.input
          field={@create.form[:name]}
          id="projects-new-name"
          label="Name"
          autocomplete="off"
          phx-debounce="150"
          required
        />
        <div>
          <.input
            name="project[slug]"
            value={@create.form[:slug].value}
            id="projects-new-slug"
            label="Address (slug)"
            class="input w-full font-mono"
            autocomplete="off"
            phx-debounce="150"
            required
          />
          <p
            :for={message <- slug_errors(@create.form)}
            id="projects-new-slug-error"
            class="mt-1 text-sm text-error"
          >
            {message}
          </p>
          <p id="projects-new-slug-help" class="mt-1 text-xs text-base-content/60">
            Lowercase letters, digits and hyphens. Profiles it builds are named <span class="font-mono">{slug_preview(@create.form)}/…</span>.
          </p>
        </div>
        <p :if={@create.refused?} id="projects-new-refused" role="alert" class="text-sm text-error">
          Not created: creating a project needs an organization admin with a recent sign-in.
          <.link
            href={
              IxwayWeb.AccessPolicy.authentication_path(
                @scope,
                IxwayWeb.Configure.tab_path("access", "projects")
              )
            }
            class="link"
          >Sign in again</.link>
        </p>
        <div data-editor-actions class="flex justify-end border-t border-base-300 pt-4">
          <.button id="projects-new-create" variant="primary" phx-disable-with="Creating…">
            Create project
          </.button>
        </div>
      </.form>
    </.editor_surface>
    """
  end

  # The address's errors, as sentences under its field (its `.input` is
  # unbound so they are not shown twice). A taken address arrives on submit.
  defp slug_errors(form) do
    for {:slug, error} <- form.errors, do: ProjectPresentation.slug_error(error)
  end

  defp slug_preview(form) do
    case form[:slug].value do
      value when is_binary(value) and value != "" -> value
      _blank -> "<slug>"
    end
  end
end
