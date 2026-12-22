defmodule IxwayWeb.Configure.OrgImport do
  @moduledoc """
  Settings › Organization › Units › Import…: a roster file in, a reviewed
  plan, then one apply (ADR-0272).

  Two steps in one dialog. **Upload** takes a `.csv` or `.json` file, the
  effective date and whether to retire people a full list leaves out.
  **Preview** shows `Ixway.Org.Import.preview/4`'s plan as counts and rows,
  errors first, and **Apply import** runs `Ixway.Org.Import.apply/2`.

  The file never touches the disk: `IxwayWeb.MemoryUploadWriter` keeps the
  chunks in the channel, and the bytes live in the dialog's state until it
  closes. Apply first re-plans: when the organization changed since the
  preview, the reader gets the new plan to review instead of an import they
  did not see.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [allow_upload: 3, consume_uploaded_entry: 3]
  import IxwayWeb.DashboardComponents, only: [editor_surface: 1]

  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.Org.Import
  alias Ixway.Org.Import.{Document, Plan}
  alias IxwayWeb.Configure.OrganizationArea
  alias IxwayWeb.Controls
  alias Phoenix.LiveView.JS

  @read_events ~w(org_import_open org_import_draft org_import_preview org_import_back org_import_unchanged)
  @write_events ~w(org_import_apply)

  @example """
  unit_path,unit_kind,person_name,person_kind,email_or_handle,external_ref,full_list
  Engineering,department,,,,,
  Engineering/Platform,team,Ada Lovelace,human,ada@example.com,E1001,true
  Engineering/Platform,team,Build bot,agent,build-bot,E9001,true
  Sales/EMEA,team,Grace Hopper,,grace,E1002,
  """

  @doc "Every command the dialog answers."
  @spec events() :: [String.t()]
  def events, do: @read_events ++ @write_events

  @doc "The commands that change nothing. Preview reads, under the import's own authority."
  @spec read_events() :: [String.t()]
  def read_events, do: @read_events

  attr :disabled, :boolean, required: true

  @doc "The Units panel's Import… button."
  @spec button(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def button(assigns) do
    ~H"""
    <button
      id="org-import-open"
      type="button"
      class="btn btn-ghost btn-sm"
      phx-click="org_import_open"
      disabled={@disabled}
    >
      <.icon name="hero-arrow-up-tray" class="size-4" /> Import…
    </button>
    """
  end

  attr :dialog, :map, required: true
  attr :error, :string, default: nil
  attr :uploads, :map, required: true
  attr :can_manage, :boolean, required: true

  @doc "The import dialog, at whichever step it is on."
  @spec dialog(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def dialog(assigns) do
    ~H"""
    <.editor_surface
      id="org-import-dialog"
      title="Import an Organization"
      subtitle={
        if @dialog.step == :upload,
          do: "Step 1 of 2: choose a file",
          else: "Step 2 of 2: review the changes"
      }
      cancel={JS.push("org_cancel")}
      error={@error}
      narrow={@dialog.step == :upload}
    >
      <.upload_step
        :if={@dialog.step == :upload}
        dialog={@dialog}
        uploads={@uploads}
        can_manage={@can_manage}
      />
      <.preview_step :if={@dialog.step == :preview} dialog={@dialog} can_manage={@can_manage} />
    </.editor_surface>
    """
  end

  attr :dialog, :map, required: true
  attr :uploads, :map, required: true
  attr :can_manage, :boolean, required: true

  defp upload_step(assigns) do
    assigns =
      assign(assigns,
        upload: assigns.uploads.org_import,
        today: Date.utc_today() |> Date.to_iso8601(),
        example: "data:text/csv;charset=utf-8," <> URI.encode(@example, &URI.char_unreserved?/1)
      )

    ~H"""
    <.form
      for={%{}}
      as={:import}
      id="org-import-form"
      phx-change="org_import_draft"
      phx-submit="org_import_preview"
    >
      <fieldset disabled={!@can_manage} class="grid gap-3">
        <div
          class="rounded-box border border-dashed border-base-300 p-3"
          phx-drop-target={@upload.ref}
        >
          <.live_file_input upload={@upload} class="file-input file-input-sm w-full" />
          <p :if={@dialog.file} id="org-import-file" class="mt-2 text-sm">
            Loaded <span class="font-mono">{@dialog.file.name}</span>
          </p>
          <p :for={error <- upload_errors(@upload)} class="mt-2 text-sm text-error">
            {upload_error(error)}
          </p>
          <p
            :for={entry <- @upload.entries}
            :if={upload_errors(@upload, entry) != []}
            class="mt-2 text-sm text-error"
          >
            {entry.client_name}: {Enum.map_join(upload_errors(@upload, entry), "; ", &upload_error/1)}
          </p>
        </div>
        <p class="text-sm text-muted">
          A CSV with one row per person, or JSON.
          <.link
            id="org-import-guide"
            href="/docs/organization#importing"
            target="_blank"
            class="link"
          >
            Format guide
          </.link>
          ·
          <a id="org-import-example" href={@example} download="org-import-example.csv" class="link">
            Example CSV
          </a>
        </p>
        <p class="text-sm text-muted">
          A unit with <span class="font-mono">full_list</span> set to true shows AI adoption.
        </p>
        <Controls.field_picker
          :if={length(@dialog.projects) > 1}
          id="org-import-project"
          name="import[project_id]"
          value={@dialog.options["project_id"] || Project.default_id()}
          label="Project"
          options={@dialog.projects}
        />
        <label class="fieldset ix-field" for="org-import-effective-date">
          <span class="label ix-label mb-1">Effective from</span>
          <IxwayWeb.CoreComponents.calendar_input
            id="org-import-effective-date"
            type="date"
            name="import[effective_date]"
            value={@dialog.options["effective_date"] || @today}
            max={@today}
            class="input input-sm w-full max-w-xs"
          />
        </label>
        <label class="label cursor-pointer justify-start gap-2" for="org-import-retire">
          <input type="hidden" name="import[retire_missing]" value="false" />
          <input
            id="org-import-retire"
            type="checkbox"
            name="import[retire_missing]"
            value="true"
            checked={@dialog.options["retire_missing"] == "true"}
            class="checkbox checkbox-sm"
          />
          <span class="text-sm">Retire people missing from full-list units</span>
        </label>
        <div>
          <button id="org-import-preview" class="btn btn-primary btn-sm" disabled={!@dialog.file}>
            Preview import
          </button>
        </div>
      </fieldset>
    </.form>
    """
  end

  attr :dialog, :map, required: true
  attr :can_manage, :boolean, required: true

  defp preview_step(assigns) do
    plan = assigns.dialog.plan
    {changes, unchanged} = Enum.split_with(plan.entries, &(&1.op != :unchanged))

    assigns =
      assign(assigns,
        plan: plan,
        changes: changes,
        unchanged: unchanged,
        shown: if(assigns.dialog.show_unchanged, do: changes ++ unchanged, else: changes),
        missing: if(plan.retire_missing, do: [], else: plan.missing)
      )

    ~H"""
    <div id="org-import-review" class="grid gap-3">
      <p :if={@dialog.notice} id="org-import-notice" role="status" class="alert alert-warning">
        {@dialog.notice}
      </p>
      <div :if={@plan.errors != []} id="org-import-errors" role="alert" class="alert alert-error">
        <div>
          <p class="font-medium">
            Fix {count(length(@plan.errors), "row", "rows")} in the file, then upload it again:
          </p>
          <ul class="mt-1 list-disc pl-5 text-sm">
            <li :for={error <- @plan.errors}>{row_label(error.at)}: {error.reason}</li>
          </ul>
        </div>
      </div>
      <p id="org-import-counts" class="font-medium">{counts(@plan)}</p>
      <p class="text-sm text-muted">
        From {IxwayWeb.TimeText.format(@plan.effective_from, :date)}.
        <span :if={@missing != []} id="org-import-missing">
          {count(length(@missing), "person", "people")} in full-list units aren't in the file and stay.
        </span>
      </p>
      <%!-- The native pager shows 25 rows at a time, so the page scrolls past the table. --%>
      <div class="overflow-x-auto">
        <%!-- sort: none — the order the import applies in: units, then people, unchanged last --%>
        <%!-- drill: none — a plan not yet applied; its units and people do not exist yet --%>
        <table id="org-import-changes" class="table table-sm">
          <thead>
            <tr>
              <th>Row</th>
              <th>Change</th>
              <th>Subject</th>
              <th>From → To</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{entry, index} <- Enum.with_index(@shown)} id={"org-import-row-#{index}"}>
              <td class="whitespace-nowrap font-mono text-xs">{row_number(entry)}</td>
              <td class="whitespace-nowrap">{change(entry)}</td>
              <td>{subject(entry)}</td>
              <td class="font-mono text-xs">{detail(entry)}</td>
            </tr>
            <tr :if={@shown == []}>
              <td colspan="4" class="text-muted">—</td>
            </tr>
          </tbody>
        </table>
      </div>
      <div class="flex flex-wrap items-center gap-2">
        <button
          :if={@unchanged != []}
          id="org-import-show-unchanged"
          type="button"
          class="btn btn-ghost btn-sm"
          phx-click="org_import_unchanged"
        >
          {if @dialog.show_unchanged,
            do: "Hide unchanged",
            else: "Show unchanged (#{length(@unchanged)})"}
        </button>
        <span class="grow"></span>
        <button id="org-import-back" type="button" class="btn btn-sm" phx-click="org_import_back">
          Back
        </button>
        <button
          id="org-import-apply"
          type="button"
          class="btn btn-primary btn-sm"
          phx-click="org_import_apply"
          disabled={!@can_manage or !Plan.applicable?(@plan) or Plan.unchanged?(@plan)}
        >
          Apply import
        </button>
      </div>
    </div>
    """
  end

  ## Words

  defp counts(plan) do
    s = Plan.summary(plan)
    moves = Enum.count(plan.entries, &(&1.op == :move and not match?({:new, _}, &1.person)))

    [
      "Creates #{count(s.create_unit, "unit", "units")}, #{count(s.create_person, "person", "people")}",
      "moves #{moves}",
      "links #{count(s.link_account, "account", "accounts")}",
      "retires #{s.retire}",
      if(s.mark_full_list > 0,
        do: "shows AI adoption for #{count(s.mark_full_list, "unit", "units")}"
      ),
      "#{s.unchanged} unchanged"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp imported(plan) do
    s = Plan.summary(plan)
    moves = Enum.count(plan.entries, &(&1.op == :move and not match?({:new, _}, &1.person)))

    [
      count(s.create_unit, "unit", "units"),
      count(s.create_person, "person", "people"),
      count(moves, "move", "moves"),
      if(s.link_account > 0, do: count(s.link_account, "account linked", "accounts linked")),
      if(s.retire > 0, do: "#{s.retire} retired")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
    |> then(&("Imported: " <> &1))
  end

  defp count(1, one, _many), do: "1 #{one}"
  defp count(n, _one, many), do: "#{n} #{many}"

  defp row_label("line " <> n), do: "Row #{n}"
  defp row_label(at), do: at

  defp row_number(%{op: :retire}), do: "—"
  defp row_number(%{at: "line " <> n}), do: n
  defp row_number(%{at: at}), do: at

  defp change(%{op: :create_unit}), do: "Add unit"
  defp change(%{op: :mark_full_list}), do: "Show AI adoption"
  defp change(%{op: :create_person}), do: "Add person"
  defp change(%{op: :move, from: nil}), do: "Place"
  defp change(%{op: :move}), do: "Move"
  defp change(%{op: :link_account}), do: "Link sign-in account"
  defp change(%{op: :retire}), do: "Retire"
  defp change(%{op: :unchanged}), do: "No change"

  defp subject(%{op: :create_unit} = e), do: e.name
  defp subject(%{op: :mark_full_list} = e), do: e.path
  defp subject(%{op: :unchanged, subject: :unit} = e), do: e.path
  defp subject(%{op: :create_person, kind: "human"} = e), do: e.name
  defp subject(%{op: :create_person} = e), do: "#{e.name} (#{e.kind})"
  defp subject(e), do: e.name

  defp detail(%{op: :create_unit} = e), do: e.path
  defp detail(%{op: :move} = e), do: "#{e.from || "—"} → #{e.to}"
  defp detail(%{op: :link_account} = e), do: e.email
  defp detail(%{op: :retire} = e), do: e.path
  defp detail(%{op: :unchanged, note: note}) when is_binary(note), do: note
  defp detail(%{op: :unchanged, path: path}), do: path
  defp detail(_entry), do: "—"

  defp upload_error(:too_large), do: "The file is larger than 2 MB."
  defp upload_error(:not_accepted), do: "Choose a .csv or .json file."
  defp upload_error(:too_many_files), do: "Choose one file."
  defp upload_error(error), do: "The upload failed (#{error})."

  ## Commands

  @doc "Opens the roster import, previews a draft or applies the reviewed plan."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("org_import_open", _params, socket) do
    projects =
      socket.assigns.current_scope
      |> Execution.list_projects(:project_configure)
      |> Enum.map(&{&1.name, &1.id})

    dialog = %{
      kind: :import,
      step: :upload,
      file: nil,
      options: %{},
      projects: projects,
      plan: nil,
      notice: nil,
      show_unchanged: false
    }

    {:noreply, socket |> ensure_upload() |> OrganizationArea.open_dialog(dialog)}
  end

  def handle_event("org_import_draft", params, socket),
    do: {:noreply, put_dialog(socket, &%{&1 | options: Map.get(params, "import", %{})})}

  def handle_event("org_import_preview", params, socket) do
    options = Map.get(params, "import", %{})

    case socket.assigns.org_ui.dialog do
      %{kind: :import, file: %{} = file} = dialog ->
        socket
        |> put_dialog(&%{&1 | options: options})
        |> preview(file, project(options, dialog), options)

      _no_file ->
        {:noreply, socket}
    end
  end

  def handle_event("org_import_back", _params, socket),
    do: {:noreply, put_dialog(socket, &%{&1 | step: :upload, plan: nil, notice: nil})}

  def handle_event("org_import_unchanged", _params, socket),
    do: {:noreply, put_dialog(socket, &%{&1 | show_unchanged: !&1.show_unchanged})}

  def handle_event("org_import_apply", _params, socket) do
    case socket.assigns.org_ui.dialog do
      %{kind: :import, step: :preview, plan: %Plan{} = plan} -> apply_plan(socket, plan)
      _no_plan -> {:noreply, socket}
    end
  end

  @doc """
  The upload's progress callback: on the last chunk, the file is taken into
  the dialog's state. Nothing is read while no import dialog is open.
  """
  @spec uploaded(
          name :: :org_import,
          entry :: Phoenix.LiveView.UploadEntry.t(),
          socket :: Phoenix.LiveView.Socket.t()
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def uploaded(:org_import, %{done?: true} = entry, socket) do
    contents = consume_uploaded_entry(socket, entry, fn %{contents: c} -> {:ok, c} end)

    socket =
      put_dialog(socket, fn dialog ->
        %{dialog | file: %{name: entry.client_name, bytes: contents}, plan: nil}
      end)

    {:noreply, socket}
  end

  def uploaded(:org_import, _entry, socket), do: {:noreply, socket}

  # The upload is declared when the dialog first opens, not at mount, so the
  # page carries it only once someone imports.
  defp ensure_upload(socket) do
    if Map.has_key?(socket.assigns[:uploads] || %{}, :org_import) do
      socket
    else
      allow_upload(socket, :org_import,
        accept: ~w(.csv .json),
        max_entries: 1,
        max_file_size: Document.max_bytes(),
        auto_upload: true,
        progress: &uploaded/3,
        writer: fn _name, _entry, _socket -> {IxwayWeb.MemoryUploadWriter, []} end
      )
    end
  end

  defp preview(socket, file, project_id, options) do
    with {:ok, format} <- Document.format_for(file.name),
         {:ok, document} <- Import.parse(file.bytes, format),
         {:ok, effective_from} <- effective_from(options["effective_date"]),
         {:ok, plan} <-
           Import.preview(socket.assigns.current_scope, project_id, document,
             effective_from: effective_from,
             retire_missing: options["retire_missing"] == "true"
           ) do
      {:noreply,
       socket
       |> put_dialog(&%{&1 | step: :preview, plan: plan, notice: nil, show_unchanged: false})
       |> OrganizationArea.update_ui(&%{&1 | error: nil})}
    else
      {:error, reason} -> {:noreply, refuse(socket, reason)}
    end
  end

  # Re-planned first: a plan that changed since the preview is shown again
  # rather than applied, so nobody applies changes they did not review.
  defp apply_plan(socket, plan) do
    scope = socket.assigns.current_scope

    case Import.preview(scope, plan.project_id, plan.document,
           effective_from: plan.effective_from,
           retire_missing: plan.retire_missing
         ) do
      {:ok, %Plan{digest: digest}} when digest == plan.digest ->
        applied(socket, Import.apply(scope, plan), plan)

      {:ok, fresh} ->
        {:noreply, stale(socket, fresh)}

      {:error, reason} ->
        {:noreply, refuse(socket, reason)}
    end
  end

  # The tree's expansion is recomputed for the new shape, as when the page
  # opens: an import can add a whole tree under a parent shown closed.
  defp applied(socket, {:ok, _summary}, plan) do
    socket
    |> OrganizationArea.update_ui(&%{&1 | expanded: nil})
    |> OrganizationArea.written({:ok, plan}, imported(plan))
  end

  defp applied(socket, {:error, :stale_plan}, plan), do: {:noreply, stale(socket, plan)}
  defp applied(socket, {:error, reason}, _plan), do: {:noreply, refuse(socket, reason)}

  defp stale(socket, plan) do
    put_dialog(socket, fn dialog ->
      %{
        dialog
        | step: :preview,
          plan: plan,
          notice: "The organization changed since this preview; review the new plan."
      }
    end)
  end

  defp refuse(socket, reason),
    do: OrganizationArea.update_ui(socket, &%{&1 | error: refusal(reason)})

  defp refusal({:invalid, _errors}), do: "The file has errors. Fix them and preview again."

  defp refusal({:failed, entry, _reason}),
    do: "#{row_label(entry.at)} could not be applied, so nothing was imported."

  defp refusal(:rolled_back), do: "The import did not finish, so nothing was imported."
  defp refusal(reason), do: OrganizationArea.refusal(reason)

  defp effective_from(blank) when blank in [nil, ""], do: {:ok, nil}

  defp effective_from(value) do
    today = Date.utc_today()

    case Date.from_iso8601(value) do
      {:ok, ^today} -> {:ok, nil}
      {:ok, date} -> past(Date.compare(date, today), date)
      _ -> {:error, "Enter the effective date as a date."}
    end
  end

  defp past(:gt, _date), do: {:error, "The effective date is in the future."}
  defp past(_lt, date), do: {:ok, DateTime.new!(date, ~T[00:00:00], "Etc/UTC")}

  defp project(options, dialog) do
    ids = Enum.map(dialog.projects, &elem(&1, 1))
    if options["project_id"] in ids, do: options["project_id"], else: Project.default_id()
  end

  defp put_dialog(socket, fun) do
    case socket.assigns.org_ui.dialog do
      %{kind: :import} -> OrganizationArea.update_ui(socket, &%{&1 | dialog: fun.(&1.dialog)})
      _other -> socket
    end
  end
end
