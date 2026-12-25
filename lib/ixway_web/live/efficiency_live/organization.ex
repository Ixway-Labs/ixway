defmodule IxwayWeb.EfficiencyLive.Organization do
  @moduledoc """
  What the Findings page says about Ixway's own detection: whether a project is
  analyzed, who may change that, its recent scans, and the anonymized patterns
  organization-wide readers see (ADR-0304).
  """
  use IxwayWeb, :html

  import IxwayWeb.EfficiencyLive.Details

  alias Ixway.Efficiency.Rollup
  alias IxwayWeb.Terms

  @doc "Whether the reader may ask for a scan of the selected project now."
  @spec scannable?(coverage :: map() | nil) :: boolean()
  def scannable?(%{detection: :on}), do: true
  def scannable?(_coverage), do: false

  attr :coverage, :map, required: true, doc: "`Ixway.Efficiency.coverage/2` without its scans"
  attr :form, :map, required: true
  attr :scans, :any, required: true, doc: "the `:scans` stream"
  attr :scans_count, :integer, required: true

  @doc "One project's detection state, its switch and its latest scans."
  @spec project_detection(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def project_detection(assigns) do
    ~H"""
    <details
      id="efficiency-project-coverage"
      data-disclosure-key="efficiency-project-coverage"
      class="rounded-box border border-base-300 bg-base-100 p-5 space-y-4"
    >
      <summary class="cursor-pointer font-semibold">
        Project detection: {word(@coverage.detection)}
      </summary>
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div>
          <h2 class="font-semibold">Efficiency detection</h2>
          <p id="efficiency-schedule-status" class="mt-1 text-sm">
            {state_text(@coverage.detection)}
          </p>
        </div>
        <.form
          :if={@coverage.can_manage and switchable?(@coverage.detection)}
          for={@form}
          id="efficiency-schedule"
          phx-submit="schedule"
        >
          <.input field={@form[:enabled]} type="hidden" />
          <.input field={@form[:expected_revision]} type="hidden" />
          <button id="efficiency-schedule-toggle" class="btn btn-sm" phx-disable-with="Saving…">{if @coverage.detection ==
                                                                                                        :on,
                                                                                                      do:
                                                                                                        "Turn off for this project",
                                                                                                      else:
                                                                                                        "Turn on for this project"}</button>
        </.form>
      </div>
      <p
        :if={@coverage.configurable and not @coverage.can_manage}
        id="efficiency-schedule-signin"
        class="text-sm text-base-content/70"
      >
        Sign in again to change this or ask for a scan.
      </p>
      <p :if={@coverage.detection == :on} class="text-sm text-base-content/70">
        New requests are checked hourly, late ones nightly.
        <.info label="About scans">
          Scans start at :07 UTC each hour when there are new requests, and at 02:17 UTC when some were processed late. They run for the organization, not for the person who turned them on.
        </.info>
      </p>
      <dl :if={@coverage.schedule} class="grid gap-3 text-sm sm:grid-cols-2">
        <div>
          <dt class="text-base-content/60">Scanned through</dt>
          <dd>{stamp_at(@coverage.schedule.last_incremental_end)}</dd>
        </div>
        <div>
          <dt class="text-base-content/60">Last scan of late requests</dt>
          <dd>{stamp_at(@coverage.schedule.last_refresh_at)}</dd>
        </div>
      </dl>
      <p :if={@coverage.progress_visible} class="text-xs text-base-content/60">
        Latest 10 scans.
        <.info label="About scan completion">
          Use Refresh to update scan status. Completion means the selected retained window was traversed. It does not certify an absence of inefficiency or that unavailable history was inspected.
        </.info>
      </p>
      <p
        :if={not @coverage.progress_visible and switchable?(@coverage.detection)}
        id="efficiency-scans-withheld"
        class="text-xs text-base-content/60"
      >
        Scan history shows for readers who may see everyone's findings in this project.
      </p>
      <p
        :if={@coverage.progress_visible and @scans_count == 0}
        id="efficiency-scans-empty"
        class="text-sm text-base-content/60"
      >
        No scan history is available for this project.
      </p>
      <div id="efficiency-scans" phx-update="stream" class="space-y-3">
        <article
          :for={{dom_id, scan} <- @scans}
          id={dom_id}
          class="rounded-box border border-base-300 p-3 text-sm"
        >
          <div class="flex justify-between gap-2">
            <h3 class="font-medium">{scan_title(scan.mode)}</h3>
            <span class="badge badge-outline">{scan_state(scan)}</span>
          </div>
          <p class="mt-2">
            {delimit(scan.pages)} pages · {delimit(scan.requests)} selected requests · {delimit(
              scan.positions
            )} selected input positions
          </p>
          <p class="mt-1 text-xs text-base-content/60">
            Fixed window: {stamp_at(scan.window_start)} to {stamp_at(scan.window_end)}. Requested selection starts {stamp_at(
              scan.selection_start
            )}.
          </p>
          <p :if={map_size(scan.coverage) > 0} class="mt-1 text-xs text-base-content/60">
            Last page evidence: {display(scan.coverage["requests_without_derived_identity"])} requests without reconstructed identity; {display(
              scan.coverage["requests_excluded_transformed"]
            )} transformed requests excluded; {display(
              scan.coverage["requests_with_unknown_transport"]
            )} with unknown transport.
          </p>
          <p :if={scan.coverage["retention_coverage"]} class="mt-1 text-xs text-base-content/60">
            {scan.coverage["retention_coverage"]}
          </p>
          <p :if={scan.completed_at} class="mt-1 text-xs text-base-content/60">
            Completed {stamp_at(scan.completed_at)}.
          </p>
          <p :if={scan.last_error} class="mt-2 text-warning">{scan.last_error}</p>
        </article>
      </div>
    </details>
    """
  end

  attr :rollup, :map, required: true, doc: "`Ixway.Efficiency.Rollup.read/1`"
  attr :type_labels, :map, required: true

  @doc "Finding types many people on one harness share, without saying who."
  @spec shared_patterns(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def shared_patterns(assigns) do
    assigns = assign(assigns, rows: assigns.rollup.rows, days: Rollup.window_days())

    ~H"""
    <section
      id="efficiency-shared"
      aria-labelledby="efficiency-shared-title"
      class="rounded-box border border-base-300 bg-base-100 p-5 space-y-3"
    >
      <div>
        <h2 id="efficiency-shared-title" class="font-semibold">Shared across people</h2>
        <p class="mt-1 text-sm text-base-content/70">
          Last {@days} days, whole organization; filters do not apply.
          <.info label="About shared patterns">
            A row needs {@rollup.least_people} people and a quarter of those active on the harness, while three others are unaffected. Counts round down to a multiple of five and follow new work once a day. Other groups are left out. Clients report their own harness.
          </.info>
        </p>
      </div>
      <p :if={@rows == []} id="efficiency-shared-empty" class="text-sm text-base-content/60">
        No finding type is shared widely enough to show.
      </p>
      <div :if={@rows != []} class="overflow-x-auto">
        <%!-- sort: none — widest first --%>
        <%!-- drill: none — opening a row would name the people it stands for --%>
        <table id="efficiency-shared-table" class="table table-sm">
          <caption class="sr-only">Finding types shared by people on one harness</caption>
          <thead>
            <tr>
              <th scope="col">Finding type</th>
              <th scope="col">Harness</th>
              <th scope="col" class="text-right">People</th>
              <th scope="col">Of those active</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows} data-shared={"#{row.type_id}:#{row.harness}"}>
              <td>{Map.get(@type_labels, row.type_id, row.type_id)}</td>
              <td>{Terms.label(:harness, row.harness)}</td>
              <td class="text-right tabular-nums">{row.people} or more</td>
              <td>{share_text(row.share)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  defp share_text(:three_quarters), do: "Three quarters or more"
  defp share_text(:half), do: "Half to three quarters"
  defp share_text(:quarter), do: "A quarter to half"

  defp switchable?(state), do: state in [:on, :project_off, :not_selected]

  defp word(:on), do: "on"
  defp word(_state), do: "off"

  defp state_text(:on), do: "On. Ixway looks for findings in this project's requests."
  defp state_text(:project_off), do: "Off. Somebody turned it off for this project."

  defp state_text(:not_selected),
    do: "Off. This organization analyzes only the projects somebody turns on."

  defp state_text(:private), do: "Off. Projects in privacy mode are never analyzed."

  defp state_text(:organization_off),
    do: "Off for the whole organization, under Configure › Data & Privacy."

  defp state_text(_unavailable), do: "Off. Only active projects are analyzed."

  defp scan_title("refresh"), do: "Late requests scan"
  defp scan_title("manual"), do: "Requested scan"
  defp scan_title(_incremental), do: "Hourly scan"

  defp scan_state(%{status: status, last_error: error})
       when status in ["pending", "running"] and not is_nil(error),
       do: "incomplete: last attempt failed"

  defp scan_state(scan), do: state(scan.status)
end
