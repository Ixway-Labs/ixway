defmodule IxwayWeb.QueueComponents do
  @moduledoc "QueueBoard's metadata cards, collection inspector and submission workflow."
  use IxwayWeb, :html
  alias Ixway.Access
  alias IxwayWeb.{AccessPolicy, Drill, DurationText, TimeText}

  # Attention is first in reading order, including on a narrow screen.
  @lanes [
    attention: "Needs attention",
    running: "Running",
    ready: "Ready",
    collecting: "Collecting",
    scheduled: "Scheduled",
    paused: "Paused"
  ]

  @doc "Lists queue lanes in reading order, beginning with work that needs attention."
  @spec lanes() :: keyword(String.t())
  def lanes, do: @lanes

  attr :filters, :map, default: %{}
  attr :snapshot, :map, required: true
  attr :shown, :map, required: true
  attr :via, :atom, required: true
  attr :selected, :string, default: nil
  attr :group, :string, default: nil

  @spec board(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def board(assigns) do
    assigns = assign(assigns, lanes: @lanes)

    ~H"""
    <div id="queue-board" class="grid items-start gap-4 md:grid-cols-2 xl:grid-cols-3">
      <section
        :for={{lane, title} <- @lanes}
        id={"queue-#{lane}"}
        class="rounded-box border border-base-300 bg-base-100 min-w-0"
        aria-label={title}
      >
        <div class="flex items-center justify-between gap-2 border-b border-base-300 px-4 py-3">
          <h2 class="font-semibold">{title}</h2>
          <span class="font-mono text-sm tabular-nums">{delimit(
            Enum.sum(Enum.map(@snapshot.lanes[lane], & &1.count))
          )}</span>
        </div>
        <ol class="space-y-2 p-3 md:max-h-[28rem] md:overflow-y-auto">
          <li
            :for={card <- Enum.take(@snapshot.lanes[lane], Map.get(@shown, Atom.to_string(lane), 12))}
            id={"queue-card-#{lane}-#{card.id}"}
          >
            <.link
              patch={card_path(card, @via, @filters)}
              phx-click={JS.focus(to: "#queue-submission")}
              class={[
                "block rounded-box border border-base-300 p-3 hover:bg-base-200 focus-visible:outline-2 focus-visible:outline-offset-2",
                (@selected in card.batch_ids or (@group && card.id == "collection-" <> @group)) &&
                  "border-primary bg-base-200"
              ]}
            >
              <div class="flex items-start justify-between gap-2">
                <div class="font-semibold text-sm break-all">{card_title(card)}</div>
                <.status_badge status={card.first.state} kind={:job} />
              </div>
              <div
                :if={card.count == 1 && card.first.name && card.first.name != card.first.custom_id}
                class="mt-1 font-mono text-xs break-all"
              >
                {card.first.custom_id}
              </div>
              <div :if={card.turn} class="mt-1 font-mono text-xs tabular-nums">
                Projected dispatch turn {card.turn}
              </div>
              <div class="mt-1 break-all text-xs text-muted">
                {card.first.application_name || card.first.key_name || card.first.key_id} · {card.first.model}
              </div>
              <div class="mt-2 text-xs">
                {group_label(card)} · {age(card.first.inserted_at, @snapshot.at)} since submission
              </div>
              <div :if={lane == :collecting} class="mt-2 text-xs">
                <span :if={@filters["q"] in [nil, ""] and !@snapshot.clipped}>{delimit(card.count)} / {delimit(
                  card.first.queue_policy["min_items"]
                )} target</span>
                <span :if={@filters["q"] not in [nil, ""] or @snapshot.clipped}>{delimit(card.count)} matching requests · target {delimit(
                  card.first.queue_policy["min_items"]
                )}</span>
                · releases by {TimeText.display(
                  card.deadline,
                  :clock
                )}
                <span
                  :if={DateTime.compare(card.deadline, @snapshot.at) != :gt}
                  class="block mt-1 text-warning"
                >Release due · awaiting worker</span>
              </div>
              <div
                :if={lane != :collecting}
                class={["mt-2 text-xs", lane == :attention && "text-warning"]}
              >
                {wait_reason(card.first, @snapshot.at)}
              </div>
              <div :if={lane == :scheduled} class="mt-1 text-xs">
                Planned eligibility {TimeText.display(card.first.wake_at, :clock)}
              </div>
            </.link>
          </li>
          <li :if={@snapshot.lanes[lane] == []} class="p-2 text-sm text-muted">—</li>
        </ol>
        <button
          :if={length(@snapshot.lanes[lane]) > Map.get(@shown, Atom.to_string(lane), 12)}
          phx-click="more"
          phx-value-lane={lane}
          class="btn btn-ghost btn-sm m-3"
        >Show more {title}</button>
      </section>
    </div>
    """
  end

  attr :filters, :map, default: %{}
  attr :snapshot, :map, required: true
  attr :via, :atom, required: true
  attr :audience, :atom, required: true
  attr :scope, :any, required: true
  attr :return_to, :string, required: true
  attr :stale, :boolean, required: true

  @spec inspector(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def inspector(assigns) do
    selection = assigns.snapshot.selection
    rows = if selection, do: selection.rows, else: []

    assigns =
      assign(assigns,
        selection: selection,
        rows: rows,
        first: List.first(rows),
        submissions: Enum.uniq_by(rows, & &1.batch_id),
        pending: Enum.count(rows, &(&1.state == "pending")),
        running: Enum.count(rows, &(&1.state == "running"))
      )

    ~H"""
    <.panel
      id="queue-submission"
      title={if @selection && @selection.kind == :group, do: "Collection group", else: "Submission"}
      subtitle={if @selection, do: String.slice(@selection.id, 0, 16), else: "—"}
      tabindex="-1"
      phx-mounted={JS.focus(to: "#queue-submission")}
    >
      <:info label="About submission controls">
        Pause affects pending requests in one submission; active calls continue.
        Release hold removes collection and planned-window holds; current prices, routing, budgets and capacity still apply.
        Cancellation after dispatch is best effort and can still incur charges.
      </:info>
      <div :if={@first && @selection.kind == :group} id="queue-group-inspector" class="p-4 space-y-3">
        <p class="text-sm">
          {delimit(length(@rows))} requests across {delimit(length(@submissions))} submissions · target {delimit(
            @first.queue_policy["min_items"]
          )}
        </p>
        <p class="text-sm text-muted">
          Separate gateway calls · choose a submission to manage its requests.
        </p>
        <.live_component
          module={IxwayWeb.DataTable}
          id="queue-group-members"
          rows={@submissions}
          row_id={& &1.batch_id}
          row_drill={&Drill.to({:batch, &1.batch_id, @filters}, %{via: @via})}
          row_patch={true}
          row_focus="#queue-submission"
          sort={{:inserted_at, :asc}}
        >
          <:col :let={row} label="Submission" sort={&title/1} field={:name}>{title(row)}</:col>
          <:col :let={row} label="Submission ID" sort={:batch_id}>
            <span class="font-mono text-xs">{row.batch_id}</span>
          </:col>
          <:col
            :let={row}
            label="Requests"
            sort={fn row -> Enum.count(@rows, &(&1.batch_id == row.batch_id)) end}
            field={:requests}
          >
            {delimit(Enum.count(@rows, &(&1.batch_id == row.batch_id)))}
          </:col>
          <:col :let={row} label="Collection deadline" sort={:collect_until}>
            {TimeText.display(row.collect_until, :clock)}
          </:col>
        </.live_component>
      </div>
      <div :if={@first && @selection.kind == :batch} id="queue-inspector" class="p-4 space-y-4">
        <div>
          <h3 class="font-semibold break-all">{title(@first)}</h3>
          <p class="mt-1 text-sm text-muted">
            {@first.project_name} · {@first.application_name || @first.key_name}
          </p>
          <p id="queue-action-scope" class="mt-2 text-sm">
            This submission · {delimit(length(@rows))} {if length(@rows) == 1,
              do: "request",
              else: "requests"} · {delimit(@pending)} pending · {delimit(@running)} running
          </p>
        </div>
        <p :if={@first.project_status != "active"} class="text-sm text-warning">
          Project disabled · new inference requires current project authorization.
        </p>
        <p :if={@first.cancelled_at} id="queue-cancellation" class="text-sm text-warning">
          {if @first.execution["mode"] == "native" and @running > 0,
            do: "Cancellation requested · provider reconciliation continues.",
            else: "Cancellation requested · dispatched work may still execute and bill."}
        </p>
        <p :if={@stale} class="text-sm text-warning">
          Refresh or resume the view before managing this submission.
        </p>
        <div class="flex flex-wrap gap-2">
          <button
            :if={!@first.paused_at}
            id="queue-pause-batch"
            phx-click={JS.push("pause_batch") |> JS.focus(to: "#queue-submission")}
            phx-value-id={@first.batch_id}
            disabled={disabled?(assigns) or not pending_eligible?(@first, @pending, @snapshot.at)}
            class="btn btn-sm"
          >Pause pending ({@pending})</button>
          <button
            :if={@first.paused_at}
            id="queue-resume-batch"
            phx-click={JS.push("resume_batch") |> JS.focus(to: "#queue-submission")}
            phx-value-id={@first.batch_id}
            disabled={disabled?(assigns) or not pending_eligible?(@first, @pending, @snapshot.at)}
            class="btn btn-sm"
          >Resume pending ({@pending})</button>
          <button
            id="queue-run-now"
            phx-click={JS.push("run_now") |> JS.focus(to: "#queue-submission")}
            phx-value-id={@first.batch_id}
            data-confirm={"Release collection and planned-window holds for #{@pending} pending requests in this submission? Current prices, routing, budgets and capacity still apply."}
            disabled={disabled?(assigns) or not pending_eligible?(@first, @pending, @snapshot.at)}
            class="btn btn-sm"
          >Release hold ({@pending})</button>
          <button
            id="queue-cancel-batch"
            phx-click={JS.push("cancel_batch") |> JS.focus(to: "#queue-submission")}
            phx-value-id={@first.batch_id}
            data-confirm={"Cancel this submission's #{@pending} pending and #{@running} running requests? Dispatched work may still bill."}
            disabled={
              disabled?(assigns) or @pending + @running == 0 or not is_nil(@first.cancelled_at)
            }
            class="btn btn-sm btn-outline btn-error"
          >Cancel submission</button>
        </div>
        <p
          :if={@snapshot.control == :permission}
          id="queue-permission-required"
          class="text-sm text-muted"
        >
          {permission_message(@audience)}
        </p>
        <p
          :if={@snapshot.control == :authentication}
          id="queue-operator-required"
          class="text-sm text-muted"
        >
          Recent authentication is required for workflow changes.
          <.link navigate={AccessPolicy.authentication_path(@scope, @return_to)} class="link">Authenticate →</.link>
        </p>
        <p :if={@snapshot.control == :read_only} id="queue-read-only" class="text-sm text-muted">
          This instance is serving a read-only view.
        </p>
        <dl class="grid gap-3 text-sm sm:grid-cols-2 lg:grid-cols-3">
          <div>
            <dt class="text-muted">Submitted</dt><dd>
              {TimeText.display(@first.inserted_at, :minute)} · {TimeText.ago(
                @first.inserted_at,
                @snapshot.at
              )}
            </dd>
          </div>
          <div>
            <dt class="text-muted">Collection releases by</dt><dd>
              {TimeText.display(@first.collect_until, :minute)}
            </dd>
          </div>
          <div>
            <dt class="text-muted">Attempt expiry</dt><dd>
              {TimeText.display(@first.expires_at, :minute)}
            </dd>
          </div>
          <div>
            <dt class="text-muted">Collection released</dt><dd>
              {TimeText.display(@first.released_at, :minute)}
            </dd>
          </div>
          <div>
            <dt class="text-muted">Results retained until</dt><dd>
              {TimeText.display(DateTime.add(@first.inserted_at, 7, :day), :minute)}
            </dd>
          </div>
          <div>
            <dt class="text-muted">Destination</dt><dd>
              {@first.execution["backend"] || "Chosen at dispatch"}
            </dd>
          </div>
        </dl>
        <%!-- drill: none — metadata for the selected submission; results require custody and content disclosure --%>
        <.live_component
          module={IxwayWeb.DataTable}
          id="queue-members"
          rows={@rows}
          row_id={& &1.id}
          sort={{:position, :asc}}
          row_height={84}
        >
          <:col :let={row} label="Request" sort={:custom_id}>
            <span class="font-mono text-xs break-all">{row.custom_id}</span>
          </:col>
          <:col :let={row} label="State and next step" sort={:state} width={300}>
            <.status_badge status={row.state} kind={:job} />
            <span :if={row.lane != :finished} class="block">{state_word(row)}</span><span
              class="block truncate text-xs text-muted"
              title={wait_reason(row, @snapshot.at)}
            >{wait_reason(row, @snapshot.at)}</span>
          </:col>
          <:col :let={row} label="Planned eligibility" sort={:scheduled_at}>
            {TimeText.display(row.wake_at || row.scheduled_at, :minute)}
          </:col>
          <:col
            :let={row}
            label="Projected cost"
            sort={&get_in(&1, [:schedule, "estimated_cost_usd"])}
            field={:cost}
          >
            <.money estimated amount={get_in(row, [:schedule, "estimated_cost_usd"])} />
            <span
              :if={get_in(row, [:schedule, "estimated_cost_usd"])}
              class="block text-xs text-muted"
            >Scheduling estimate</span>
          </:col>
          <:col :let={row} label="Result" sort={:result_available}>
            <.link
              :if={row.result_available && @snapshot.result_readable}
              href={~p"/me/jobs/#{row.batch_id}/results/#{row.custom_id}"}
              class="link"
            >View result →</.link>
            <span :if={row.result_available && !@snapshot.result_readable} class="text-xs text-muted">Retained · submitting key API</span>
            <span :if={!row.result_available}>—</span>
          </:col>
        </.live_component>
        <details class="text-sm rounded-box border border-base-300 p-3">
          <summary class="cursor-pointer">Scheduling and retention details</summary>
          <p class="mt-2 text-muted">
            Attempt expiry bounds dispatch, not completion. Scheduling estimates use conservative candidate envelopes; unknown cost remains —.
          </p>
          <ul class="mt-2 space-y-2">
            <li :for={row <- @rows} class="text-xs break-all">
              <span class="font-mono">{row.custom_id}</span>
              · {get_in(row, [:schedule, "reason"]) || "Awaiting planning"} · candidates: {Enum.join(
                get_in(row, [:schedule, "backends"]) || [],
                ", "
              )
              |> blank()} · cost basis: {basis(row)}
            </li>
          </ul>
          <.link
            :if={Access.org_access_manager?(@scope)}
            navigate={~p"/configure/access?tab=audit"}
            class="link mt-3 inline-block"
          >Audit log →</.link>
        </details>
      </div>
      <p :if={!@first} id="queue-selection-gone" class="p-4 text-sm text-muted">
        This submission or collection is unavailable in your current scope.
      </p>
      <p :if={@selection && @selection.clipped} class="p-4 text-sm text-warning">
        Inspector membership is partial. Refine the view before acting.
      </p>
    </.panel>
    """
  end

  attr :filters, :map, default: %{}
  attr :snapshot, :map, required: true
  attr :via, :atom, required: true

  @spec recent(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def recent(assigns) do
    ~H"""
    <.panel id="queue-recent" title="Recent outcomes" subtitle="Latest 20 submissions · retained 7d">
      <:info label="About recent outcomes">
        Fully finished submissions, including failures and cancellations, within seven days of submission. Results retain their custody and disclosure boundary.
      </:info>
      <.live_component
        module={IxwayWeb.DataTable}
        id="queue-recent-table"
        rows={@snapshot.recent}
        row_id={& &1.id}
        row_drill={&Drill.to({:batch, &1.id, @filters}, %{via: @via})}
        row_patch={true}
        row_focus="#queue-submission"
        sort={{:finished_at, :desc}}
      >
        <:col :let={row} label="Job" sort={&title(&1.first)} field={:name}>{title(row.first)}</:col>
        <:col
          :let={row}
          label="Completed"
          sort={&Map.get(&1.counts, "completed", 0)}
          field={:completed}
        >
          {delimit(Map.get(row.counts, "completed", 0))}
        </:col>
        <:col :let={row} label="Failed / interrupted" sort={&failed/1} field={:failed}>
          {delimit(failed(row))}
        </:col>
        <:col
          :let={row}
          label="Cancelled"
          sort={&Map.get(&1.counts, "cancelled", 0)}
          field={:cancelled}
        >
          {delimit(Map.get(row.counts, "cancelled", 0))}
        </:col>
        <:col :let={row} label="Last change" sort={:finished_at}>
          {TimeText.display(row.finished_at, :short)}
        </:col>
      </.live_component>
      <p :if={@snapshot.recent == []} class="p-4 text-sm text-muted">
        No finished submissions in this scope.
      </p>
    </.panel>
    """
  end

  defp permission_message(:operations),
    do:
      "Your role can inspect this submission. Gateway operator authority is required for changes in this view."

  defp permission_message(:project),
    do:
      "Your role can inspect this submission. Project administrator authority is required for changes in this view."

  defp permission_message(_), do: "Current custody of this submission is required for changes."

  defp pending_eligible?(row, pending, now),
    do: pending > 0 and is_nil(row.cancelled_at) and DateTime.compare(row.expires_at, now) == :gt

  defp disabled?(assigns),
    do: assigns.snapshot.control != :ok or assigns.stale or assigns.selection.clipped

  defp failed(row),
    do:
      Enum.sum(
        for state <- ~w(failed interrupted expired unauthorized),
            do: Map.get(row.counts, state, 0)
      )

  defp card_path(%{lane: :collecting, first: first}, via, filters),
    do: Drill.to({:batch_collection, first.collection_key, filters}, %{via: via})

  defp card_path(card, via, filters),
    do: Drill.to({:batch, card.first.batch_id, filters}, %{via: via})

  defp card_title(%{lane: :collecting, batch_ids: ids}) when length(ids) > 1,
    do: "Collection · #{delimit(length(ids))} submissions"

  defp card_title(card), do: title(card.first)
  defp title(row), do: row.name || row.custom_id
  defp group_label(%{lane: :collecting, count: n}), do: "Collection · #{delimit(n)} requests"

  defp group_label(%{first: %{execution: %{"mode" => "native"}}, count: n}),
    do: "Provider-native group · #{delimit(n)} requests"

  defp group_label(%{count: n}),
    do: "#{delimit(n)} gateway #{if n == 1, do: "request", else: "requests"}"

  defp state_word(%{cancelled_at: at, state: state})
       when not is_nil(at) and state in ["pending", "running"], do: "Cancellation requested"

  defp state_word(row), do: @lanes[row.lane]
  defp blank(""), do: "—"
  defp blank(value), do: value

  defp basis(row) do
    rows = get_in(row, [:schedule, "price_rows"]) || []

    rows
    |> Enum.map(& &1["cost_basis"])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.map_join(", ", fn
      value when is_binary(value) -> value
      value -> Jason.encode!(value)
    end)
    |> blank()
  end

  @doc "Formats elapsed time since the supplied instant, with a dash for missing timestamps."
  @spec age(DateTime.t() | nil, DateTime.t()) :: String.t()
  def age(nil, _), do: "—"
  def age(at, now), do: DurationText.format(max(DateTime.diff(now, at, :millisecond), 0))

  @doc "Describes the current wait, pending cancellation or retained outcome for a queue entry."
  @spec wait_reason(map(), DateTime.t()) :: String.t()
  def wait_reason(%{cancelled_at: at, state: state}, _)
      when not is_nil(at) and state in ["pending", "running"],
      do: "Cancellation requested · reconciliation continues"

  def wait_reason(%{lane: :finished, error: error}, _) when is_binary(error),
    do: error_text(error)

  def wait_reason(%{lane: :finished}, _), do: "Retained outcome"
  def wait_reason(%{lane: :paused}, _), do: "Paused by a workflow action"

  def wait_reason(%{lane: :collecting}, _),
    do: "Waiting for compatible requests or collection deadline"

  def wait_reason(%{lane: :scheduled, schedule: %{"reason" => "future_window"}}, _),
    do: "Waiting for a planned price/capacity window"

  def wait_reason(%{lane: :scheduled}, _), do: "Waiting for worker eligibility"

  def wait_reason(%{lane: :ready}, _),
    do: "Eligible · awaiting worker, routing and capacity checks"

  def wait_reason(%{lane: :running, execution: %{"mode" => "native", "state" => state}}, _),
    do: "Provider #{state}"

  def wait_reason(%{lane: :running}, _), do: "Dispatched through the gateway"

  def wait_reason(row, now) do
    if DateTime.compare(row.expires_at, now) != :gt,
      do: "Attempt expired · awaiting cleanup",
      else: "Worker #{row.job_state || "unavailable"} · operator attention required"
  end

  defp error_text("worker_terminated"),
    do: "Worker stopped · outcome unknown; inspect before resubmitting"

  defp error_text("expired"), do: "Attempt expired before dispatch"
  defp error_text(error), do: "#{String.slice(error, 0, 160)} · inspect before resubmitting"
end
