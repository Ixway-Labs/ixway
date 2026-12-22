defmodule IxwayWeb.DataTable do
  @moduledoc """
  The shared sortable, drillable table (display rules R9 and R11).

  The adapter delegates sorting, paging and row activation to Masu. A page passes rows
  and says which columns sort; it writes no `"sort"` event.

      <.live_component
        module={IxwayWeb.DataTable}
        id="spend-by-model"
        rows={@rows}
        row_id={& &1.model}
        row_drill={&Drill.to({:backend, &1.model})}
        sort={{:cost, :desc}}
      >
        <:col :let={row} label="Model" sort={:model}>{row.model}</:col>
        <:col :let={row} label="Cost" sort={:cost} align="right" class="is-num">
          {money(row.cost)}
        </:col>
        <:col label="Note">…</:col>
      </.live_component>

  A `:col` carries `label`; `sort` (a key read with `Map.get/2`, or a function
  of the row; omit it and the column does not sort); `field` (the column's name
  for `sort={{field, dir}}`, defaulting to an atom `sort`, required with a
  function `sort`); `align`
  (`"right"` or `"center"`); and `class`. Optional `width` and `min_width`
  set the initial and minimum column widths in pixels; `grow` lets a column
  share spare space. Give rich cells enough room for their complete readout.

  `row_drill` is a function from a row to an href or `nil`. The first column's
  cell becomes the anchor, so the identity cell is a real link (ADR-0064), and
  a column whose content links elsewhere should not be first. Build hrefs with
  `IxwayWeb.Drill`.

  `row_patch: true` patches an inspector on the current page; `row_focus` names
  an optional focus target on selection. Other entity links navigate normally.

  `row_event` opens a row with a LiveView event instead of an href: a function
  from a row to `{event, params}` (a string and a map) or `nil` for a row that
  does not open. `row_target` is the event's `phx-target`, such as a
  LiveComponent's `@myself`; without it the LiveView receives the event.

      row_event={&{"edit_judge", %{"name" => &1.name}}}
      row_target={@myself}

  The first column's cell becomes a button pushing that event, and a click on
  the row or Enter on its active cell pushes the same event from the browser,
  so the handler sees exactly what a click on the button sends. A table takes
  `row_drill` or `row_event`, not both.

  `row_class` is a function from a row to classes for every cell of that row;
  `row_current` is a predicate marking the row the page has selected
  (`aria-current="true"` on its identity cell and the `ix-row-current` wash).
  Masu draws its rows in the browser and has no row attribute, so the classes
  ride on each cell's value and `assets/css/ui_engines.css` styles the row
  through `:has()`. Row-level classes there are `ix-row-current` and
  `ix-row-muted` (retired or unlabeled rows); anything else applies to the
  cells themselves.

  A `:col` may also take `pinned` (`:start` or `:end`) to keep it in view
  while the others scroll sideways, as an Actions column at the end does.
  A column with `hidden` starts out of view and can be restored in Columns.

  Masu owns header sort cycling, multi-column order, typed filters, search,
  sizing, pinning and column arrangement. A column's optional `value`
  function supplies its raw value independently of its rendered content;
  `type`, `filterable` and `searchable` refine the engine's defaults.
  These controls refine the admitted result population, not the page's
  report totals or authorization. Exports and writes are never enabled here.

  Masu redraws cells only for new rows. The adapter therefore treats a change
  in what `row_drill`, `row_event`, `row_class` or `row_current` give over
  the same rows (links that carry a page filter) as a new population, and
  callers need no `page_key` for it. Other cell content that reads page
  assigns rather than the row does not count: put that state in the rows.

  A `:col` slot captures the assigns of the template it is written in, and
  the grid keeps its slots in its state. On a page with large assigns
  (session detail), render the table from a small function component that
  receives only what its cells read; otherwise the grid's state grows with
  the page's and every diff carries it.

  Unknowns (`nil`) sort last in both directions, and the sort is stable.
  Tables default to 25-row pages over that full ordering. Detail panels can
  pass `page_size={5}` or `page_size={10}` for a shorter initial page.
  A table is as tall
  as the rows it shows (a page, or every row with `paginate={false}`), so
  the page scrolls past it, never the table inside the page; an unpaginated
  table's caller bounds its rows. Sorting and
  replacement results return to the first page; the summary population is
  unchanged. Live metric tables may provide a non-nil `page_key` identifying
  the result population: metric refreshes keep the current page until that key
  changes. Sorting still resets it. Pager events stay inside the component.
  A paginated table in source order can open at a `focus_id` already present
  in its rows. The link opens the corresponding page of the default view.
  """

  use IxwayWeb, :live_component

  @page_sizes [5, 10, 25, 50, 100]
  @standard_page_sizes [25, 50, 100]

  @impl true
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         row_drill: nil,
         row_patch: false,
         row_focus: nil,
         focus_id: nil,
         row_event: nil,
         row_target: nil,
         row_class: nil,
         row_current: nil,
         paginate: true,
         sort: nil,
         generation: 0,
         label: nil,
         row_height: 48,
         filters: true,
         searchable: true,
         initialized: false
       )}

  @impl true
  # A row opened through `row_event` (`row_activation/1`): the browser pushes
  # the row's event, as a click on its first cell's button does.
  def update(%{activated: js}, socket) when is_binary(js),
    do: {:ok, push_event(socket, "ix:row-event", %{id: socket.assigns.id, js: js})}

  def update(assigns, socket) do
    if assigns[:row_drill] && assigns[:row_event] do
      raise ArgumentError, "DataTable #{assigns.id}: give row_drill or row_event, not both"
    end

    population =
      {assigns[:page_key] || assigns.rows, rendered(Map.merge(socket.assigns, assigns))}

    changed? =
      socket.assigns.initialized and
        (socket.assigns.population != population or socket.assigns.focus_id != assigns[:focus_id])

    if changed?, do: IxwayWeb.TableView.reset_page(assigns.id)
    socket = if changed?, do: update(socket, :generation, &(&1 + 1)), else: socket
    compact? = assigns[:page_size] in [5, 10]
    page_sizes = if compact?, do: @page_sizes, else: @standard_page_sizes

    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:per_page, fn -> Map.get(assigns, :page_size, 25) end)
     |> assign(
       population: population,
       initialized: true,
       page_sizes: page_sizes,
       compact?: compact?
     )}
  end

  @impl true
  def handle_event("page_size", %{"per_page" => value}, socket) do
    case Enum.find(socket.assigns.page_sizes, &(Integer.to_string(&1) == value)) do
      nil ->
        {:noreply, socket}

      size ->
        IxwayWeb.TableView.reset_page(socket.assigns.id)
        {:noreply, socket |> assign(:per_page, size) |> update(:generation, &(&1 + 1))}
    end
  end

  def handle_event("page_size", _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :columns, Enum.with_index(assigns.col))

    ~H"""
    <%!-- The hook name must be a literal: Phoenix qualifies a colocated hook's
         `.Name` only in a static attribute. It acts only on its own table's
         `ix:row-event`, so tables without `row_event` carry it idly. --%>
    <div id={@id} phx-hook=".RowEvent">
      <script :type={Phoenix.LiveView.ColocatedHook} name=".RowEvent">
        // The row's own event, pushed as its first cell's button does.
        export default {
          mounted() {
            this.handleEvent("ix:row-event", ({id, js}) => {
              if (id === this.el.id) this.js().exec(js)
            })
          }
        }
      </script>
      <.grid
        grid_id={grid_id(assigns)}
        id={@id}
        rows={@rows}
        row_id={@row_id}
        initial_view={focus_view(assigns)}
        activate={row_activation(assigns)}
        sort={grid_sort(@sort)}
        paginate={@paginate}
        per_page={@per_page}
        row_height={@row_height}
        compact?={@compact?}
        searchable={@searchable}
        filters={@filters}
        label={@label || String.replace(@id, "-", " ")}
        columns={@columns}
        row_drill={@row_drill}
        row_event={@row_event}
        row_target={@row_target}
        row_class={@row_class}
        row_current={@row_current}
        row_patch={@row_patch}
        row_focus={@row_focus}
      />
      <form
        :if={@paginate and (not @compact? or length(@rows) > 5)}
        id={@id <> "-pager-size-form"}
        phx-change="page_size"
        phx-target={@myself}
        class="flex items-center gap-2 px-3 py-2 text-sm"
      >
        <label for={@id <> "-pager-size"}>Rows</label>
        <IxwayWeb.CoreComponents.native_picker
          id={@id <> "-pager-size"}
          name="per_page"
          class="select select-sm w-20"
        >
          <option :for={size <- @page_sizes} value={size} selected={size == @per_page}>
            {size}
          </option>
        </IxwayWeb.CoreComponents.native_picker>
      </form>
    </div>
    """
  end

  # The grid, from only what its cells read. A `:col` slot's closure captures
  # the assigns of the template it is written in; written in `render/1` it
  # would capture this component's socket and `__changed__`, which keeps the
  # previous render's assigns. Masu keeps its slots, so each update would
  # chain the one before it: unbounded state that a copy (a message,
  # `:sys.get_state`) must flatten. This component's assigns are its attributes.
  defp grid(assigns) do
    ~H"""
    <Masu.Components.data_grid
      id={@grid_id}
      rows={@rows}
      row_id={@row_id}
      view={@initial_view}
      on_row_activate={@activate}
      range_select={is_nil(@row_drill) and is_nil(@row_event)}
      sort={@sort}
      paging={if @paginate, do: :pages, else: :scroll}
      page_size={@per_page}
      views={IxwayWeb.TableView}
      views_key={@id}
      user={%{id: "page"}}
      height="auto"
      max_height={max_height(assigns)}
      row_height={@row_height}
      density={if @compact?, do: :compact, else: :normal}
      columns_menu
      searchable={@searchable}
      filter_bar={@filters}
      header_filters={@filters}
      class="ix-data-table"
      label={@label}
      messages={%{"pages" => "Pages for #{@label}"}}
    >
      <:col
        :let={row}
        :for={{col, index} <- @columns}
        key={column_key(col, index)}
        label={col.label}
        field={column_field(col)}
        value={column_value(col)}
        type={col[:type] || :auto}
        sortable={not is_nil(col[:sort])}
        filterable={@filters and Map.get(col, :filterable, value_column?(col))}
        searchable={Map.get(col, :searchable, value_column?(col))}
        width={col[:width] || if(index == 0, do: 240, else: 160)}
        min_width={col[:min_width]}
        grow={Map.get(col, :grow, index == 0)}
        align={alignment(col[:align])}
        hidden={Map.get(col, :hidden, false)}
        pinned={col[:pinned]}
      >
        <.cell_value
          id={index == 0 && "#{@id}-row-#{@row_id.(row)}"}
          class={[col[:class], row_classes(@row_class, @row_current, row)]}
          current={index == 0 and current?(@row_current, row)}
          href={index == 0 && drill_href(@row_drill, row)}
          push={index == 0 && row_push(@row_event, @row_target, row)}
          patch={@row_patch}
          focus={@row_focus}
        >
          {render_slot(col, row)}
        </.cell_value>
      </:col>
    </Masu.Components.data_grid>
    """
  end

  # A table is as tall as the rows it shows, so the page scrolls past it and
  # the table never scrolls inside the page. A paginated table shows a page;
  # an unpaginated one shows every row, and its page bounds them (a server
  # pager or a short list). Masu's grid takes the height of its rows up to
  # this. The two spare rows hold the header, the borders and a sideways
  # scrollbar.
  defp max_height(%{paginate: true, per_page: per_page, row_height: row_height}),
    do: "#{(per_page + 2) * row_height}px"

  defp max_height(%{rows: rows, row_height: row_height}),
    do: "#{(max(length(rows), 3) + 2) * row_height}px"

  attr :id, :any, required: true
  attr :class, :any, required: true
  attr :current, :boolean, required: true
  attr :href, :any, required: true
  attr :push, :any, required: true
  attr :patch, :boolean, required: true
  attr :focus, :any, required: true
  slot :inner_block, required: true

  # A cell's value. The first column's is the row's identity: the link of an
  # href drill, or the button of a row event.
  defp cell_value(assigns) do
    ~H"""
    <span id={@id} class={["ix-grid-value", @class]} aria-current={@current && "true"}>
      <.link
        :if={@href}
        navigate={if !@patch, do: @href}
        patch={if @patch, do: @href}
        phx-click={if @focus, do: JS.focus(to: @focus)}
        data-row-link
        class="link link-hover"
      >
        {render_slot(@inner_block)}
      </.link>
      <button
        :if={!@href && @push}
        type="button"
        phx-click={@push}
        data-row-link
        class="link link-hover max-w-full truncate text-start"
      >
        {render_slot(@inner_block)}
      </button>
      <span :if={!@href && !@push} class="contents">{render_slot(@inner_block)}</span>
    </span>
    """
  end

  @doc """
  A backend-paged LiveView stream. The page owns its query, order and
  pagination; stream rows keep their identities and action controls.
  This is the native member of the table family: Masu requires a materialized
  page or a controlled source, while a LiveStream intentionally retains neither.
  """
  attr :id, :string, required: true
  attr :rows, :any, required: true

  slot :col, required: true do
    attr :label, :string
  end

  slot :action

  @spec stream_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def stream_table(assigns) do
    ~H"""
    <%!-- sort: none — the page owns the backend-paged stream's query and ordering. --%>
    <%!-- drill: none — each streamed row supplies its own checked action or subject link. --%>
    <table class="table table-zebra" data-pagination="server">
      <thead>
        <tr>
          <th :for={col <- @col} scope="col">{col[:label]}</th>
          <th :if={@action != []} scope="col"><span class="sr-only">Actions</span></th>
        </tr>
      </thead>
      <tbody id={@id} phx-update="stream">
        <tr :for={{id, row} <- @rows} id={id}>
          <td :for={col <- @col}>{render_slot(col, row)}</td>
          <td :if={@action != []} class="w-0 font-semibold">
            <div class="flex gap-4">{render_slot(@action, row)}</div>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  @doc """
  A projected query value for sorting and filtering, before cell formatting.
  Presenter money arrives as decimal strings; keep its precision rather
  than sorting the string or converting it to floating point.
  """
  @spec query_value(value :: term(), type :: atom()) :: term()
  def query_value(value, :decimal) when is_binary(value) do
    case Decimal.parse(value) do
      {number, ""} -> number
      _ -> nil
    end
  end

  def query_value(value, :integer) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> nil
    end
  end

  def query_value(value, :timestamp) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _ -> value
    end
  end

  def query_value(value, _type), do: value

  defp grid_id(assigns), do: "#{assigns.id}-grid-#{assigns.generation}"

  defp focus_view(%{focus_id: id, paginate: true, sort: nil} = assigns) when is_binary(id) do
    last = IxwayWeb.TableView.last(assigns.id, nil) || %{}

    # A reader's sort or filter can put the identified row anywhere. Preserve
    # that view when opening an inspector whose row is outside it.
    case Enum.find_index(assigns.rows, &(assigns.row_id.(&1) == id)) do
      nil ->
        nil

      index
      when not is_map_key(last, "sort") and not is_map_key(last, "q") and
             not is_map_key(last, "filter") ->
        Map.put_new(last, "page", Integer.to_string(div(index, assigns.per_page) + 1))

      _ ->
        nil
    end
  end

  defp focus_view(_assigns), do: nil

  # What the row functions render, hashed. Masu sends a row's cells again only
  # when the rows change, so a new drill href, event or row state over the
  # same rows (a page filter that changes links, not rows) would keep the old
  # cells. A change here is a new population: a new grid, whose reader's
  # sort, filters and layout come back from `IxwayWeb.TableView`.
  defp rendered(%{rows: rows} = assigns) do
    %{row_drill: drill, row_event: event, row_target: target} = assigns

    cells =
      Enum.map(rows, fn row ->
        {drill_href(drill, row), row_push(event, target, row),
         row_classes(assigns.row_class, assigns.row_current, row)}
      end)

    :erlang.phash2({assigns.row_patch, cells})
  end

  defp grid_sort({field, direction}), do: [{to_string(field), direction}]
  defp grid_sort(_), do: []
  defp column_key(%{field: field}, _index), do: to_string(field)

  defp column_key(%{sort: field}, _index) when is_atom(field) and not is_nil(field),
    do: to_string(field)

  defp column_key(_col, index), do: "column-#{index}"
  defp column_field(%{sort: field}) when is_atom(field) and not is_nil(field), do: field
  defp column_field(%{field: field}), do: field
  defp column_field(_), do: nil
  defp column_value(%{value: value}) when is_function(value, 1), do: value
  defp column_value(%{sort: field}) when is_atom(field) and not is_nil(field), do: nil
  defp column_value(%{sort: value}) when is_function(value, 1), do: value
  defp column_value(%{field: field}) when not is_nil(field), do: nil
  defp column_value(_), do: fn _row -> nil end
  defp value_column?(col), do: Enum.any?([:sort, :field, :value], &(not is_nil(col[&1])))
  defp alignment("right"), do: :end
  defp alignment("center"), do: :center
  defp alignment(_), do: :start
  defp drill_href(nil, _row), do: nil
  defp drill_href(fun, row), do: fun.(row)

  defp row_classes(nil, current, row), do: current_class(current, row)
  defp row_classes(fun, current, row), do: [fun.(row), current_class(current, row)]
  defp current_class(current, row), do: current?(current, row) && "ix-row-current"
  defp current?(nil, _row), do: false
  defp current?(fun, row), do: fun.(row) == true

  defp row_push(nil, _target, _row), do: nil

  defp row_push(fun, target, row) do
    case fun.(row) do
      {event, params} when is_binary(event) and is_map(params) ->
        JS.push(event, push_opts(params, target))

      nil ->
        nil
    end
  end

  defp push_opts(params, nil), do: [value: params]
  defp push_opts(params, target), do: [value: params, target: target]

  # Masu runs this in the LiveView's process, inside its own event. An href
  # drill is followed by the grid; a row event goes back to the browser
  # (`update/2`), which pushes it to its target as the row's button would.
  defp row_activation(%{row_drill: drill, row_patch: patch}) when is_function(drill, 1) do
    fn %{row: row} ->
      case drill.(row) do
        href when is_binary(href) -> {if(patch, do: :patch, else: :navigate), href}
        _ -> :ok
      end
    end
  end

  defp row_activation(%{row_event: event, row_target: target, myself: myself})
       when is_function(event, 1) do
    fn %{row: row} ->
      case row_push(event, target, row) do
        nil -> :ok
        js -> send_update(myself, activated: JSON.encode!(js))
      end
    end
  end

  defp row_activation(_assigns), do: nil
end
