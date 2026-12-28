defmodule IxwayWeb.Configure.DataArea do
  @moduledoc """
  Settings › Data & Privacy: what is stored, for how long, and who sees it.
  The area's settings rows, the bill of materials declarations
  (`IxwayWeb.Configure.AIBOMDeclarationsEditor`), usage measurement and the
  team aggregation preset.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ixway.Org
  alias IxwayWeb.Configure.{AIBOMDeclarationsEditor, Save, SettingRow}

  @behaviour IxwayWeb.Configure.Area

  @impl true
  def tab(assigns) do
    ~H"""
    <div
      :if={@purge_overdue_since}
      id="efficiency-purge-overdue"
      role="status"
      class="alert alert-warning alert-soft mb-4 text-sm"
    >
      <p>
        Deleting efficiency findings, requested {IxwayWeb.TimeText.display(@purge_overdue_since)}, has not finished. New scans wait; job errors are in <code>oban_jobs</code>.
      </p>
    </div>
    <SettingRow.page
      :if={@page_rows != []}
      area={@area}
      tab={@tab}
      groups={@page_rows}
      scope={@current_scope}
    />

    <div id="people-settings" class="space-y-4">
      <AIBOMDeclarationsEditor.section
        :if={@aibom}
        aibom={@aibom}
        drafts={@drafts}
        area={@area}
        tab={@tab}
        error={@aibom_error}
        can_manage={@can_manage_configuration}
      />
      <.panel
        :if={@platform_usage_status}
        id="platform-usage"
        title="Platform Usage"
        subtitle="Participating activity · 7 days"
      >
        <:actions>
          <.button
            id="platform-usage-refresh"
            type="button"
            phx-click="platform_usage_refresh"
            class="btn btn-ghost btn-sm"
          >Refresh</.button>
        </:actions>
        <:info label="About platform usage">
          Page views and terminal workflow attempts, without account identifiers. Completion is successes divided by terminal attempts, including cancellations. Pending work is excluded. Counts describe participating activity, not distinct people. Durations are fixed buckets; exact percentiles are not available.
        </:info>
        <div :if={@platform_usage_status} id="platform-usage-status" class="p-4 text-xs text-muted">
          Local collection: {if @platform_usage_status.local_enabled, do: "On", else: "Off"} ·
          Maintainer sharing: {if @platform_usage_status.sharing_enabled, do: "On", else: "Off"} ·
          This node's buffer drops: {IxwayWeb.Metric.delimit(
            Map.get(@platform_usage_status.buffer, :dropped, 0)
          )} ·
          This node's collector failures: {IxwayWeb.Metric.delimit(
            Map.get(@platform_usage_status.buffer, :delivery_failed, 0)
          )} ·
          This node's sharing failures: {IxwayWeb.Metric.delimit(
            Map.get(@platform_usage_status.buffer, :maintainer_failed, 0)
          )} ·
          This node's storage failures: {IxwayWeb.Metric.delimit(
            Map.get(@platform_usage_status.buffer, :storage_failed, 0) +
              Map.get(@platform_usage_status.buffer, :export_storage_failed, 0)
          )} ·
          Refreshed {IxwayWeb.TimeText.display(@platform_usage_status.refreshed_at)}
        </div>
        <div :if={@platform_usage == []} id="platform-usage-empty" class="p-4 text-sm text-muted">
          No local usage measurements in this window.
        </div>
        <div :if={@platform_usage != []} class="space-y-4 p-4">
          <IxwayWeb.Charts.bar
            id="platform-feature-usage"
            rows={feature_counts(@platform_usage)}
            unit={:count}
            label="Page views by feature"
          />
          <div
            tabindex="0"
            role="region"
            aria-label="Workflow completion"
            class="max-w-full overflow-x-auto [&_table]:min-w-[32rem]"
          >
            <.live_component
              module={IxwayWeb.DataTable}
              id="platform-workflows"
              rows={workflow_counts(@platform_usage)}
              row_id={& &1.feature}
              label="Workflow completion"
            >
              <:col :let={row} label="Workflow" sort={:feature}>
                {Ixway.PlatformAnalytics.label(row.feature)}
              </:col>
              <:col :let={row} label="Succeeded" sort={:success}>
                {IxwayWeb.Metric.delimit(row.success)}
              </:col>
              <:col :let={row} label="Failed" sort={:failed}>
                {IxwayWeb.Metric.delimit(row.failed)}
              </:col>
              <:col :let={row} label="Cancelled" sort={:cancelled}>
                {IxwayWeb.Metric.delimit(row.cancelled)}
              </:col>
              <:col :let={row} label="Completion" sort={:completion} align="right">
                {if row.completion,
                  do: IxwayWeb.DashboardMetrics.percent(row.completion / 100),
                  else: "—"}
              </:col>
            </.live_component>
          </div>
          <.live_component
            module={IxwayWeb.DataTable}
            id="platform-usage-table"
            rows={@platform_usage}
            row_id={fn row -> Enum.join([row.feature, row.outcome, row.duration_bucket], "-") end}
            sort={{:count, :desc}}
          >
            <:col :let={row} label="Feature" sort={:feature}>
              {Ixway.PlatformAnalytics.label(row.feature)}
            </:col>
            <:col :let={row} label="Outcome" sort={:outcome}>{row.outcome}</:col>
            <:col :let={row} label="Duration" sort={:duration_bucket}>
              {Ixway.PlatformAnalytics.duration_label(row.duration_bucket)}
            </:col>
            <:col :let={row} label="Events" sort={:count} align="right">
              {IxwayWeb.Metric.delimit(row.count)}
            </:col>
          </.live_component>
        </div>
      </.panel>
      <.panel
        title="Team Aggregation Preset"
        subtitle="Group visibility and narratives only"
      >
        <div class="flex flex-wrap items-center justify-between gap-3 px-4 py-3">
          <p class="max-w-prose text-xs text-base-content/60">
            Set the minimum group size to ten and hide narratives on person pages.
            Capture, retention and external analysis permissions are unchanged.
            Efficiency detection also stays as it is; it has its own off setting.
          </p>
          <button
            id="enterprise-posture"
            type="button"
            phx-click="insights_enterprise_posture"
            disabled={!@can_manage_configuration}
            data-confirm="Set the aggregation floor to 10 and turn per-person narratives off? This does not stop efficiency detection: Ixway keeps analyzing each person's requests and shows people their own findings. To stop it and delete stored findings, set Efficiency detection to Off."
            class="btn btn-outline btn-sm"
          >
            Apply team aggregation preset
          </button>
        </div>
      </.panel>
    </div>
    """
  end

  @impl true
  def events,
    do: ~w(insights_enterprise_posture platform_usage_refresh) ++ AIBOMDeclarationsEditor.events()

  @impl true
  def handle_event("aibom_" <> _ = event, params, socket),
    do: AIBOMDeclarationsEditor.handle_event(event, params, socket)

  def handle_event("platform_usage_refresh", _params, socket) do
    with {:ok, rows} <- Ixway.PlatformAnalytics.summary(socket.assigns.current_scope),
         {:ok, status} <- Ixway.PlatformAnalytics.status(socket.assigns.current_scope) do
      {:noreply,
       Phoenix.Component.assign(socket, platform_usage: rows, platform_usage_status: status)}
    else
      _ -> {:noreply, put_flash(socket, :error, "Platform usage is outside your permissions.")}
    end
  end

  @impl true
  def handle_event("insights_enterprise_posture", _params, socket) do
    case Org.enterprise_posture_checked(socket.assigns.current_scope, "ui") do
      :ok ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "Team aggregation preset applied: groups smaller than 10 show only in their " <>
             "parent's total, and person pages hide narratives."
         )
         |> IxwayWeb.SettingsLive.load()}

      # A refused write rolled the preset back as a whole; nothing may query
      # again inside this command.
      {:error, key, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The team aggregation preset was not applied. #{Save.setting_label(key)}: " <>
             "#{Save.describe_failure(reason)}."
         )}
    end
  end

  defp feature_counts(rows) do
    rows
    |> Enum.filter(&(&1.outcome == "view"))
    |> Enum.group_by(& &1.feature)
    |> Enum.map(fn {feature, entries} ->
      %{
        label: Ixway.PlatformAnalytics.label(feature),
        value: Enum.sum(Enum.map(entries, & &1.count)),
        drill: nil
      }
    end)
  end

  defp workflow_counts(rows) do
    for feature <- Ixway.PlatformAnalytics.workflows() do
      outcomes = rows |> Enum.filter(&(&1.feature == feature)) |> Enum.group_by(& &1.outcome)

      count = fn outcome ->
        outcomes |> Map.get(outcome, []) |> Enum.map(& &1.count) |> Enum.sum()
      end

      success = count.("success")
      failed = count.("failed")
      cancelled = count.("cancelled")
      attempts = success + failed + cancelled

      %{
        feature: feature,
        success: success,
        failed: failed,
        cancelled: cancelled,
        completion: if(attempts > 0, do: Float.round(success * 100 / attempts, 1))
      }
    end
  end
end
