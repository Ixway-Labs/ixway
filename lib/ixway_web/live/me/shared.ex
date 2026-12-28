defmodule IxwayWeb.Me.Shared do
  @moduledoc """
  What the *Personal* pages share: the window picker, the scope line and the
  period delta. Every page here reads only the viewer's own custody
  (`Ixway.MyUsage`), and says so in its scope line.
  """
  use IxwayWeb, :html

  alias Ixway.{MyUsage, Org}
  alias Ixway.Query.Filter
  alias IxwayWeb.{Drill, Filters, PeriodDelta, ScopeLine}

  @report_opts [entity: :outputs, default_window: :week]

  @doc """
  Where a session on a Personal page leads: its own page where that page
  admits the reader (`admitted`, `IxwayWeb.AccessPolicy.admitted_details/2`),
  otherwise the reader's own requests in it, which they can always open. A
  session someone else also sent requests in is not the reader's to open
  whole (`Ixway.MyUsage.admit/2`).
  """
  @spec session_href(id :: String.t(), admitted :: :all | MapSet.t(), via :: atom()) ::
          String.t()
  def session_href(id, admitted, via) when is_binary(id),
    do: Drill.to({:session, id}, %{via: via, admitted: admitted}) || own_session_requests(id, via)

  @doc "The reader's own requests in session `id`, at any time, on Personal › Requests."
  @spec own_session_requests(id :: String.t(), via :: atom()) :: String.t()
  def own_session_requests(id, via) do
    filter = %{
      Filter.put(Filter.new(:requests), {:session, :eq, id})
      | time_range: %{window: :all, from: nil, to: nil}
    }

    Filters.link(~p"/me/requests", filter, default_window: :week, via: via)
  end

  @doc "Parses a personal report's time window, defaulting to the last week."
  @spec report_window(params :: map()) :: Filter.t()
  def report_window(params), do: Filters.parse(params, [:window], @report_opts)

  @doc """
  The window Personal › Findings answers for `filter`: the same one, or the
  thirty retained days when it reaches past them. The Overview counts open
  findings over the same window, so its link leads to the findings it counted.
  """
  @spec findings_window(filter :: Filter.t()) :: Filter.t()
  def findings_window(filter),
    do: IxwayWeb.FindingsOverview.retained(filter, report_window(%{"window" => "month"}))

  @doc "Keeps the canonical window parameters when linking between personal reports."
  @spec report_params(params :: map()) :: map()
  def report_params(params), do: Filters.to_params(params, [:window], @report_opts)

  @doc "Returns UTC bounds for the read, filling open ends with the Unix epoch and the current time."
  @spec report_bounds(filter :: Filter.t()) :: {DateTime.t(), DateTime.t()}
  def report_bounds(filter) do
    now = DateTime.utc_now()
    {from, to} = Filter.time_bounds(filter, now)
    {from || ~U[1970-01-01 00:00:00Z], to || now}
  end

  attr :filter, :map, required: true
  attr :active, :boolean, required: true
  slot :field

  @spec report_filters(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def report_filters(assigns) do
    assigns = assign(assigns, :opts, @report_opts)

    ~H"""
    <IxwayWeb.FilterComponents.filter_bar
      dims={[:window]}
      opts={@opts}
      filter={@filter}
      presets={Filters.org_presets()}
      extra_active={@active}
    >
      <:field>{render_slot(@field)}</:field>
    </IxwayWeb.FilterComponents.filter_bar>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, required: true
  attr :placeholder, :string, required: true

  @spec report_field(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def report_field(assigns) do
    # Keep an empty-result filter selected when its value is absent from the current facets.
    selected = List.wrap(assigns.value)
    extra = for value <- selected, !List.keymember?(assigns.options, value, 1), do: {value, value}
    options = [{assigns.placeholder, ""} | assigns.options ++ extra]
    assigns = assign(assigns, options: options)

    ~H"""
    <div>
      <label for={"filter-" <> @name} class="block text-xs font-medium text-muted">{@label}</label>
      <IxwayWeb.Controls.picker
        id={"filter-" <> @name}
        name={@name}
        value={@value}
        options={@options}
        multiple
        placeholder={@placeholder}
      />
    </div>
    """
  end

  @doc """
  A Personal page's scope line: `7d · mine · 12 requests · read 14:02 UTC`
  (`IxwayWeb.ScopeLine.read/4`). The count is dropped while the first read is
  out.
  """
  @spec scope(
          filter :: Filter.t(),
          population :: ScopeLine.population(),
          read_at :: DateTime.t() | nil
        ) :: Phoenix.HTML.safe()
  def scope(%Filter{} = filter, population, read_at),
    do: ScopeLine.read(filter, population, read_at, extra: ["mine"])

  @doc """
  The change against the previous period, as `stat`'s `delta` wants it, built
  by `IxwayWeb.PeriodDelta` like the organization pages. A money figure
  (`:spend`, `:saved`) is compared only when both windows are wholly priced;
  otherwise `nil`, so the tile reads as a bare figure.
  """
  @spec period_delta(
          summary :: %{current: MyUsage.stats(), previous: MyUsage.stats()},
          key :: :requests | :spend | :saved | :outputs,
          good :: :up | :down
        ) :: PeriodDelta.delta() | nil
  def period_delta(%{current: current, previous: previous}, key, good) do
    if key not in [:spend, :saved] or (current.unpriced == 0 and previous.unpriced == 0) do
      current |> Map.fetch!(key) |> Org.delta(Map.fetch!(previous, key)) |> PeriodDelta.tile(good)
    end
  end

  attr :id, :string, required: true
  attr :label, :string, required: true

  @doc "Panel-shaped blocks while the first read is out; replaced, never stacked, by the figures."
  @spec skeleton(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def skeleton(assigns) do
    ~H"""
    <div id={@id} class="space-y-2" role="status">
      <span class="sr-only">Loading {@label}…</span>
      <span class="ix-skel is-label"></span>
      <span class="ix-skel"></span>
      <span class="ix-skel"></span>
    </div>
    """
  end
end
