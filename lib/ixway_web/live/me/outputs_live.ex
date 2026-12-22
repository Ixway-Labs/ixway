defmodule IxwayWeb.Me.OutputsLive do
  @moduledoc """
  Personal › Outputs: what my sessions produced. The kinds and the
  repositories they landed in, then the outputs themselves, each opening its
  own page.

  An output is mine when the request that first minted its turn is on a key I
  own (`Ixway.MyUsage`); an output whose turn is unknown cannot prove that and
  is left out. Locators, titles and repositories are read from what was said,
  so they show only to a reader who may read their own content.

  `kind` and `repository` in the URL narrow the list; the two splits above it
  always cover the whole window, so they stay the way to choose.
  """
  use IxwayWeb, :live_view

  alias Ixway.MyUsage
  alias Ixway.Observe.Output
  alias IxwayWeb.{AsyncRead, Charts, DataTable, Drill, Terms, TimeText}
  alias IxwayWeb.Me.Shared

  # Unresolved, in the URL: a repository is a path or a host slug, never this.
  @no_repository "none"

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Outputs")
     |> assign(
       :kind_options,
       Enum.sort(for kind <- Output.kinds(), do: {Terms.output_kind(kind), kind})
     )
     |> assign(:window, :week)
     |> AsyncRead.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = IxwayWeb.TableFilters.normalize(params, ~w(kind repository))

    {:noreply,
     socket
     |> assign(:window, Shared.report_window(params))
     |> assign(:kind, filters["kind"])
     |> assign(:repository, filters["repository"])
     |> read()}
  end

  @impl true
  def handle_event("filter", params, socket) do
    query =
      Map.merge(
        Shared.report_params(params),
        IxwayWeb.TableFilters.normalize(params, ~w(kind repository))
      )

    {:noreply,
     push_patch(socket, to: ~p"/me/outputs?#{Map.reject(query, fn {_, v} -> v == "" end)}")}
  end

  def handle_event("clear", _, socket), do: {:noreply, push_patch(socket, to: ~p"/me/outputs")}

  def handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    caller = socket.assigns.current_scope
    {from, to} = Shared.report_bounds(socket.assigns.window)

    narrow = [
      kind: socket.assigns.kind,
      repository:
        socket.assigns.repository
        |> List.wrap()
        |> Enum.map(fn
          @no_repository -> :none
          repository -> repository
        end)
    ]

    AsyncRead.start(socket, fn ->
      report = MyUsage.outputs_report(caller, from, to, narrow)
      %{report: report, admitted: sessions_admitted(caller, report.rows)}
    end)
  end

  # An output is mine by the request that minted it, but its session can hold
  # someone else's requests too, and then its page refuses me: that session
  # leads to my own requests in it (`Shared.session_href/3`).
  defp sessions_admitted(caller, rows) do
    refs = for %{session_id: id} when is_binary(id) <- rows, uniq: true, do: {:session, id}
    IxwayWeb.AccessPolicy.admitted_details(caller, refs)
  end

  # The page's own address with a narrowing changed; nil drops it.
  defp href(window, kind, repository, changes) do
    query =
      IxwayWeb.Filters.encode(window, default_window: :week)
      |> Map.merge(
        Map.new([kind: kind, repository: repository] |> Keyword.merge(changes), fn {k, v} ->
          {to_string(k), v}
        end)
      )
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    ~p"/me/outputs?#{query}"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:my_outputs}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Outputs"
          scope={Shared.scope(@window, outputs_count(@read_at, assigns[:report]), @read_at)}
          ask={%{page: "Personal outputs", window: IxwayWeb.Filters.window_short(@window)}}
          current_scope={@current_scope}
        >
          <:info label="About my outputs">
            Commits, pull requests, merges, deployments and files minted from your sessions' tool
            calls. Exact outputs were read from the tool's own result; inferred ones from its input.
          </:info>
        </.page_heading>
        <div class="flex items-center gap-2">
          <AsyncRead.status id="me" loading={@loading?} label="your outputs" />
        </div>
      </div>

      <Shared.report_filters filter={@window} active={!!(@kind || @repository)}>
        <:field>
          <Shared.report_field
            name="kind"
            label="Kind"
            value={@kind}
            placeholder="All kinds"
            options={@kind_options}
          />
          <Shared.report_field
            :if={@read_at && @report.content?}
            name="repository"
            label="Repository"
            value={@repository}
            placeholder="All repositories"
            options={
              for r <- @report.by_repository,
                  do: {repository_label(r.repository || "none"), r.repository || "none"}
            }
          />
        </:field>
      </Shared.report_filters>

      <AsyncRead.failed id="me-failed" failed={@failed} label="your outputs" />
      <Shared.skeleton :if={is_nil(@read_at) and !@failed} id="me-skeleton" label="your outputs" />
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <.panel :if={@read_at && @report.by_kind == []} id="me-outputs-empty">
        <.empty_state reason={:window} title="No outputs in this window">
          <.link navigate={~p"/me/sessions"} class="link">Your sessions</.link>
        </.empty_state>
      </.panel>

      <div :if={@read_at && @report.by_kind != []} id="me-outputs-figures" class="space-y-6">
        <div class="grid gap-6 lg:grid-cols-2">
          <.panel
            viz="me-outputs-kinds-viz"
            id="me-outputs-kinds"
            title="Outputs by kind"
            subtitle={"Mine · #{IxwayWeb.Filters.window_short(@window)}"}
          >
            <.viz panel_toggle id="me-outputs-kinds-viz" title="Outputs by kind">
              <:chart>
                <Charts.donut
                  id="me-outputs-kinds-plot"
                  unit={:count}
                  center
                  caption="outputs"
                  label="My outputs by kind"
                  rows={
                    for k <- @report.by_kind,
                        do: %{
                          label: Terms.output_kind(k.kind),
                          value: k.count,
                          drill: href(@window, @kind, @repository, kind: k.kind)
                        }
                  }
                />
              </:chart>
              <:table>
                <.live_component
                  module={DataTable}
                  id="me-outputs-kind-rows"
                  rows={@report.by_kind}
                  row_id={& &1.kind}
                  row_drill={&href(@window, @kind, @repository, kind: &1.kind)}
                  sort={{:count, :desc}}
                >
                  <:col :let={row} label="Kind" sort={:kind}>{Terms.output_kind(row.kind)}</:col>
                  <:col :let={row} label="Outputs" sort={:count} align="right">
                    {delimit(row.count)}
                  </:col>
                </.live_component>
              </:table>
            </.viz>
          </.panel>

          <.panel
            viz={if @report.content?, do: "me-outputs-repositories-viz"}
            id="me-outputs-repositories"
            title="Outputs by repository"
            subtitle={"Mine · #{IxwayWeb.Filters.window_short(@window)}"}
          >
            <p
              :if={!@report.content?}
              id="me-outputs-repositories-withheld"
              class="px-4 py-6 text-sm text-base-content/60"
            >
              Content not disclosed
            </p>
            <.viz
              :if={@report.content?}
              panel_toggle
              id="me-outputs-repositories-viz"
              title="Outputs by repository"
            >
              <:chart>
                <Charts.bar
                  id="me-outputs-repositories-plot"
                  unit={:count}
                  label="My outputs by repository"
                  rows={
                    for r <- @report.by_repository,
                        do: %{
                          label: r.repository || "no repository resolved",
                          value: r.total,
                          drill: href(@window, @kind, @repository, repository: r.repository || "none")
                        }
                  }
                />
              </:chart>
              <:table>
                <.live_component
                  module={DataTable}
                  id="me-outputs-repository-rows"
                  rows={@report.by_repository}
                  row_id={&(&1.repository || "none")}
                  row_drill={&href(@window, @kind, @repository, repository: &1.repository || "none")}
                  sort={{:total, :desc}}
                >
                  <:col
                    :let={row}
                    label="Repository"
                    sort={&(&1.repository || "")}
                    field={:repository}
                  >
                    <span :if={row.repository} class="font-mono text-xs">{row.repository}</span>
                    <span :if={is_nil(row.repository)} class="text-base-content/60">
                      no repository resolved
                    </span>
                  </:col>
                  <:col :let={row} label="Kinds">
                    {Enum.map_join(
                      row.kinds,
                      ", ",
                      &"#{&1.count} #{Terms.output_kind(&1.kind, &1.count)}"
                    )}
                  </:col>
                  <:col :let={row} label="Outputs" sort={:total} align="right">
                    {delimit(row.total)}
                  </:col>
                </.live_component>
              </:table>
            </.viz>
          </.panel>
        </div>

        <.panel id="me-outputs-list" title="Outputs" subtitle={list_subtitle(@report.rows)}>
          <:actions>
            <span :if={@kind} id="me-outputs-kind-chip" class="ix-chip">
              Kind: {Enum.map_join(List.wrap(@kind), ", ", &Terms.output_kind/1)}
              <.link
                patch={href(@window, @kind, @repository, kind: nil)}
                class="ix-chip-x"
                aria-label="Show every kind"
              >
                ✕
              </.link>
            </span>
            <span :if={@repository} id="me-outputs-repository-chip" class="ix-chip">
              Repository: {Enum.map_join(List.wrap(@repository), ", ", &repository_label/1)}
              <.link
                patch={href(@window, @kind, @repository, repository: nil)}
                class="ix-chip-x"
                aria-label="Show every repository"
              >
                ✕
              </.link>
            </span>
          </:actions>
          <.empty_state
            :if={@report.rows == []}
            reason={:filtered}
            title="No outputs match these filters"
          />
          <.live_component
            :if={@report.rows != []}
            module={DataTable}
            id="me-outputs"
            rows={@report.rows}
            row_id={& &1.id}
            row_drill={&Drill.to({:output, &1.id}, %{via: :my_outputs})}
            sort={{:observed_at, :desc}}
          >
            <:col :let={row} label="Kind" sort={:kind}>
              <.chip value={row.kind}>{Terms.output_kind(row.kind)}</.chip>
            </:col>
            <:col :let={row} label="Output" sort={&(&1.title || &1.locator || "")} field={:output}>
              <div class="min-w-0 max-w-md">
                <div :if={row.title} class="truncate font-medium" title={row.title}>
                  {row.title}
                </div>
                <div
                  :if={row.locator}
                  class="truncate font-mono text-xs text-base-content/60"
                  title={row.locator}
                >
                  {row.locator}
                </div>
                <span :if={is_nil(row.title) and is_nil(row.locator)}>—</span>
              </div>
            </:col>
            <:col
              :let={row}
              label="Repository"
              sort={&(&1.repository || "")}
              field={:repository}
            >
              <div class="min-w-0 max-w-xs">
                <div class="truncate font-mono text-xs" title={row.repository}>
                  {row.repository || "—"}
                </div>
                <div :if={row.branch} class="truncate text-xs text-base-content/60" title={row.branch}>
                  {row.branch}
                </div>
              </div>
            </:col>
            <:col :let={row} label="Roles" sort={&Enum.join(&1.roles, ",")} field={:roles}>
              {if row.roles == [], do: "—", else: Enum.join(row.roles, ", ")}
            </:col>
            <:col :let={row} label="Confidence" sort={:confidence}>
              <.confidence_badge confidence={row.confidence} />
            </:col>
            <:col :let={row} label="Session" sort={:session_id}>
              <.short_id
                value={row.session_id}
                href={row.session_id && Shared.session_href(row.session_id, @admitted, :my_outputs)}
              />
            </:col>
            <:col :let={row} label={Terms.measure(:time)} sort={:observed_at}>
              {TimeText.display(row.observed_at, :short)}
            </:col>
          </.live_component>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  defp repository_label(@no_repository), do: "none resolved"
  defp repository_label(repository), do: repository

  defp list_subtitle(rows) when length(rows) >= 200, do: "Newest 200"
  defp list_subtitle(_rows), do: "Newest first"

  defp outputs_count(nil, _report), do: nil

  defp outputs_count(_read_at, report),
    do: {Enum.sum_by(report.by_kind, & &1.count), "output"}
end
