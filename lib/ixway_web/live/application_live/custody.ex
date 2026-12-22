defmodule IxwayWeb.ApplicationLive.Custody do
  @moduledoc "Applications and recent runs held by the current service-key custodian."
  use IxwayWeb, :html

  alias IxwayWeb.{AsyncRead, DataTable, Drill, ScopeLine, Terms, TimeText}
  alias IxwayWeb.Me.Shared

  attr :mine, :boolean, required: true

  @spec scope_tabs(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def scope_tabs(assigns) do
    ~H"""
    <nav class="tabs ix-tabs" aria-label="Application scope">
      <.link navigate={~p"/applications"} aria-current={if !@mine, do: "page"} class="tab ix-tab">Project catalog</.link>
      <.link
        navigate={~p"/applications?scope=mine"}
        aria-current={if @mine, do: "page"}
        class="tab ix-tab"
      >My applications</.link>
    </nav>
    """
  end

  @doc "Renders applications and recent runs for the selected custody scope."
  @spec section(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def section(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-between gap-3">
      <.page_heading
        title="Applications"
        scope={scope_line(@read_at, assigns[:apps])}
        ask={%{page: "Personal applications"}}
        current_scope={@current_scope}
      >
        <:info label="About my applications">
          Applications whose service key you are custodian of, and their runs.
        </:info>
      </.page_heading>
      <AsyncRead.status id="me" loading={@loading?} label="your applications" />
    </div>
    <IxwayWeb.Layouts.page_tabs active={:applications} current_scope={@current_scope} />

    <.scope_tabs :if={@catalog?} mine={true} />
    <AsyncRead.failed id="me-failed" failed={@failed} label="your applications" />
    <Shared.skeleton :if={is_nil(@read_at) and !@failed} id="me-skeleton" label="your applications" />

    <div :if={@read_at && @apps == []} id="me-applications-empty">
      <.empty_state reason={:none_yet} title="You own no applications">
        <.link navigate={~p"/me/keys"} class="link">Your keys</.link>
      </.empty_state>
    </div>

    <div :if={@read_at && @apps != []} id="me-applications-figures" class="space-y-6">
      <.panel title="Applications" subtitle="Mine · as custodian">
        <.live_component
          module={DataTable}
          id="me-apps"
          rows={@apps}
          row_id={& &1.app.id}
          row_drill={&Drill.to({:application, &1.app.id, &1.app.project_id}, %{via: :applications})}
          sort={{:name, :asc}}
        >
          <:col :let={row} label="Application" sort={fn row -> row.app.name end} field={:name}>
            {row.app.name}
          </:col>
          <:col
            :let={row}
            label="Namespace"
            sort={fn row -> row.app.service_namespace end}
            field={:namespace}
          >
            {if row.app.service_namespace in [nil, ""], do: "—", else: row.app.service_namespace}
          </:col>
          <:col :let={row} label="My runs" sort={:runs} align="right">
            {delimit(row.runs)}
          </:col>
        </.live_component>
      </.panel>

      <.panel :if={@runs != []} title="Runs" subtitle="Mine · newest first">
        <.live_component
          module={DataTable}
          id="me-runs"
          rows={@runs}
          row_id={& &1.trace_hex}
          row_drill={&Drill.to({:run, &1.app_id, &1.trace_hex, &1.project_id}, %{via: :applications})}
          sort={{:started_at, :desc}}
        >
          <:col :let={row} label="Run" sort={:name}>
            {row.name || String.slice(row.trace_hex, 0, 8)}
          </:col>
          <:col :let={row} label="Outcome" sort={:status_code}>
            <.status_badge status={row.status_code} kind={:run} />
          </:col>
          <:col :let={row} label={Terms.measure(:time)} sort={:started_at}>
            {TimeText.display(row.started_at, :short)}
          </:col>
        </.live_component>
      </.panel>
    </div>
    """
  end

  defp scope_line(nil, _apps), do: ScopeLine.read(nil, nil, nil, extra: ["mine"])

  defp scope_line(at, apps),
    do: ScopeLine.read(nil, {length(apps), "application"}, at, extra: ["mine"])
end
