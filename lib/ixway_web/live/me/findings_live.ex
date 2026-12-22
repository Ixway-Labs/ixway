defmodule IxwayWeb.Me.FindingsLive do
  @moduledoc """
  Personal › Findings: the large tool results my sessions carried forward,
  by tool and by day, then each finding with its size and re-send figures.

  Reads `Ixway.Efficiency` through `Ixway.MyUsage.findings_overview/1`, which
  narrows to recommendations about my own custody even for a caller who may
  read deployment-wide. The window is the Personal picker's (7d by default);
  one reaching past the thirty retained days reads the default instead. Reviewing stays on the Efficiency page; this one is
  read-only.
  """
  use IxwayWeb, :live_view

  alias Ixway.{Efficiency, MyUsage}
  alias IxwayWeb.{AsyncRead, FindingsOverview}
  alias IxwayWeb.Me.Shared

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Findings", type_id: nil, type_labels: Efficiency.type_labels())
     |> assign(:reader, IxwayWeb.AccessPolicy.link_admission(socket.assigns.current_scope))
     |> AsyncRead.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    type_id = selected_types(params, socket.assigns.type_labels)

    {:noreply, socket |> assign(type_id: type_id, window: window(params)) |> read()}
  end

  @impl true
  def handle_event("filter", params, socket) do
    query = Shared.report_params(params)

    query =
      Map.put(query, "type", selected_types(params, socket.assigns.type_labels))
      |> Map.reject(fn {_, value} -> is_nil(value) end)

    {:noreply, push_patch(socket, to: ~p"/me/findings?#{query}")}
  end

  def handle_event("clear", _, socket), do: {:noreply, push_patch(socket, to: ~p"/me/findings")}

  def handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  # The window in the URL, or the default 7d when it reaches past the thirty
  # retained days a findings read can answer.
  defp window(params),
    do: FindingsOverview.retained(Shared.report_window(params), Shared.report_window(%{}))

  defp selected_types(params, labels) do
    params["type"]
    |> IxwayWeb.TableFilters.values()
    |> Enum.filter(&Map.has_key?(labels, &1))
    |> IxwayWeb.TableFilters.compact()
  end

  defp read(socket) do
    caller = socket.assigns.current_scope
    type_id = socket.assigns.type_id
    bounds = Shared.report_bounds(socket.assigns.window)

    AsyncRead.start(socket, fn ->
      case MyUsage.findings_overview(caller, type_id: type_id, bounds: bounds) do
        {:ok, overview} ->
          %{
            overview: overview,
            count: overview.totals.findings,
            admitted: FindingsOverview.admitted(caller, overview)
          }

        {:error, reason} ->
          %{overview: nil, count: nil, admitted: MapSet.new(), failed: reason}
      end
    end)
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
      active={:my_findings}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Findings"
          scope={Shared.scope(@window, assigns[:count] && {@count, "finding"}, @read_at)}
          ask={%{page: "Personal findings", window: IxwayWeb.Filters.window_short(@window)}}
          current_scope={@current_scope}
        >
          <:info label="About my findings">
            Findings last seen in your traffic during the selected period. A finding is a lead to
            review, not a measured saving.
          </:info>
        </.page_heading>
        <AsyncRead.status id="me" loading={@loading?} label="your findings" />
      </div>

      <Shared.report_filters filter={@window} active={@type_id != nil}>
        <:field>
          <Shared.report_field
            name="type"
            label="Finding type"
            value={@type_id}
            placeholder="All types"
            options={Enum.sort(for {id, label} <- @type_labels, do: {label, id})}
          />
        </:field>
      </Shared.report_filters>

      <AsyncRead.failed id="me-failed" failed={@failed} label="your findings" />
      <Shared.skeleton :if={is_nil(@read_at) and !@failed} id="me-skeleton" label="your findings" />

      <.panel :if={@read_at && @count == 0} id="me-findings-empty">
        <.empty_state
          reason={if(@type_id, do: :filtered, else: :window)}
          title={
            if @type_id,
              do: "No findings match these filters",
              else: "No findings in this window"
          }
        >
          <:action>
            <.link :if={@type_id} patch={findings_path(@window, nil)} class="link">Show all types</.link>
          </:action>
        </.empty_state>
      </.panel>

      <div :if={@read_at && @count && @count > 0} id="me-findings-figures">
        <div :if={@type_id} id="me-findings-type-filter" class="mb-4 flex items-center gap-2 text-sm">
          <span class="badge badge-outline">{Enum.map_join(
            List.wrap(@type_id),
            ", ",
            &Map.fetch!(@type_labels, &1)
          )}</span>
          <.link patch={findings_path(@window, nil)} class="link">Show all types</.link>
        </div>
        <FindingsOverview.overview
          overview={@overview}
          via={:my_findings}
          scope="Mine"
          reader={@reader}
          admitted={@admitted}
          refused_session={&Shared.own_session_requests(&1, :my_findings)}
          type_href={&findings_path(@window, &1)}
        />
      </div>
      <p
        :if={IxwayWeb.AccessPolicy.nav_entry?(@dashboard_shell.admission, :efficiency)}
        class="text-sm italic text-muted"
      >
        Looking for findings at the organization level? <.link navigate={~p"/efficiency"} class="link">Go to Efficiency</.link>.
      </p>
    </Layouts.app>
    """
  end

  defp findings_path(window, type) do
    params = IxwayWeb.Filters.encode(window, default_window: :week)
    ~p"/me/findings?#{if type, do: Map.put(params, "type", type), else: params}"
  end
end
