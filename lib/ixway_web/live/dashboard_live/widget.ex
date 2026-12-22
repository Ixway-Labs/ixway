defmodule IxwayWeb.DashboardLive.Widget do
  @moduledoc """
  One tile of a user-built dashboard (`Ixway.Dashboards`).

  A tile is in one of three states: `:loading` (a skeleton), `{:error,
  %Ixway.Query.Problem{}}` (the Problem's message in place of any figure; a
  refusal carries no data) or `{:ok, result, viz, at}`, rendered through
  `<.viz>` with the chart `Ixway.Query.choose_viz/2` picked and the result
  table in the `:table` slot.

  Every answered tile prints one compact disclosure line:
  the window, entity and rows, and when it was read (the shared scope line). A tile with a money
  measure also prints its unpriced count; a missing count is `—`,
  never zero.

  The mapping from a result to a chart is mechanical:

    * `:line` and `:stacked` read `result.series` (one per value of the
      other key, the top five and an `other`) and draw the first measure;
    * `:bar` and `:donut` read the one dimension column against the first
      measure;
    * `:table` is the result as a table, and a single ungrouped row reads
      as stat tiles.

  A viz whose input the result does not have (a series on a result the
  presenter fell back to a table for) degrades to the table, never to
  another chart's data.
  """

  use Phoenix.Component

  alias Ixway.Query.Filter
  alias Ixway.Query.Presenter.Result
  alias Ixway.Query.Problem
  alias IxwayWeb.{Charts, DashboardMetrics, QueryColumns, ScopeLine, Terms, Viz}

  @cols %{1 => "md:col-span-1", 2 => "md:col-span-2", 3 => "md:col-span-3"}

  @type state ::
          :loading | {:error, Problem.t()} | {:ok, Result.t(), atom(), DateTime.t()}

  attr :widget, :map, required: true
  attr :state, :any, required: true
  attr :editing, :boolean, default: false
  attr :first, :boolean, default: false
  attr :last, :boolean, default: false

  attr :id, :string,
    default: nil,
    doc: "the card's DOM id; `widget-<widget id>` when nil. A pinned query passes its own"

  slot :actions, doc: "links under the card, such as the question's own page on /explore"

  @spec card(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def card(assigns) do
    assigns =
      assign(assigns, :id, assigns.id || "widget-" <> assigns.widget["id"])

    ~H"""
    <section
      id={@id}
      class={["rounded-box border border-base-300 bg-base-100 p-3", span(@widget)]}
      aria-label={@widget["title"]}
    >
      <div :if={@editing} id={"#{@id}-edit"} class="mb-2 flex flex-wrap items-center gap-2 text-xs">
        <form id={"#{@id}-title-form"} phx-submit="retitle" class="flex min-w-0 flex-1 gap-1">
          <input type="hidden" name="widget_id" value={@widget["id"]} />
          <input
            id={"#{@id}-title-input"}
            name="title"
            value={@widget["title"]}
            maxlength="120"
            aria-label="Widget title"
            class="input input-xs input-bordered min-w-0 flex-1"
          />
          <button type="submit" class="btn btn-xs">Rename</button>
        </form>
        <div class="join" role="group" aria-label="Width">
          <button
            :for={w <- 1..3}
            id={"#{@id}-width-#{w}"}
            type="button"
            phx-click="width"
            phx-value-id={@widget["id"]}
            phx-value-width={w}
            aria-pressed={to_string(@widget["width"] == w)}
            class={["btn btn-xs join-item", @widget["width"] == w && "btn-active"]}
          >
            {w}
          </button>
        </div>
        <button
          id={"#{@id}-up"}
          type="button"
          phx-click="move"
          phx-value-id={@widget["id"]}
          phx-value-dir="up"
          disabled={@first}
          class="btn btn-xs"
          aria-label="Move up"
        >
          Up
        </button>
        <button
          id={"#{@id}-down"}
          type="button"
          phx-click="move"
          phx-value-id={@widget["id"]}
          phx-value-dir="down"
          disabled={@last}
          class="btn btn-xs"
          aria-label="Move down"
        >
          Down
        </button>
        <button
          id={"#{@id}-remove"}
          type="button"
          phx-click="remove"
          phx-value-id={@widget["id"]}
          data-confirm="Remove this widget?"
          class="btn btn-xs btn-ghost"
        >
          Remove
        </button>
      </div>

      <.body id={@id} widget={@widget} state={@state} />
      <div :if={@actions != []} id={"#{@id}-actions"} class="mt-1 text-xs">
        {render_slot(@actions)}
      </div>
    </section>
    """
  end

  defp span(%{"width" => width}), do: Map.get(@cols, width, "md:col-span-1")
  defp span(_widget), do: "md:col-span-1"

  attr :id, :string, required: true
  attr :widget, :map, required: true
  attr :state, :any, required: true

  defp body(%{state: :loading} = assigns) do
    ~H"""
    <h3 class="ix-viz-title mb-2">{@widget["title"]}</h3>
    <div id={"#{@id}-loading"} class="flex flex-col gap-2" aria-busy="true">
      <div class="skeleton h-4 w-1/3"></div>
      <div class="skeleton h-32 w-full"></div>
      <span class="sr-only">Loading</span>
    </div>
    """
  end

  defp body(%{state: {:error, %Problem{} = problem}} = assigns) do
    assigns = assign(assigns, :problem, problem)

    ~H"""
    <h3 class="ix-viz-title mb-2">{@widget["title"]}</h3>
    <p id={"#{@id}-refused"} class="text-sm text-base-content/70">
      <span class="badge badge-warning badge-sm mr-1">Refused</span>
      {@problem.message}
    </p>
    """
  end

  defp body(%{state: {:ok, %Result{} = result, viz, at}} = assigns) do
    assigns = assign(assigns, result: result, viz: effective(viz, result), at: at)

    ~H"""
    <Viz.viz id={"#{@id}-viz"} title={@widget["title"]} default={default_view(@viz)}>
      <:chart>
        <div id={"#{@id}-kind"} data-kind={@viz}>
          <.chart id={@id} result={@result} viz={@viz} />
        </div>
      </:chart>
      <:table>
        <Charts.table
          id={"#{@id}-table"}
          columns={QueryColumns.display(@result)}
          rows={@result.rows}
        />
      </:table>
    </Viz.viz>
    <p id={"#{@id}-disclosure"} class="mt-2 font-mono text-xs text-base-content/60">
      {disclosure(@result, @at)}
    </p>
    <p :for={note <- @result.notes} class="mt-1 text-xs text-base-content/60">{note}</p>
    """
  end

  attr :id, :string, required: true
  attr :result, :any, required: true
  attr :viz, :atom, required: true

  defp chart(%{viz: :line} = assigns) do
    ~H"""
    <Charts.line
      id={"#{@id}-chart"}
      label={label(@result)}
      series={@result.series}
      unit={unit(@result)}
    />
    """
  end

  defp chart(%{viz: :stacked} = assigns) do
    xs = assigns.result.series |> Enum.flat_map(& &1.points) |> Enum.map(&elem(&1, 0))
    muted = Enum.find_value(assigns.result.series, fn s -> s.key == "other" && "other" end)
    assigns = assign(assigns, x: xs |> Enum.uniq() |> Enum.sort(), muted: muted)

    ~H"""
    <Charts.stacked
      id={"#{@id}-chart"}
      label={label(@result)}
      series={@result.series}
      x={@x}
      muted={@muted}
      unit={unit(@result)}
    />
    """
  end

  defp chart(%{viz: :bar} = assigns) do
    ~H"""
    <Charts.bar
      id={"#{@id}-chart"}
      label={label(@result)}
      rows={parts(@result)}
      unit={unit(@result)}
    />
    """
  end

  defp chart(%{viz: :donut} = assigns) do
    ~H"""
    <Charts.donut
      id={"#{@id}-chart"}
      label={label(@result)}
      rows={parts(@result)}
      unit={unit(@result)}
      center
    />
    """
  end

  defp chart(%{viz: :table} = assigns) do
    ~H"""
    <%= if stat?(@result) do %>
      <Charts.stat id={"#{@id}-stat"} columns={QueryColumns.measures(@result)} row={hd(@result.rows)} />
    <% else %>
      <Charts.table id={"#{@id}-rows"} columns={QueryColumns.display(@result)} rows={@result.rows} />
    <% end %>
    """
  end

  # What can be drawn from this result: the chart the question picked, or the
  # table when the result lacks what the chart reads.
  @doc false
  @spec effective(viz :: atom(), result :: Result.t()) :: atom()
  def effective(viz, %Result{} = result) when viz in [:line, :stacked] do
    cond do
      result.series == [] -> :table
      viz == :stacked and unit(result) in [:ratio, :ms, :minutes] -> :line
      true -> viz
    end
  end

  def effective(viz, %Result{rows: rows} = result) when viz in [:bar, :donut] do
    if rows != [] and dimension(result) != nil and measure(result) != nil, do: viz, else: :table
  end

  def effective(_viz, _result), do: :table

  defp default_view(:table), do: "table"
  defp default_view(_viz), do: "chart"

  defp stat?(%Result{rows: [_one], columns: columns}),
    do: Enum.all?(columns, &(&1.kind == :measure))

  defp stat?(_result), do: false

  # The display columns (`IxwayWeb.QueryColumns`): reader-facing labels, and
  # unit money for the cost of one request.
  defp measure(%Result{} = result),
    do:
      result
      |> QueryColumns.display()
      |> Enum.find(&(&1.kind == :measure and not Map.has_key?(&1, :coverage)))

  defp dimension(%Result{} = result),
    do: result |> QueryColumns.display() |> Enum.find(&(&1.kind == :dimension))

  # The one place a result's column becomes a chart's unit: a result with no
  # measure, or a measure with no unit, is unitless (`:none`), never nil.
  defp unit(result) do
    case measure(result) do
      %{unit: unit} when not is_nil(unit) -> unit
      _none -> :none
    end
  end

  defp parts(result) do
    dim = dimension(result)
    measure = measure(result)

    Enum.map(result.rows, fn row ->
      %{label: QueryColumns.value_label(dim, row[dim.name]), value: row[measure.name]}
    end)
  end

  # A chart's accessible name: the question it answers ("Spend by model").
  defp label(result), do: QueryColumns.title(result.spec)

  ## The disclosure line

  # The shared scope line (`window · entity · N rows · read HH:MM`), then the
  # unpriced count of a money tile as its own segment.
  @doc false
  @spec disclosure(result :: Result.t(), at :: DateTime.t()) :: Phoenix.HTML.safe()
  def disclosure(%Result{} = result, %DateTime{} = at) do
    line =
      ScopeLine.read(window(result), population(result), at,
        extra: [result.entity |> Terms.query_entity() |> String.downcase()]
      )

    case unpriced(result) do
      [] -> line
      [text] -> {:safe, [elem(line, 1), " · ", Plug.HTML.html_escape_to_iodata(text)]}
    end
  end

  defp population(%Result{row_count: n, truncated: true}),
    do: "#{IxwayWeb.Metric.delimit(n)} rows, capped"

  defp population(%Result{row_count: n}), do: {n, "row"}

  # A query with no range reads everything: the shared label for that is "All".
  defp window(%Result{spec: %{filter: %Filter{time_range: nil}}}), do: :all
  defp window(%Result{spec: %{filter: %Filter{} = filter}}), do: filter

  # A money measure always carries its unpriced count; a count
  # the result does not have reads `—`, never zero.
  defp unpriced(%Result{columns: columns, rows: rows}) do
    money? = Enum.any?(columns, &(&1.kind == :measure and &1.unit == :usd))

    counts =
      Enum.filter(columns, &(&1.kind == :measure and String.starts_with?(&1.name, "unpriced_")))

    cond do
      not money? -> []
      counts == [] -> ["unpriced —"]
      true -> [unpriced_total(counts, rows)]
    end
  end

  defp unpriced_total(counts, rows) do
    values = for c <- counts, row <- rows, is_integer(row[c.name]), do: row[c.name]

    if values == [] and rows == [],
      do: "unpriced —",
      else: DashboardMetrics.unpriced_text(Enum.sum(values))
  end
end
