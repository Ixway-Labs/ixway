defmodule IxwayWeb.SystemOneCampaignComponent do
  @moduledoc "Operator workflow for shadow comparison, qualification, controlled routing and rollback."
  use IxwayWeb, :live_component
  alias Ixway.Gateway.Registry

  alias Ixway.Routing.Intelligence.{
    Admission,
    Archive,
    Campaign,
    CampaignReport,
    Campaigns,
    Config,
    Qualification,
    Report
  }

  alias IxwayWeb.{Charts, ComponentAccess, RoutingGlossary, Terms}
  import IxwayWeb.RoutingSetupComponents, only: [routing_term: 1]

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       loaded: false,
       selected: nil,
       report: nil,
       qualification: nil,
       selected_dataset: nil,
       calibration: nil,
       message: nil,
       error: nil,
       form: to_form(Campaigns.defaults(), as: :campaign)
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, if(socket.assigns.loaded, do: socket, else: load(socket))}
  end

  defp load(socket) do
    socket =
      assign(socket,
        loaded: true,
        campaigns: Campaigns.list(),
        datasets: Qualification.datasets(),
        judges: Enum.map(Config.profiles(), fn {name, _} -> {name, name} end),
        intents:
          for(
            i <- Registry.intents(),
            not match?({Ixway.Gateway.Routing.SystemOne, _}, i.strategy),
            do: {i.name, i.name}
          )
      )

    if socket.assigns.selected do
      selected = Ixway.Repo.get!(Campaign, socket.assigns.selected.id)

      assign(socket,
        selected: selected,
        report: CampaignReport.run(selected),
        qualification: Qualification.for_campaign(selected),
        events: Campaigns.events(selected.id),
        health: Admission.health(selected.config["profile"]),
        current: Campaigns.current?(selected)
      )
    else
      socket
    end
  end

  defp authorized_handle_event("create_campaign", %{"campaign" => params}, socket) do
    case Campaigns.create(params, socket.assigns.current_scope.user.id) do
      {:ok, campaign} ->
        socket
        |> assign(
          selected: campaign,
          error: nil,
          message:
            "Shadow campaign started. The incumbent still dispatches requests; paid background evaluation is enabled."
        )
        |> reload_after_command()

      {:error, _} ->
        {:noreply,
         assign(socket,
           error:
             "Check the routing profile, judge and limits. Each profile can have one active campaign.",
           message: nil
         )}
    end
  end

  defp authorized_handle_event("inspect_campaign", %{"id" => id}, socket) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        {:noreply,
         socket |> assign(selected: Ixway.Repo.get!(Campaign, id), error: nil) |> load()}

      _ ->
        {:noreply, socket}
    end
  end

  defp authorized_handle_event("refresh_campaigns", _, socket), do: {:noreply, load(socket)}

  defp authorized_handle_event("transition_campaign", %{"phase" => phase}, socket) do
    campaign = socket.assigns.selected

    result =
      Campaigns.transition(
        campaign.id,
        phase,
        campaign.revision,
        socket.assigns.current_scope.user.id,
        if(phase == "stopped", do: "operator_stop")
      )

    socket =
      case result do
        {:ok, row} ->
          assign(socket,
            selected: row,
            error: nil,
            message:
              "Campaign is now: #{RoutingGlossary.phase_label(row.phase)}. Assignment remains stable; a stop restores the current routing."
          )

        {:error, _} ->
          assign(socket,
            error:
              "Transition refused. Review the qualification and promotion checks below, then refresh if the configuration changed.",
            message: nil
          )
      end

    reload_after_result(socket, result)
  end

  defp authorized_handle_event("archive_campaign", _, socket) do
    result = Archive.campaign(socket.assigns.selected.id, socket.assigns.current_scope.user.id)

    socket
    |> result_message(
      result,
      "Serving evidence archived. Audit records and labels are retained.",
      "Stop the campaign and resolve pending claims before archiving."
    )
    |> reload_after_result(result)
  end

  defp authorized_handle_event("record_outcome", %{"outcome" => params}, socket) do
    params = Map.put(params, "campaign_id", socket.assigns.selected.id)
    result = CampaignReport.record_outcome(params, socket.assigns.current_scope.user.id)

    socket
    |> result_message(
      result,
      "Independent outcome recorded.",
      "Use a request in this campaign with the configured task identity and an evidence reference."
    )
    |> reload_after_result(result)
  end

  defp authorized_handle_event("create_dataset", %{"dataset" => params}, socket) do
    ids = String.split(params["judgment_ids"] || "", ~r/[\s,]+/, trim: true)
    result = Qualification.create(params["name"], ids, socket.assigns.current_scope.user.id)

    socket
    |> result_message(
      result,
      "Dataset frozen. Session partitions cannot be edited.",
      "Supply 1–500 judgment IDs from one profile and question revision."
    )
    |> reload_after_result(result)
  end

  defp authorized_handle_event("inspect_dataset", %{"id" => id}, socket) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         dataset when not is_nil(dataset) <- Enum.find(socket.assigns.datasets, &(&1.id == id)) do
      {:noreply, assign(socket, selected_dataset: dataset, calibration: Qualification.report(id))}
    else
      _ -> {:noreply, socket}
    end
  end

  defp authorized_handle_event("record_label", %{"label" => params}, socket) do
    params = Map.put(params, "dataset_id", socket.assigns.selected_dataset.id)
    result = Qualification.label(params, socket.assigns.current_scope.user.id)

    socket =
      result_message(
        socket,
        result,
        "Label recorded. Existing labels are immutable.",
        "Check the judgment, question, binary outcome, rubric and independent evidence."
      )

    after_result(socket, result, fn current ->
      {:noreply,
       current
       |> assign(calibration: Qualification.report(current.assigns.selected_dataset.id))
       |> load()}
    end)
  end

  defp authorized_handle_event("freeze_recent", _, socket) do
    campaign = socket.assigns.selected
    rows = Report.run(intent: campaign.intent, limit: 500).rows

    ids =
      for row <- rows,
          row.profile_revision == campaign.config["profile_revision"] and
            row.verdict not in ~w(pending excluded error),
          do: row.id

    result =
      Qualification.create(
        "#{campaign.intent} #{Date.utc_today()}",
        ids,
        socket.assigns.current_scope.user.id
      )

    socket
    |> result_message(
      result,
      "Recent judged requests frozen into a dataset.",
      "No completed judgments are available for this campaign revision."
    )
    |> reload_after_result(result)
  end

  defp reload_after_command(socket),
    do: ComponentAccess.after_command(socket, fn current -> {:noreply, load(current)} end)

  defp reload_after_result(socket, result),
    do: after_result(socket, result, fn current -> {:noreply, load(current)} end)

  defp after_result(socket, {:ok, _}, callback),
    do: ComponentAccess.after_command(socket, callback)

  defp after_result(socket, _error, callback),
    do: ComponentAccess.after_validation(socket, callback)

  defp result_message(socket, {:ok, _}, success, _),
    do: assign(socket, message: success, error: nil)

  defp result_message(socket, _, _, error), do: assign(socket, error: error, message: nil)

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="mb-6 rounded-box border border-base-300 bg-base-100 p-4">
      <div class="flex items-start justify-between gap-3">
        <div>
          <h2 class="font-semibold">
            <.routing_term term={:routing_experiment} label="Routing Experiments" />
          </h2>
          <p class="mt-1 text-sm text-base-content/65">
            <.routing_term term={:system_one} /> against current routing: shadow, canary, promote.
            <.link
              id="system-one-campaign-docs"
              href={Ixway.Docs.url("judges-and-experiments#experiments")}
              target="_blank"
              class="link"
            >How experiments work</.link>
          </p>
        </div>
        <button class="btn btn-sm btn-ghost" phx-click="refresh_campaigns" phx-target={@myself}>Refresh</button>
      </div>
      <p :if={@error} role="alert" class="mt-3 text-sm text-error">{@error}</p>
      <p :if={@message} role="status" class="mt-3 text-sm text-success">{@message}</p>
      <details class="mt-4 rounded-box border border-base-300 p-3" id="system-one-campaign-editor">
        <summary class="cursor-pointer font-medium">Start a shadow comparison</summary>
        <.form
          for={@form}
          id="system-one-campaign-form"
          phx-submit="create_campaign"
          phx-target={@myself}
          class="mt-3 grid gap-3 sm:grid-cols-2"
        >
          <Controls.field_picker
            field={@form[:intent]}
            options={@intents}
            prompt="Choose incumbent profile"
            label="Existing routing profile"
          />
          <Controls.field_picker
            field={@form[:profile]}
            options={@judges}
            prompt="Choose judge"
            label="System One judge"
          />
          <div class="ix-field">
            <span id={"#{@form[:purpose].id}-label"} class="label">Judgments</span>
            <Controls.segmented
              id={@form[:purpose].id}
              aria-labelledby={"#{@form[:purpose].id}-label"}
              name={@form[:purpose].name}
              value={@form[:purpose].value}
              options={[{"Task and answer", "combined"}, {"Task", "task"}, {"Answer", "answer"}]}
            />
          </div>
          <div class="ix-field">
            <label for={@form[:fraction].id} class="label">Treatment fraction after qualification</label>
            <Controls.number
              id={@form[:fraction].id}
              name={@form[:fraction].name}
              value={@form[:fraction].value}
              control={%{min: 0.01, max: 0.5, step: 0.01}}
            />
          </div>
          <div class="ix-field">
            <span id={"#{@form[:efficient].id}-label"} class="label">Starts on</span>
            <Controls.segmented
              id={@form[:efficient].id}
              aria-labelledby={"#{@form[:efficient].id}-label"}
              name={@form[:efficient].name}
              value={@form[:efficient].value}
              options={[{"Light", "light"}, {"Standard", "standard"}, {"Frontier", "frontier"}]}
            />
          </div>
          <div class="ix-field">
            <span id={"#{@form[:capable].id}-label"} class="label">Escalates to</span>
            <Controls.segmented
              id={@form[:capable].id}
              aria-labelledby={"#{@form[:capable].id}-label"}
              name={@form[:capable].name}
              value={@form[:capable].value}
              options={[{"Light", "light"}, {"Standard", "standard"}, {"Frontier", "frontier"}]}
            />
          </div>
          <div class="ix-field">
            <span id={"#{@form[:unit_kind].id}-label"} class="label">Outcome unit</span>
            <Controls.segmented
              id={@form[:unit_kind].id}
              aria-labelledby={"#{@form[:unit_kind].id}-label"}
              name={@form[:unit_kind].name}
              value={@form[:unit_kind].value}
              options={[
                {"Asserted session", "session"},
                {"Explicit task header", "task"},
                {"Execution trace", "trace"}
              ]}
            />
          </div>
          <.input field={@form[:rubric]} label="Outcome rubric and version" />
          <details class="sm:col-span-2 rounded-box border border-base-300 p-3">
            <summary class="cursor-pointer text-sm">Qualification and rollout limits</summary>
            <div class="mt-3 grid gap-3 sm:grid-cols-2">
              <.input field={@form[:min_labels]} type="number" label="Held-out labels per question" />
              <.input field={@form[:max_brier]} type="number" step="0.01" label="Maximum Brier score" />
              <.input field={@form[:min_units]} type="number" label="Minimum sessions per arm" />
              <.input
                field={@form[:min_outcome_coverage]}
                type="number"
                step="0.01"
                label="Minimum outcome coverage"
              />
              <.input
                field={@form[:max_quality_loss]}
                type="number"
                step="0.01"
                label="Maximum quality loss"
              />
              <.input
                field={@form[:min_cost_improvement]}
                type="number"
                step="0.01"
                label="Minimum cost improvement"
              />
              <.input field={@form[:max_p95_ms]} type="number" label="Maximum request p95 (ms)" />
              <.input
                field={@form[:max_error_rate]}
                type="number"
                step="0.01"
                label="Maximum error rate"
              />
              <.input field={@form[:window_hours]} type="number" label="Report window (hours)" />
              <.input field={@form[:outcome_name]} label="Execution outcome name" />
            </div>
          </details>
          <p class="sm:col-span-2 text-xs text-base-content/65">
            Starting authorizes paid background evaluations. The incumbent keeps routing; its
            settings are frozen.
          </p>
          <div><.button variant="primary">Start paid shadow evaluation</.button></div>
        </.form>
      </details>
      <p :if={@campaigns == []} class="mt-4 text-sm text-base-content/65">
        No campaigns yet. No comparison calls until you start one.
      </p>
      <div id="system-one-campaigns" class="mt-4 grid gap-2">
        <button
          :for={c <- @campaigns}
          class="flex items-center justify-between rounded-box border border-base-300 p-3 text-left hover:bg-base-200"
          phx-click="inspect_campaign"
          phx-value-id={c.id}
          phx-target={@myself}
        >
          <span class="text-sm font-medium">{c.intent}</span><span class="badge badge-outline">
            {RoutingGlossary.phase_label(c.phase)}
          </span>
        </button>
      </div>
      <div
        :if={@selected}
        id="system-one-campaign-report"
        class="mt-5 space-y-4 border-t border-base-300 pt-4"
      >
        <div class="flex flex-wrap items-center gap-2">
          <h3 class="mr-auto font-semibold">
            {@selected.intent} · {RoutingGlossary.phase_label(@selected.phase)}
          </h3>
          <button
            :if={@selected.phase == "shadow"}
            class="btn btn-sm"
            phx-click="transition_campaign"
            phx-value-phase="canary"
            phx-target={@myself}
          >Start qualified canary</button>
          <button
            :if={@selected.phase == "canary"}
            class="btn btn-sm"
            phx-click="transition_campaign"
            phx-value-phase="active"
            phx-target={@myself}
          >Promote reviewed allocation</button>
          <button
            :if={@selected.phase != "stopped"}
            class="btn btn-sm btn-error btn-outline"
            phx-click="transition_campaign"
            phx-value-phase="stopped"
            phx-target={@myself}
          >Stop and use incumbent</button>
          <p
            :if={@selected.phase == "canary"}
            id="system-one-promotion-note"
            class="w-full text-xs text-muted"
          >
            Promotion changes the experiment's phase only. The incumbent profile is not rewritten.
          </p>
        </div>
        <button
          :if={@selected.phase == "stopped"}
          class="btn btn-sm btn-ghost"
          phx-click="archive_campaign"
          phx-target={@myself}
        >Archive serving evidence</button>
        <p :if={!@current} class="text-sm text-warning">
          Configuration changed. The observer stands aside; create a new campaign.
        </p>
        <p :if={@selected.stop_reason} class="text-sm">
          Stopped: {RoutingGlossary.stop_reason_label(@selected.stop_reason)}.
        </p>
        <.fact_list id="system-one-window-facts">
          <:item label="Window">{@selected.config["window_hours"]} hours</:item>
          <:item label="Requests">{@report.requests}</:item>
          <:item label="Outcome unit">{Terms.humanize(@selected.config["unit_kind"])}</:item>
          <:item label="Pending reservations">{@health.pending}</:item>
          <:item label="Recent judge errors">{@health.recent_errors}</:item>
        </.fact_list>
        <p :if={@report.unobserved_requests > 0} role="alert" class="text-warning">
          {@report.unobserved_requests} settled requests have no observer record. Promotion is blocked.
        </p>
        <p :if={@report.truncated} role="alert" class="text-warning">
          Window exceeds {@report.limit} requests. Promotion is blocked; narrow the window in a new campaign.
        </p>
        <div id="system-one-coverage">
          <Charts.bar
            id="system-one-funnel"
            label="Requests at each stage"
            unit={:count}
            ordered
            renderer={:native}
            rows={funnel_rows(@report.funnel)}
          />
        </div>
        <div class="overflow-x-auto">
          <%!-- drill: none — cohort aggregates span requests; individual request evidence is linked below --%>
          <table class="table table-sm" id="system-one-arm-table">
            <thead>
              <tr>
                <th>Arm</th><th>Sessions</th><th>Outcome coverage</th><th>Success</th><th>
                  Known upstream
                </th><th>Known judge</th><th>Cost / success</th><th>Request p95</th><th>
                  Time to success p95
                </th>
              </tr>
            </thead>
            <tbody>
              <tr :for={arm <- ~w(shadow control treatment)}>
                <td>
                  <.routing_term
                    :if={arm in ~w(control treatment)}
                    term={arm_term(arm)}
                    label={RoutingGlossary.arm_label(arm)}
                  />
                  <span :if={arm == "shadow"}>{RoutingGlossary.arm_label(arm)}</span>
                </td><td>{@report.arms[arm].sessions}</td><td>
                  {coverage_percent(@report.arms[arm].outcome_coverage)}
                </td><td>{coverage_percent(@report.arms[arm].success_rate)}</td>
                <td>{dollars(@report.arms[arm].known_upstream_usd)}</td><td>
                  {dollars(@report.arms[arm].known_judge_usd)}
                </td><td>{dollars(@report.arms[arm].cost_per_success)}</td><td>
                  {stage_duration(@report.arms[arm].duration_ms.p95)}
                </td><td>{stage_duration(@report.arms[arm].time_to_success_ms.p95)}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p class="text-xs text-base-content/65">
          {@report.interpretation} Promotion keeps the allocation and holdout.
        </p>
        <details class="rounded-box border border-base-300 p-3" open>
          <summary class="cursor-pointer font-medium">Qualification and promotion</summary>
          <p class="mt-2 text-sm">
            Held-out calibration: {if @qualification.qualified,
              do: "passes",
              else: "insufficient or failing evidence"}
          </p>
          <p class="mt-2 text-xs text-base-content/65">
            Qualification needs {@selected.config["min_labels"]} held-out sessions per question at Brier {@selected.config[
              "max_brier"
            ]} or below.
            <.link
              href={Ixway.Docs.url("judges-and-experiments#experiments")}
              target="_blank"
              class="link"
            >
              Qualification
            </.link>
          </p>
          <%!-- drill: none — qualification aggregates span datasets; frozen judgment rows are inspectable below --%>
          <div class="mt-2">
            <.live_component
              module={IxwayWeb.DataTable}
              id="system-one-qualification-table"
              rows={qualification_rows(@qualification)}
              row_id={& &1.question}
            >
              <:col :let={row} label="Required question" sort={:question}>
                <span title={row.question}>{row.question}</span>
              </:col>
              <:col :let={row} label="Held-out sessions" sort={:sessions} align="right">
                {row.sessions}
              </:col>
              <:col :let={row} label="Session Brier" sort={:session_brier} align="right">
                {number(row.session_brier)}
              </:col>
            </.live_component>
          </div>
          <ul class="mt-2 grid gap-1 text-sm sm:grid-cols-2">
            <li :for={{check, pass} <- Enum.sort(@report.promotion.checks)}>
              {if pass, do: "✓", else: "○"} {String.replace(check, "_", " ")}
            </li>
          </ul>
          <p class="mt-2 text-xs text-base-content/65">{@report.promotion.method}</p>
          <button class="btn btn-sm btn-ghost mt-2" phx-click="freeze_recent" phx-target={@myself}>Freeze recent judgments for labeling</button>
        </details>
        <details class="rounded-box border border-base-300 p-3">
          <summary class="cursor-pointer font-medium">Pipeline latency and exclusions</summary>
          <p class="my-2 text-xs text-base-content/65">
            Every stage is a duration; a stage with no samples shows —.
          </p>
          <%!-- drill: none — timing distributions span requests and jobs; individual evidence is linked below --%>
          <.live_component
            module={IxwayWeb.DataTable}
            id="system-one-timing-table"
            rows={timing_rows(@report.timing)}
            row_id={& &1.stage}
            sort={{:stage, :asc}}
          >
            <:col :let={row} label="Stage" sort={:stage}>{String.replace(row.stage, "_", " ")}</:col>
            <:col :let={row} label="Samples" sort={:count} align="right">
              {IxwayWeb.Metric.delimit(row.count)}
            </:col>
            <:col :let={row} label="p50" sort={:p50} align="right">{stage_duration(row.p50)}</:col>
            <:col :let={row} label="p95" sort={:p95} align="right">{stage_duration(row.p95)}</:col>
            <:col :let={row} label="p99" sort={:p99} align="right">{stage_duration(row.p99)}</:col>
          </.live_component>
          <pre class="mt-3 overflow-x-auto text-xs">{Jason.encode!(Map.take(@report.funnel, [:exclusions, :fallbacks]), pretty: true)}</pre>
        </details>
        <details class="rounded-box border border-base-300 p-3">
          <summary class="cursor-pointer font-medium">Record an independent outcome</summary>
          <.form
            for={to_form(%{}, as: :outcome)}
            id="system-one-outcome-form"
            phx-submit="record_outcome"
            phx-target={@myself}
            class="mt-3 grid gap-3 sm:grid-cols-2"
          >
            <.input
              name="outcome[request_id]"
              value=""
              label="Terminal request ID in this campaign"
              required
            />
            <div class="ix-field">
              <span id="outcome-outcome-label" class="label">Verified outcome</span>
              <Controls.segmented
                id="outcome-outcome"
                aria-labelledby="outcome-outcome-label"
                name="outcome[outcome]"
                value="success"
                options={[{"Success", "success"}, {"Failure", "failure"}, {"Partial", "partial"}]}
              />
            </div>
            <div class="ix-field">
              <span id="outcome-source-label" class="label">Independent source</span>
              <Controls.segmented
                id="outcome-source"
                aria-labelledby="outcome-source-label"
                name="outcome[source]"
                value="human"
                options={[{"Human", "human"}, {"Deterministic", "deterministic"}]}
              />
            </div>
            <.input name="outcome[evidence_ref]" value="" label="Evidence reference" required />
            <p class="text-xs sm:col-span-2">
              Rubric: {@selected.config["rubric"]}. Record the whole outcome unit. Conflicting
              annotations block promotion.
            </p>
            <div><.button>Record outcome</.button></div>
          </.form>
        </details>
        <details class="rounded-box border border-base-300 p-3">
          <summary class="cursor-pointer font-medium">Recent decisions and audit history</summary>
          <div :for={row <- @report.recent} class="border-b border-base-300 py-2 text-xs">
            <.link navigate={IxwayWeb.Drill.to({:request, row.request_id}, %{via: @via})} class="link">{row.request_id}</.link>
            · {RoutingGlossary.arm_label(row.arm)} · {row.actual.model}
            <details>
              <summary class="cursor-pointer">Recommendation, overrides and evidence IDs</summary><pre class="overflow-x-auto">{Jason.encode!(row, pretty: true)}</pre>
            </details>
          </div>
          <p :for={event <- @events} class="mt-2 text-xs">
            {event.inserted_at} · {event.action} · {event.actor_id || "automatic guardrail"}
          </p>
        </details>
      </div>
      <details id="system-one-datasets" class="mt-4 border-t border-base-300 pt-4">
        <summary class="cursor-pointer font-medium">Datasets and independent calibration</summary>
        <p class="my-2 text-xs text-base-content/65">
          Fixed 60 / 20 / 20 partitions by owner and session. Only independent held-out labels
          qualify a canary.
        </p>
        <.form
          for={to_form(%{}, as: :dataset)}
          id="system-one-dataset-form"
          phx-submit="create_dataset"
          phx-target={@myself}
          class="grid gap-3 sm:grid-cols-2"
        >
          <.input name="dataset[name]" value="" label="Dataset name" required />
          <.input
            name="dataset[judgment_ids]"
            value=""
            type="textarea"
            label="Judgment IDs, separated by spaces or commas"
            required
          />
          <div><.button>Freeze dataset</.button></div>
        </.form>
        <button
          :for={dataset <- @datasets}
          class="btn btn-sm btn-ghost mt-2"
          phx-click="inspect_dataset"
          phx-value-id={dataset.id}
          phx-target={@myself}
        >{dataset.name}</button>
        <div :if={@selected_dataset} class="mt-3 space-y-3">
          <.form
            for={to_form(%{}, as: :label)}
            id="system-one-label-form"
            phx-submit="record_label"
            phx-target={@myself}
            class="grid gap-3 sm:grid-cols-2"
          >
            <Controls.field_picker
              id="label-judgment-id"
              name="label[judgment_id]"
              value=""
              options={
                Enum.map(@selected_dataset.manifest, fn {id, e} -> {"#{id} (#{e["split"]})", id} end)
              }
              prompt="Choose a judgment"
              label="Judgment"
            />
            <.input name="label[question]" value="adequacy.escalate" label="Question ID" required />
            <div class="ix-field">
              <span id="label-value-label" class="label">Truth of this question</span>
              <Controls.segmented
                id="label-value"
                aria-labelledby="label-value-label"
                name="label[value]"
                value="0"
                options={[{"False / failure (0)", "0"}, {"True / success (1)", "1"}]}
              />
            </div>
            <div class="ix-field">
              <span id="label-source-label" class="label">Independent source</span>
              <Controls.segmented
                id="label-source"
                aria-labelledby="label-source-label"
                name="label[source]"
                value="human"
                options={[{"Human", "human"}, {"Deterministic", "deterministic"}]}
              />
            </div>
            <.input
              name="label[rubric]"
              value="routing-judgment@1"
              label="Label rubric and version"
              required
            />
            <.input name="label[evidence_ref]" value="" label="Verifier or review reference" required />
            <div><.button>Record immutable label</.button></div>
          </.form>
          <pre class="max-h-96 overflow-auto rounded-box bg-base-200 p-3 text-xs">{Jason.encode!(@calibration, pretty: true)}</pre>
        </div>
      </details>
    </section>
    """
  end

  @funnel_stages [
    {"All", :all},
    {"Eligible", :eligible},
    {"Evaluated", :evaluated},
    {"Evidence available", :evidence_available},
    {"Applied", :applied},
    {"Served changed", :served_changed}
  ]

  # The six stages in funnel order, each with its request count.
  defp funnel_rows(funnel),
    do: for({label, key} <- @funnel_stages, do: %{label: label, value: funnel[key]})

  defp stage_duration(ms), do: IxwayWeb.DurationText.format(ms)

  # One row per required question, from its held-out ("test") group; a
  # question with no group yet has no sessions and no Brier.
  defp qualification_rows(qualification) do
    Enum.map(qualification.required_questions, fn question ->
      group =
        Enum.find(qualification.groups, &(&1.question == question and &1.split == "test"))

      %{
        question: question,
        sessions: if(group, do: group.sessions, else: 0),
        session_brier: group && group.session_brier
      }
    end)
  end

  defp timing_rows(timing) do
    Enum.map(timing, fn {stage, stats} ->
      %{
        stage: stage,
        count: stats.count,
        p50: stage_ms(stage, stats.p50),
        p95: stage_ms(stage, stats.p95),
        p99: stage_ms(stage, stats.p99)
      }
    end)
  end

  # Stages named `*_us` are recorded in microseconds; every stage is shown as
  # a duration in milliseconds.
  defp stage_ms(_stage, nil), do: nil

  defp stage_ms(stage, value) do
    if String.ends_with?(stage, "_us"), do: value / 1_000, else: value
  end

  defp number(nil), do: "—"
  defp number(n), do: :erlang.float_to_binary(n * 1.0, decimals: 2)
  defp dollars(n), do: IxwayWeb.Metric.money(n)
  defp coverage_percent(n), do: percent(n)

  defp arm_term("control"), do: :control_arm
  defp arm_term("treatment"), do: :treatment_arm
  @impl true
  def handle_event(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_event(name, params, socket)
    end)
  end
end
