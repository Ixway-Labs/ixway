defmodule IxwayWeb.SystemOneComponent do
  @moduledoc """
  Gateway › Routing › Judges: System One judge connections, and bounded
  evaluation evidence.

  Every edit stages the judge in the page's review draft
  (`IxwayWeb.Configure.JudgeChange`) and the review bar saves it, as for
  every other Configure change (ADR-0248 decision 2). A live component cannot
  hold the frame's draft, so it sends the change to the Configure LiveView
  (`{:configure_stage, change}`, `{:configure_unstage, key}`) and is handed
  the staged judges back as `staged`. A credential is chosen by reference
  from the vault; a new secret is stored there first, so no draft ever holds
  a key.

  The two paid actions, a compatibility check and an offline evaluation, stay
  explicit buttons: they are operations, not configuration.
  """
  use IxwayWeb, :live_component
  import Ecto.Query
  alias Ixway.Access
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{GatewayConfig, Secrets, SystemOneProfiles}
  alias Ixway.Routing.Intelligence.{Config, EndpointProbe, Report, Worker}
  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.JudgeChange
  alias IxwayWeb.Terms
  import IxwayWeb.RoutingSetupComponents, only: [routing_term: 1]

  @durations ~w(max_age_ms timeout_ms max_queue_age_ms)
  @duration %{control: :duration, base: :ms, units: [:ms, :s, :min], min: 1}

  @impl true
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         form: to_form(SystemOneProfiles.defaults(), as: :judge),
         editor_open: false,
         can_edit: false,
         advanced_open: false,
         form_errors: %{},
         key_search: "",
         key_page: 0,
         probing: nil,
         probe_result: nil,
         evidence: nil,
         evidence_loading: false,
         evidence_error: nil,
         message: nil,
         error: nil
       )}

  @impl true
  def update(assigns, socket),
    do:
      {:ok,
       socket
       |> assign(:staged, %{})
       |> assign(assigns)
       |> load()
       |> first_evidence()
       |> saved_new_judge()}

  # A new judge the review bar just saved reopens as the stored judge, so a
  # later edit is an edit of it rather than a second new judge.
  defp saved_new_judge(%{assigns: %{editor_open: true, form: form} = assigns} = socket) do
    name = form[:name].value

    with true <- form[:original_name].value in [nil, ""],
         false <- Map.has_key?(assigns.staged, JudgeChange.key(nil)),
         {:ok, profile} <- Map.fetch(assigns.judges, name) do
      assign(socket, :form, to_form(SystemOneProfiles.form(name, profile), as: :judge))
    else
      _still_new -> socket
    end
  end

  defp saved_new_judge(socket), do: socket

  defp load(socket) do
    assign(socket,
      judges: Config.profiles(),
      secrets: Enum.map(Secrets.list(), & &1.name),
      intents: intents(),
      card_intents: Registry.intents() |> Enum.map(&{&1.name, &1.name}) |> Enum.sort()
    )
    |> load_keys()
  end

  # The evidence report reads judgments and their ledger rows; it loads after
  # connect, off the render, so a slow database leaves this panel loading
  # instead of failing the whole page. The parent re-renders this component
  # on every staged change, so only the first update starts it.
  defp first_evidence(%{assigns: %{evidence: nil, evidence_loading: false}} = socket),
    do: load_evidence(socket)

  defp first_evidence(socket), do: socket

  defp load_evidence(socket) do
    if connected?(socket),
      do: start_evidence(socket, socket.assigns[:current_scope]),
      else: socket
  end

  defp start_evidence(socket, scope) do
    actor = Ixway.Commands.actor(scope)
    read = fn -> {:ok, Report.for_caller(scope)} end

    socket
    |> assign(evidence_loading: true, evidence_error: nil)
    |> start_async(:evidence, fn ->
      IxwayWeb.ComponentAccess.run_async(actor, :configure_gateway, read)
    end)
  end

  defp load_keys(socket) do
    projects = Access.projects(socket.assigns[:current_scope], :people_read)
    search = "%" <> socket.assigns.key_search <> "%"
    offset = socket.assigns.key_page * 50

    keys =
      Ixway.Repo.all(
        from(k in Ixway.Gateway.Key,
          where: k.status == "active" and is_nil(k.role) and k.project_id in ^projects,
          where: ilike(k.name, ^search),
          order_by: [k.name, k.id],
          limit: 51,
          offset: ^offset,
          select: {k.name, k.id}
        )
      )

    assign(socket, api_keys: Enum.take(keys, 50), more_keys: length(keys) > 50)
  end

  defp intents do
    for intent <- Registry.intents(),
        match?({:ok, _, _}, Worker.configuration(intent.name)),
        do: {intent.name, intent.name}
  end

  # A new dialog discards its own draft. Closing a stored judge keeps staged edits.
  defp authorized_handle_event("cancel_judge", params, socket) do
    if params["discard_new"] == true && socket.assigns.form[:original_name].value in [nil, ""],
      do: send(self(), {:configure_unstage, JudgeChange.key(nil)})

    {:noreply,
     assign(socket,
       editor_open: false,
       form: to_form(SystemOneProfiles.defaults(), as: :judge),
       form_errors: %{},
       error: nil
     )}
  end

  defp authorized_handle_event("delete_judge", %{"name" => name, "revision" => revision}, socket) do
    if SystemOneProfiles.revision(name) == revision do
      send(
        self(),
        {:configure_stage,
         %{
           key: JudgeChange.key(name),
           object: JudgeChange,
           payload: %{delete: name},
           revision: revision
         }}
      )

      {:noreply,
       assign(socket,
         editor_open: false,
         message: "Deletion staged. Review and save it with the bar below."
       )}
    else
      {:noreply, assign(socket, :error, "This judge changed. Reload before deleting it.")}
    end
  end

  defp authorized_handle_event("new_judge", _, socket) do
    params = staged_params(socket, nil) || SystemOneProfiles.defaults()

    {:noreply,
     assign(socket,
       form: to_form(params, as: :judge),
       editor_open: true,
       form_errors: %{},
       error: nil,
       message: nil
     )}
  end

  defp authorized_handle_event("edit_judge", %{"name" => name}, socket) do
    case Config.fetch(name) do
      {:ok, profile} ->
        params = staged_params(socket, name) || SystemOneProfiles.form(name, profile)

        {:noreply,
         assign(socket,
           form: to_form(params, as: :judge),
           editor_open: true,
           form_errors: %{},
           error: nil,
           message: nil
         )}

      _ ->
        {:noreply, assign(socket, :error, "Judge no longer exists.")}
    end
  end

  defp authorized_handle_event("change_judge", %{"judge" => params} = event, socket) do
    search = String.slice(event["key_search"] || socket.assigns.key_search, 0, 160)
    page = if search == socket.assigns.key_search, do: socket.assigns.key_page, else: 0
    draft = SystemOneProfiles.draft(durations(params), socket.assigns.form.params)

    socket =
      socket
      |> assign(
        form: to_form(draft, as: :judge),
        editor_open: true,
        form_errors: check_errors(draft),
        error: nil,
        message: nil,
        key_search: search,
        key_page: page
      )
      |> stage(draft)
      |> load_keys()

    if event["review"] == "true" && socket.assigns.form_errors == %{},
      do: send(self(), :review_judge_draft)

    {:noreply, socket}
  end

  defp authorized_handle_event("key_page", %{"direction" => direction}, socket) do
    page =
      case direction do
        "next" ->
          if socket.assigns.more_keys,
            do: socket.assigns.key_page + 1,
            else: socket.assigns.key_page

        "previous" ->
          max(socket.assigns.key_page - 1, 0)
      end

    {:noreply, socket |> assign(:key_page, page) |> load_keys()}
  end

  defp authorized_handle_event("import_model_cards", _, socket) do
    draft = socket.assigns.form.params

    case SystemOneProfiles.import_model_cards(
           draft,
           draft["cards_intent"],
           GatewayConfig.editable()
         ) do
      {:ok, params, result} ->
        {:noreply,
         socket
         |> assign(
           form: to_form(params, as: :judge),
           advanced_open: true,
           form_errors: %{},
           error: nil,
           message: imported_cards_message(result)
         )
         |> stage(params)}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           advanced_open: true,
           form_errors: save_errors(reason),
           error: "Model cards were not added. Your draft is unchanged.",
           message: nil
         )}
    end
  end

  defp authorized_handle_event("refresh_evidence", _params, socket),
    do: {:noreply, socket |> load() |> load_evidence()}

  defp authorized_handle_event(
         "probe_judge",
         %{"name" => name},
         %{assigns: %{probing: nil}} = socket
       ) do
    caller = socket.assigns.current_scope

    socket
    |> assign(probing: name, probe_result: nil, error: nil)
    |> IxwayWeb.ComponentAccess.start_async(:endpoint_probe, :operator_manage, fn ->
      EndpointProbe.run_checked(caller, name, evaluate: true)
    end)
  end

  defp authorized_handle_event("probe_judge", _, socket), do: {:noreply, socket}

  defp authorized_handle_event("evaluate_request", %{"evaluation" => params}, socket) do
    with {:ok, id} <- Ecto.UUID.cast(params["request_id"]),
         {:ok, _job} <- Worker.request(socket.assigns.current_scope, id, params["intent"]) do
      {:noreply,
       assign(socket,
         error: nil,
         message:
           "Offline evaluation queued. Refresh evidence after it finishes. This cannot change live routing."
       )}
    else
      _ ->
        {:noreply,
         assign(socket,
           message: nil,
           error:
             "Choose a configured System One routing profile and a valid recorded request ID."
         )}
    end
  end

  # The judge as edited, staged in the frame's draft; edited back to what is
  # stored, unstaged. The credential field never rides the draft.
  defp stage(socket, params) do
    params = Map.delete(params, "credential_value")
    original = blank_to_nil(params["original_name"])
    key = JudgeChange.key(original)

    unchanged? =
      case JudgeChange.saved_form(original) do
        nil ->
          JudgeChange.changes(nil, Map.delete(params, "name")) == [] and
            params["name"] in [nil, ""]

        saved ->
          JudgeChange.changes(saved, params) == []
      end

    if unchanged?,
      do: send(self(), {:configure_unstage, key}),
      else:
        send(
          self(),
          {:configure_stage,
           %{
             key: key,
             object: JudgeChange,
             payload: %{original: original, params: params},
             revision: JudgeChange.revision(original)
           }}
        )

    socket
  end

  defp staged_params(socket, name) do
    case Map.get(socket.assigns.staged, JudgeChange.key(name)) do
      %{payload: %{params: params}} -> params
      _none -> nil
    end
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  # Durations post a number and a unit; the judge stores milliseconds.
  defp durations(params) do
    Enum.reduce(@durations, params, fn field, acc ->
      case Controls.submitted_value(@duration, acc, field) do
        {:ok, value} -> acc |> Map.put(field, whole(value)) |> Map.delete(field <> "_unit")
        _unchanged -> Map.delete(acc, field <> "_unit")
      end
    end)
  end

  defp whole(value) do
    case Integer.parse(value) do
      {ms, ""} -> ms
      _not_whole -> value
    end
  end

  defp authorized_handle_async(:endpoint_probe, {:ok, {:ok, report}}, socket),
    do:
      {:noreply,
       socket |> assign(probing: nil, probe_result: report) |> load() |> load_evidence()}

  defp authorized_handle_async(:endpoint_probe, _, socket),
    do:
      {:noreply,
       socket
       |> assign(
         probing: nil,
         error: "Probe did not complete. Inspect the evidence ledger before retrying."
       )
       |> load()
       |> load_evidence()}

  defp imported_cards_message(%{added: count, missing: missing}) do
    missing_text =
      case missing do
        [] ->
          ""

        targets ->
          names =
            Enum.map_join(Enum.take(targets, 8), ", ", &(&1["backend"] <> "/" <> &1["model"]))

          more = if length(targets) > 8, do: " and #{length(targets) - 8} more", else: ""
          " Missing imported descriptions: " <> names <> more <> "."
      end

    "Added #{count} imported model cards to the draft. Existing cards were preserved." <>
      missing_text <> " Review the cards and save the judge to apply them."
  end

  # What Save would refuse, shown beside the form while the draft is edited.
  defp check_errors(draft) do
    case SystemOneProfiles.check(draft) do
      :ok -> %{}
      {:error, reason} -> save_errors(reason)
    end
  end

  defp save_errors({:validation, errors}), do: errors
  defp save_errors(reason) when is_binary(reason), do: %{"save" => reason}

  defp save_errors(_),
    do: %{"save" => "The configuration could not be stored. Check the server logs and try again."}

  defp field_errors(errors, field), do: List.wrap(errors[field])
  defp selected_keys(form), do: Enum.reject(List.wrap(form[:api_key_ids].value), &(&1 == ""))

  defp off_page_keys(form, keys) do
    visible = MapSet.new(keys, &elem(&1, 1))
    Enum.reject(selected_keys(form), &MapSet.member?(visible, &1))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="mb-6 rounded-box border border-base-300 bg-base-100">
      <div class="border-b border-base-300 p-4">
        <div class="flex flex-wrap items-start justify-between gap-3">
          <h2 class="text-base font-semibold">
            <.routing_term term={:system_one} /> Judges
          </h2>
          <Controls.add_button
            :if={!@editor_open || @form[:original_name].value in [nil, ""]}
            id="system-one-new-judge"
            label="Add judge"
            click="new_judge"
            phx-target={@myself}
            disabled={!@can_edit}
          />
        </div>
        <p class="mt-1 text-sm text-muted">
          A <.routing_term term={:judge} label="judge" /> scores answers in the background.
          Saving a connection makes no billable calls.
          <.link
            id="system-one-docs"
            href={Ixway.Docs.url("judges-and-experiments#judges")}
            target="_blank"
            class="link"
          >How judges work</.link>
          <.link
            :if={Configure.viewable?(@current_scope, "intelligence")}
            id="system-one-intelligence"
            navigate={Configure.area_path("intelligence")}
            class="link"
          >
            Ixway Intelligence
          </.link>
        </p>
        <p :if={@message} role="status" class="mt-3 text-sm">{@message}</p>
        <p :if={@error} role="alert" class="mt-3 text-error">{@error}</p>
      </div>
      <div :if={@judges != %{}}>
        <.live_component
          module={IxwayWeb.DataTable}
          id="system-one-judges"
          rows={judge_rows(@judges, @staged)}
          row_id={& &1.id}
          row_event={&{"edit_judge", %{"name" => &1.name}}}
          row_target={@myself}
          sort={{:name, :asc}}
        >
          <:col :let={judge} label="Judge" sort={:name}>
            {judge.name}
            <span :if={judge.staged?} class="ix-tag is-changed">changed</span>
          </:col>
          <:col :let={judge} label="Model" sort={:model} class="font-mono text-xs">
            {judge.model}
          </:col>
          <:col :let={judge} label="Location" sort={:location}>{judge.location}</:col>
          <:col :let={judge} label="Actions" align="right" width={88} pinned={:end}>
            <Controls.row_menu
              id={"judge-menu-" <> judge.id}
              label={"Actions for judge #{judge.name}"}
            >
              <:item
                id={"judge-edit-" <> judge.id}
                label="Edit"
                icon="hero-pencil-square"
                click="edit_judge"
                values={%{name: judge.name}}
                target={@myself}
              />
              <:item
                :if={@can_edit}
                id={"judge-delete-" <> judge.id}
                label="Delete"
                icon="hero-trash"
                danger
                click="delete_judge"
                values={%{name: judge.name, revision: Config.fingerprint(judge.profile)}}
                target={@myself}
              />
            </Controls.row_menu>
          </:col>
        </.live_component>
      </div>
      <p :if={@judges == %{}} class="p-4 text-sm text-base-content/60">
        No judges configured. Existing routing remains active.
      </p>
      <.editor_surface
        :if={@editor_open && @form[:original_name].value in [nil, ""] && !assigns[:review_open]}
        id="system-one-create-judge"
        title="Add judge"
        staged={staged?(@staged, @form)}
        return_focus="system-one-new-judge"
        cancel={JS.push("cancel_judge", target: @myself, value: %{discard_new: true})}
      >
        {judge_editor(assigns)}
      </.editor_surface>
      <%= if @editor_open && @form[:original_name].value not in [nil, ""] do %>
        {judge_editor(assigns)}
      <% end %>
      <details id="system-one-probe" class="border-t border-base-300 p-4">
        <summary class="cursor-pointer text-sm font-medium">Test endpoint compatibility</summary>
        <p class="my-3 text-xs text-muted">
          Each test authorizes two paid synthetic evaluations, recorded in the usage ledger.
          It checks the contract, not accuracy.
        </p>
        <button
          :for={{name, profile} <- @judges}
          :if={profile["enabled"]}
          class="btn btn-sm mr-2"
          phx-click="probe_judge"
          phx-value-name={name}
          phx-target={@myself}
          disabled={@probing != nil}
        >Run two paid checks · {name}</button>
        <p :if={@probing} role="status" class="my-2 text-sm">Checking {@probing}…</p>
        <pre
          :if={@probe_result}
          class="mt-3 max-h-96 overflow-auto rounded-box bg-base-200 p-3 text-xs"
        >{Jason.encode!(@probe_result, pretty: true)}</pre>
      </details>
      <details id="system-one-evidence" class="border-t border-base-300 p-4">
        <summary class="cursor-pointer text-sm font-medium">
          Evaluation evidence and offline testing
        </summary>
        <div class="mt-3 flex items-center justify-between gap-3">
          <p :if={@evidence} class="text-sm">
            {delimit(length(@evidence.rows))} recent evaluations · {IxwayWeb.Terms.measure(:spend)}
            <.money
              amount={if Enum.any?(@evidence.rows, & &1.cost_usd), do: @evidence.cost_usd}
              unpriced_count={@evidence.unpriced}
            /> · {delimit(@evidence.ledger_missing)} awaiting ledger
          </p>
          <p :if={!@evidence && @evidence_loading} role="status" class="text-sm text-muted">
            Loading evaluation evidence…
          </p>
          <p :if={!@evidence && !@evidence_loading && !@evidence_error} class="text-sm text-muted">
            Evaluation evidence loads once the page connects.
          </p>
          <button
            phx-click="refresh_evidence"
            phx-target={@myself}
            class="btn btn-ghost btn-xs"
            disabled={@evidence_loading}
          >Refresh evidence</button>
        </div>
        <p
          :if={@evidence_error}
          id="system-one-evidence-error"
          role="alert"
          class="mt-2 text-sm text-error"
        >
          {@evidence_error}
        </p>
        <p :if={@evidence} class="mt-2 text-xs text-base-content/65">{@evidence.interpretation}</p>
        <p :if={@evidence && @evidence.truncated} class="mt-2 text-xs">
          Showing the latest 50 evaluations. Use the report command for a bounded cohort.
        </p>
        <div :if={@evidence} class="overflow-x-auto">
          <table class="table table-xs" id="system-one-evidence-table">
            <thead>
              <tr>
                <th>Source request</th><th>Mode / purpose</th><th>Result</th><th>Cost</th><th>
                  Details
                </th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @evidence.rows} id={"judgment-#{row.id}"}>
                <td>
                  <span :if={row.source == "probe"}>Synthetic probe</span>
                  <.link
                    :if={row.source != "probe"}
                    data-row-link
                    navigate={IxwayWeb.Drill.to({:request, row.request_id}, %{via: @via})}
                    class="link"
                  >{String.slice(
                    row.request_id,
                    0,
                    8
                  )}</.link>
                </td>
                <td>{Terms.humanize(row.source)} / {Terms.humanize(row.purpose)}</td><td>
                  {row.verdict}<span :if={row.reason}> · {row.reason}</span>
                </td>
                <td>
                  <.link
                    :if={row.judge_request_id}
                    navigate={IxwayWeb.Drill.to({:request, row.judge_request_id}, %{via: @via})}
                    class="link"
                  ><.evidence_cost row={row} /></.link><span :if={!row.judge_request_id}><.evidence_cost row={
                    row
                  } /></span>
                </td>
                <td>
                  <details>
                    <summary class="cursor-pointer">Inspect evidence</summary>
                    <p>
                      {row.returned_model || row.requested_model} · {if is_integer(row.latency_ms),
                        do: IxwayWeb.DurationText.format(row.latency_ms),
                        else: "Not measured"}
                    </p>
                    <p class="font-mono text-xs break-all">Policy: {row.generation}</p>
                    <p class="font-mono text-xs">Questions: {row.question_revision}</p>
                    <pre class="max-w-lg overflow-auto text-xs">{Jason.encode!(row.answers, pretty: true)}</pre>
                  </details>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <.form
          for={to_form(%{}, as: :evaluation)}
          id="system-one-evaluate-form"
          phx-submit="evaluate_request"
          phx-target={@myself}
          class="mt-4 grid gap-3 sm:grid-cols-2"
        >
          <.input
            name="evaluation[request_id]"
            id="system-one-request-id"
            value=""
            label="Recorded request UUID"
            required
          />
          <Controls.field_picker
            name="evaluation[intent]"
            id="system-one-eval-intent"
            value=""
            label="System One routing profile"
            options={@intents}
            prompt="Choose a routing profile"
          />
          <p class="sm:col-span-2 text-xs text-muted">
            Offline results never change live routing. A combined profile may make two paid calls.
          </p>
          <div><.button variant="primary">Queue paid offline evaluation</.button></div>
        </.form>
      </details>
    </section>
    """
  end

  attr :row, :map, required: true, doc: "an evaluation row of `Report`"

  # One judge request's cost, so unit money. `pending_ledger` is the ledger
  # row not yet written; `not_attempted` has no judge request at all.
  defp evidence_cost(%{row: %{cost_state: "pending_ledger"}} = assigns),
    do: ~H"<.money pending />"

  defp evidence_cost(%{row: %{cost_state: "unpriced"}} = assigns),
    do: ~H"<.money unpriced />"

  defp evidence_cost(assigns), do: ~H"<.money unit amount={@row.cost_usd} />"

  attr :form, :any, required: true
  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :control, :map, required: true

  defp judge_number(assigns) do
    ~H"""
    <div class="ix-field">
      <label for={"judge_#{@field}"} class="label">{@label}</label>
      <Controls.number
        id={"judge_#{@field}"}
        name={"judge[#{@field}]"}
        value={@form[@field].value}
        control={@control}
        phx-debounce="400"
      />
    </div>
    """
  end

  attr :form, :any, required: true
  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :max, :integer, default: nil

  defp judge_duration(assigns) do
    assigns = assign(assigns, :control, Map.put(@duration, :max, assigns.max))

    ~H"""
    <div class="ix-field">
      <label for={"judge_#{@field}"} class="label">{@label}</label>
      <Controls.duration
        id={"judge_#{@field}"}
        name={"judge[#{@field}]"}
        value={@form[@field].value}
        control={@control}
        phx-debounce="400"
      />
    </div>
    """
  end

  attr :form, :any, required: true
  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :period, :string, default: nil

  defp judge_money(assigns) do
    ~H"""
    <div class="ix-field">
      <label for={"judge_#{@field}"} class="label">{@label}</label>
      <Controls.money
        id={"judge_#{@field}"}
        name={"judge[#{@field}]"}
        value={@form[@field].value}
        period={@period}
        phx-debounce="400"
      />
    </div>
    """
  end

  defp staged?(staged, form),
    do: Map.has_key?(staged, JudgeChange.key(form[:original_name].value))

  defp judge_editor(assigns) do
    ~H"""
    <section
      id="system-one-judge-editor"
      class="space-y-4 border-t border-base-300 p-4"
    >
      <div
        :if={@form[:original_name].value not in [nil, ""]}
        class="flex flex-wrap items-baseline justify-between gap-2"
      >
        <h3 class="text-sm font-semibold">
          Judge {@form[:original_name].value}
          <span :if={staged?(@staged, @form)} class="ix-tag is-changed">changed</span>
        </h3>
        <button
          type="button"
          id="system-one-close"
          class="btn btn-ghost btn-xs"
          phx-click="cancel_judge"
          phx-target={@myself}
        >Close</button>
      </div>
      <p class="text-xs text-muted">
        Changes are staged; the review bar saves them.
        <.link
          href={Ixway.Docs.url("judges-and-experiments#system-one")}
          target="_blank"
          class="link"
        >
          What a judge connection declares
        </.link>
      </p>
      <.form
        for={@form}
        id="system-one-judge-form"
        phx-change="change_judge"
        phx-submit={@form[:original_name].value in [nil, ""] && "change_judge"}
        phx-target={@myself}
        novalidate
        class="grid gap-4 sm:grid-cols-2"
      >
        <.input field={@form[:original_name]} type="hidden" />
        <div
          :if={@form_errors != %{}}
          id="system-one-save-errors"
          role="alert"
          class="sm:col-span-2 rounded-box border border-error/30 bg-error/5 p-3 text-sm text-error"
        >
          <p class="font-medium">Save would be refused</p>
          <ul class="mt-1 list-disc pl-5">
            <li :for={{_field, message} <- Enum.sort(@form_errors)}>{message}</li>
          </ul>
        </div>
        <.input
          field={@form[:name]}
          label="Connection name"
          required
          readonly={@form[:original_name].value not in [nil, ""]}
          phx-debounce="400"
          errors={field_errors(@form_errors, "name")}
        />
        <div class="ix-field">
          <span class="label">Evaluations</span>
          <Controls.toggle
            id="judge_enabled"
            name="judge[enabled]"
            checked={@form[:enabled].value in [true, "true"]}
            label="Allow evaluations and use this judge's evidence"
            disabled={!@can_edit}
          />
        </div>
        <div class="ix-field sm:col-span-2">
          <span id="judge_provider-label" class="label">Provider</span>
          <Controls.segmented
            id="judge_provider"
            aria-labelledby="judge_provider-label"
            name="judge[provider]"
            value={@form[:provider].value}
            options={[
              {"Compatible endpoint", "endpoint"},
              {"TypeSafe Jev", "typesafe"},
              {"Cloudflare Clef", "cloudflare"}
            ]}
            disabled={!@can_edit}
          />
        </div>
        <.input
          :if={@form[:provider].value != "cloudflare"}
          field={@form[:model]}
          label="Pinned model version"
          required
          phx-debounce="400"
          errors={field_errors(@form_errors, "model")}
        />
        <div :if={@form[:provider].value == "cloudflare"} class="ix-field">
          <span id="judge_model-label" class="label">Clef model</span>
          <Controls.segmented
            id="judge_model"
            aria-labelledby="judge_model-label"
            name="judge[model]"
            value={@form[:model].value}
            options={[{"Clef", "clef"}, {"Clef Flash", "clef-flash"}]}
            disabled={!@can_edit}
          />
        </div>
        <.input
          :if={@form[:provider].value == "cloudflare"}
          field={@form[:account_id]}
          label="Cloudflare Account ID"
          required
          placeholder="32-character Account ID"
          phx-debounce="400"
          errors={field_errors(@form_errors, "base_url")}
        />
        <.input
          field={@form[:base_url]}
          label="Endpoint URL"
          type="url"
          readonly={@form[:provider].value in ["cloudflare", "typesafe"]}
          required
          phx-debounce="400"
          errors={field_errors(@form_errors, "base_url")}
        />
        <div class="ix-field">
          <span id="judge_residency-label" class="label">Judge location</span>
          <Controls.segmented
            id="judge_residency"
            aria-labelledby="judge_residency-label"
            name="judge[residency]"
            value={@form[:residency].value}
            options={[{"Cloud", "cloud"}, {"Declared local", "local"}]}
            disabled={!@can_edit}
          />
        </div>
        <div class="ix-field">
          <span id="judge_credential_kind-label" class="label">Credential</span>
          <Controls.segmented
            id="judge_credential_kind"
            aria-labelledby="judge_credential_kind-label"
            name="judge[credential_kind]"
            value={@form[:credential_kind].value}
            options={[
              {"Stored secret", "secret"},
              {"Environment variable", "env"},
              {"None", "none"}
            ]}
            disabled={!@can_edit}
          />
          <Controls.secret_picker
            :if={@form[:credential_kind].value == "secret"}
            id="judge_credential_name"
            name="judge[credential_name]"
            value={@form[:credential_name].value}
            secrets={@secrets}
            store_href={Configure.tab_path("access", "secrets", secret: "new")}
            disabled={!@can_edit}
          />
          <input
            :if={@form[:credential_kind].value == "env"}
            type="text"
            id="judge_credential_env"
            name="judge[credential_name]"
            value={@form[:credential_name].value}
            placeholder="JUDGE_API_KEY"
            phx-debounce="400"
            class="input input-sm w-full font-mono"
            disabled={!@can_edit}
          />
          <span class="text-xs text-muted">
            A key is stored in the vault and chosen here by name; it is never shown again.
          </span>
        </div>
        <details
          :if={@form[:provider].value == "endpoint" and !Ixway.ManagedPolicy.managed?()}
          id="system-one-runtime-evidence"
          class="sm:col-span-2 rounded-box border border-base-300 p-3 space-y-2"
        >
          <summary class="cursor-pointer font-medium">Runtime evidence (optional)</summary>
          <Controls.toggle
            :if={!Ixway.ManagedPolicy.managed?()}
            id="judge_return_meta"
            name="judge[return_meta]"
            checked={@form[:return_meta].value in [true, "true"]}
            label="Retain bounded runtime identity and queue/compute timings"
            disabled={!@can_edit}
          />
          <.input
            :if={!Ixway.ManagedPolicy.managed?()}
            field={@form[:resource_key]}
            label="Shared physical resource key (if any)"
            placeholder="resource:workstation-gpu-0"
          />
          <.info label="Runtime metadata and shared resource limits">
            Metadata is provider-reported evidence. A bound native Chat resource refuses decision compute until that protocol and cancellation custody are qualified. Separate endpoints do not prove separate hardware.
          </.info>
        </details>
        <details
          id="system-one-api-access"
          class="sm:col-span-2 rounded-box border border-base-300 p-3"
        >
          <summary class="cursor-pointer text-sm font-medium">Public System One API access</summary>
          <div class="mt-3">
            <Controls.toggle
              id="judge_api_enabled"
              name="judge[api_enabled]"
              checked={@form[:api_enabled].value in [true, "true"]}
              label="Serve typed evaluations at /v1/systemone"
              disabled={!@can_edit}
            />
          </div>
          <div id="system-one-key-picker" class="mt-3">
            <p class="text-sm font-medium">
              Authorized client keys · {length(selected_keys(@form))} selected
            </p>
            <p class="text-xs text-muted">Only selected keys can call this model, up to 256.</p>
            <.input
              name="key_search"
              id="system-one-key-search"
              type="search"
              value={@key_search}
              label="Search client keys"
              phx-debounce="200"
            />
            <input type="hidden" name="judge[api_key_ids][]" value="" />
            <input
              :for={id <- off_page_keys(@form, @api_keys)}
              type="hidden"
              name="judge[api_key_ids][]"
              value={id}
            />
            <div class="max-h-48 overflow-y-auto rounded-box border border-base-300 p-2">
              <%!-- The core checkbox emits a false sentinel; array-valued key checkboxes must omit unchecked entries. --%>
              <label
                :for={{name, id} <- @api_keys}
                class="flex cursor-pointer items-center gap-2 p-2 text-sm"
              >
                <input
                  id={"judge-key-#{id}"}
                  type="checkbox"
                  class="checkbox checkbox-sm"
                  name="judge[api_key_ids][]"
                  value={id}
                  checked={id in selected_keys(@form)}
                />
                <span class="break-all">{name}</span>
              </label>
              <p :if={@api_keys == []} class="p-2 text-sm text-muted">
                No matching active client keys.
              </p>
            </div>
            <div class="mt-2 flex items-center gap-3">
              <button
                type="button"
                class="btn btn-xs"
                phx-click="key_page"
                phx-target={@myself}
                phx-value-direction="previous"
                disabled={@key_page == 0}
              >Previous keys</button>
              <span class="text-xs">Page {@key_page + 1}</span>
              <button
                type="button"
                class="btn btn-xs"
                phx-click="key_page"
                phx-target={@myself}
                phx-value-direction="next"
                disabled={!@more_keys}
              >Next keys</button>
            </div>
          </div>
        </details>
        <details
          id="system-one-advanced"
          open={@advanced_open}
          class="sm:col-span-2 rounded-box border border-base-300 p-3"
        >
          <summary class="cursor-pointer text-sm font-medium">
            Thresholds, <.routing_term term={:capability_card} label="capability cards" />
            and accounting
          </summary>
          <p class="mt-2 text-xs text-muted">
            Thresholds are judgments until calibrated on your traffic.
            <.link
              href={Ixway.Docs.url("judges-and-experiments#system-one")}
              target="_blank"
              class="link"
            >Thresholds, cards and limits</.link>
          </p>
          <div class="mt-3 grid gap-4 sm:grid-cols-2">
            <.judge_number
              form={@form}
              field={:threshold}
              label="Candidate adequacy threshold"
              control={%{min: 0.5, max: 1, step: 0.01}}
            />
            <.judge_number
              form={@form}
              field={:answer_threshold}
              label="Answer escalation threshold"
              control={%{min: 0.5, max: 1, step: 0.01}}
            />
            <.judge_duration
              form={@form}
              field={:max_age_ms}
              label="Task evidence freshness"
              max={86_400_000}
            />
            <.judge_duration
              form={@form}
              field={:timeout_ms}
              label="Evaluation timeout"
              max={30_000}
            />
            <.judge_number
              form={@form}
              field={:max_request_bytes}
              label="Maximum evaluation size"
              control={%{unit: "bytes", min: 1024, max: 131_072, step: 1024}}
            />
            <.input field={@form[:epoch]} label="Policy epoch" required phx-debounce="400" />
            <.judge_number
              form={@form}
              field={:sample_rate}
              label="Evaluation sampling rate"
              control={%{min: 0, max: 1, step: 0.01}}
            />
            <.judge_duration form={@form} field={:max_queue_age_ms} label="Maximum queued age" />
            <.judge_number
              form={@form}
              field={:max_concurrent}
              label="Concurrent calls per judge"
              control={%{min: 1, step: 1}}
            />
            <.judge_number
              form={@form}
              field={:calls_per_minute}
              label="Calls per minute"
              control={%{unit: "per minute", min: 1, step: 1}}
            />
            <.judge_number
              form={@form}
              field={:failure_limit}
              label="Errors before a 60-second pause"
              control={%{min: 1, step: 1}}
            />
            <.judge_money form={@form} field={:reservation_usd} label="Reservation per call" />
            <.judge_money
              form={@form}
              field={:daily_budget_usd}
              label="Daily judge budget"
              period="per UTC day"
            />
            <.judge_money
              form={@form}
              field={:input_rate}
              label="Declared input rate"
              period="per million tokens"
            />
            <.judge_money
              form={@form}
              field={:output_rate}
              label="Declared output rate"
              period="per million tokens"
            />
            <div class="sm:col-span-2">
              <.input
                field={@form[:rate_source]}
                label="Rate source and effective date"
                phx-debounce="400"
              />
              <p class="text-xs text-muted">Leave both rates empty to keep cost unknown.</p>
            </div>
            <div class="sm:col-span-2 space-y-2">
              <Controls.field_picker
                field={@form[:cards_intent]}
                label="Import cards from routing profile"
                options={[{"Choose a routing profile", ""} | @card_intents]}
              />
              <button
                type="button"
                id="system-one-import-model-cards"
                class="btn btn-sm"
                phx-click="import_model_cards"
                phx-target={@myself}
                disabled={!@can_edit}
              >Add imported model cards</button>
              <p class="text-xs text-muted">Fills only missing cards, into this draft.</p>
              <.input
                field={@form[:cards_json]}
                label="Capability cards (JSON array: backend, model, description)"
                type="textarea"
                rows="6"
                phx-debounce="600"
                errors={field_errors(@form_errors, "cards_json")}
              />
            </div>
          </div>
        </details>
        <button
          :if={@form[:original_name].value in [nil, ""]}
          id="system-one-review-judge"
          name="review"
          value="true"
          disabled={!@can_edit || !staged?(@staged, @form) || @form_errors != %{}}
          class="btn btn-primary justify-self-start sm:col-span-2"
        >Review changes</button>
      </.form>
    </section>
    """
  end

  # A staged edit appears on its row while review is pending.
  defp judge_rows(judges, staged) do
    for {name, profile} <- judges do
      %{
        id: Base.url_encode64(name, padding: false),
        name: name,
        profile: profile,
        model: profile["model"],
        location: judge_location(profile["residency"]),
        staged?: Map.has_key?(staged, JudgeChange.key(name))
      }
    end
  end

  defp judge_location("local"), do: "Declared local"
  defp judge_location(residency), do: Terms.humanize(residency)
  @impl true
  # Discard is local state only and must still work after write assurance expires.
  def handle_event("cancel_judge", params, socket),
    do: authorized_handle_event("cancel_judge", params, socket)

  def handle_event(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_event(name, params, socket)
    end)
  end

  # The evidence result only assigns what the task read under a fresh
  # authority check (`ComponentAccess.run_async/3`), so it does not go
  # through the checked-command transaction and its authority lock.
  @impl true
  def handle_async(:evidence, {:ok, {:ok, report}}, socket),
    do: {:noreply, assign(socket, evidence: report, evidence_loading: false)}

  def handle_async(:evidence, {:ok, {:error, :authority_revoked}}, socket),
    do:
      {:noreply,
       assign(socket,
         evidence: nil,
         evidence_loading: false,
         evidence_error: "Your current permissions no longer include this evidence."
       )}

  def handle_async(:evidence, _failed, socket),
    do:
      {:noreply,
       assign(socket,
         evidence_loading: false,
         evidence_error: "Evaluation evidence did not load. Refresh evidence to try again."
       )}

  def handle_async(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_async(name, params, socket)
    end)
  end
end
