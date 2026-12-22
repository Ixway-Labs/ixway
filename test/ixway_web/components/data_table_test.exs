defmodule IxwayWeb.DataTableTest do
  use IxwayWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  defmodule Host do
    use Phoenix.LiveView

    def mount(_params, %{"rows" => rows} = session, socket),
      do:
        {:ok,
         assign(socket,
           rows: rows,
           sort: session["sort"],
           query: session["query"],
           paginate: Map.get(session, "paginate", true),
           page_key: session["page_key"]
         )}

    def handle_event("replace", _params, socket),
      do: {:noreply, Phoenix.Component.assign(socket, :rows, Enum.take(socket.assigns.rows, 27))}

    def handle_event("refresh", _params, socket),
      do:
        {:noreply,
         Phoenix.Component.update(socket, :rows, fn rows ->
           Enum.map(rows, &Map.update!(&1, :cost, fn cost -> cost + 1 end))
         end)}

    def handle_event("population", _params, socket),
      do: {:noreply, Phoenix.Component.assign(socket, :page_key, "another-population")}

    def render(assigns) do
      ~H"""
      <.live_component
        :if={is_nil(@query)}
        module={IxwayWeb.DataTable}
        id="t"
        label="Backend costs"
        rows={@rows}
        row_id={& &1.id}
        row_drill={&"/backends/#{&1.id}"}
        sort={@sort}
        paginate={@paginate}
        page_key={@page_key}
      >
        <:col :let={r} label="Name" sort={:name}>{r.name}</:col>
        <:col :let={r} label="Cost" sort={:cost} align="right">{r.cost}</:col>
        <:col :let={r} label="Note">{r.id}</:col>
      </.live_component>
      <IxwayWeb.Charts.table :if={@query} id="t" rows={@query.rows} columns={@query.columns} />
      <button id="refresh-metrics" phx-click="refresh">Refresh metrics</button>
      <button id="replace-population" phx-click="population">Replace population</button>
      <button id="replace-rows" phx-click="replace">Replace rows</button>
      """
    end
  end

  defmodule Opener do
    use Phoenix.LiveComponent

    def update(assigns, socket),
      do:
        {:ok,
         socket
         |> Phoenix.Component.assign(assigns)
         |> Phoenix.Component.assign_new(:opened, fn -> nil end)}

    def handle_event("open_row", %{"id" => id}, socket),
      do: {:noreply, Phoenix.Component.assign(socket, :opened, id)}

    def render(assigns) do
      ~H"""
      <div id={@id}>
        <p id="component-opened">{@opened}</p>
        <.live_component
          module={IxwayWeb.DataTable}
          id="events"
          rows={@rows}
          row_id={& &1.id}
          row_event={&if(&1.id != "c", do: {"open_row", %{"id" => &1.id}})}
          row_target={@myself}
          row_class={&if(&1.retired?, do: "ix-row-muted")}
          row_current={& &1.current?}
        >
          <:col :let={r} label="Name" sort={:name}>{r.name}</:col>
          <:col :let={r} label="Actions" pinned={:end}>
            <button id={"action-" <> r.id} type="button">Act</button>
          </:col>
        </.live_component>
      </div>
      """
    end
  end

  defmodule EventHost do
    use Phoenix.LiveView

    def mount(_params, %{"rows" => rows}, socket),
      do: {:ok, Phoenix.Component.assign(socket, rows: rows, opened: nil)}

    def handle_event("open_row", %{"id" => id}, socket),
      do: {:noreply, Phoenix.Component.assign(socket, :opened, id)}

    def render(assigns) do
      ~H"""
      <p id="view-opened">{@opened}</p>
      <.live_component
        module={IxwayWeb.DataTable}
        id="view-events"
        rows={@rows}
        row_id={& &1.id}
        row_event={&{"open_row", %{"id" => &1.id}}}
      >
        <:col :let={r} label="Name" sort={:name}>{r.name}</:col>
      </.live_component>
      <.live_component module={Opener} id="opener" rows={@rows} />
      """
    end
  end

  defmodule WindowHost do
    use Phoenix.LiveView

    def mount(_params, session, socket),
      do:
        {:ok,
         Phoenix.Component.assign(socket,
           rows: session["rows"],
           window: "week",
           page_key: session["page_key"]
         )}

    def handle_event("rerender", _params, socket),
      do: {:noreply, Phoenix.Component.assign(socket, :rows, Enum.map(socket.assigns.rows, & &1))}

    def handle_event("month", _params, socket),
      do: {:noreply, Phoenix.Component.assign(socket, :window, "month")}

    def render(assigns) do
      ~H"""
      <.live_component
        module={IxwayWeb.DataTable}
        id="t"
        rows={@rows}
        row_id={& &1.id}
        row_drill={&"/backends/#{&1.id}?window=#{@window}"}
        row_current={&(@window == "month" and &1.id == "n30")}
        page_key={@page_key}
      >
        <:col :let={r} label="Name" sort={:name}>{r.name}</:col>
        <:col :let={r} label="Cost" sort={:cost}>{r.cost}</:col>
      </.live_component>
      <button id="month" phx-click="month">Month</button>
      <button id="rerender" phx-click="rerender">Render again</button>
      """
    end
  end

  @rows [
    %{id: "a", name: "alpha", cost: 3},
    %{id: "b", name: "bravo", cost: nil},
    %{id: "c", name: "charlie", cost: 1},
    %{id: "d", name: "delta", cost: 2}
  ]

  defp grid(view),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#t [data-masu]")
      |> LazyHTML.attribute("id")
      |> hd()

  defp config(view),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#t [data-masu]")
      |> LazyHTML.attribute("data-masu")
      |> hd()
      |> Jason.decode!()

  defp order(view) do
    conf = config(view)

    Masu.Test.ids(view, grid(view),
      from: conf["page"] * conf["pageSize"],
      count: if(conf["paging"] == "pages", do: conf["pageSize"], else: 100)
    )
  end

  # Masu keeps the grid's slots. Written in DataTable's own render, their
  # closures captured its socket and __changed__ (the previous render's
  # assigns), so updates nested renders inside one another: state that a copy
  # (a message, `:sys.get_state`) must flatten reached gigabytes on live pages
  # and CI runners died. This host flattened to 7-16M words that way; built
  # from a function component it stays near 1.9M across refreshes.
  test "re-renders do not nest the table's state", %{conn: conn} do
    rows = for i <- 1..30, do: %{id: "r#{i}", name: "row #{i}", cost: i}
    view = mount_table(conn, %{"rows" => rows})
    flat = fn -> :erts_debug.flat_size(:sys.get_state(view.pid)) end

    for _ <- 1..12, do: view |> element("#refresh-metrics") |> render_click()

    assert flat.() < 4_000_000
  end

  defp mount_table(conn, session \\ %{}) do
    {:ok, view, _} =
      live_isolated(conn, Host, session: Map.merge(%{"rows" => @rows, "sort" => nil}, session))

    view
  end

  test "activating an admitted row follows its existing drill and refuses an invented row", %{
    conn: conn
  } do
    view = mount_table(conn)
    assert Masu.Test.activate_row(view, grid(view), "invented") == {:error, :refused}
    assert Masu.Test.activate_row(view, grid(view), "a") == {:navigate, "/backends/a"}
  end

  test "initial sort applies and aria-sort marks the column", %{conn: conn} do
    view = mount_table(conn, %{"sort" => {:cost, :desc}})
    assert order(view) == ~w(a d c b)
    assert has_element?(view, "[role=columnheader][data-key=cost][aria-sort=descending]")
    assert has_element?(view, "[role=columnheader][data-key=name][aria-sort=none]")
  end

  test "header clicks toggle direction, nils stay last both ways", %{conn: conn} do
    view = mount_table(conn)
    assert order(view) == ~w(a b c d)

    Masu.Test.sort(view, grid(view), {"cost", :desc})
    assert order(view) == ~w(a d c b)

    Masu.Test.sort(view, grid(view), {"cost", :asc})
    assert order(view) == ~w(c d a b)
    assert config(view)["query"]["sorts"] == [%{"key" => "cost", "dir" => "asc"}]

    Masu.Test.sort(view, grid(view), {"name", :asc})
    assert order(view) == ~w(a b c d)
  end

  test "unsortable columns have no button and no aria-sort", %{conn: conn} do
    view = mount_table(conn)
    refute has_element?(view, "[data-key=column-2][aria-sort]")
    assert has_element?(view, "[data-key=column-2]:not(.masu-sortable)", "Note")
  end

  test "default paging sorts the full population, targets the component and resets", %{conn: conn} do
    rows =
      for n <- 1..61, do: %{id: "n#{n}", name: String.pad_leading(to_string(n), 2, "0"), cost: n}

    rows = rows ++ [%{id: "unknown", name: "unknown", cost: nil}]
    view = mount_table(conn, %{"rows" => rows, "sort" => {:cost, :desc}, "paginate" => true})

    assert order(view) == Enum.map(61..37//-1, &"n#{&1}")
    assert has_element?(view, ~s(#t nav[aria-label="Pages for Backend costs"]))
    assert has_element?(view, "#t .masu-pager-range", "1–25 of 62")
    assert has_element?(view, "#t .masu-pager-previous[disabled]")

    Masu.Test.page(view, grid(view), 2)
    assert order(view) == Enum.map(36..12//-1, &"n#{&1}")
    assert has_element?(view, "#t .masu-pager-range", "26–50 of 62")

    Masu.Test.sort(view, grid(view), {"name", :asc})
    assert order(view) == Enum.map(1..25, &"n#{&1}")
    assert has_element?(view, "#t .masu-pager-form input[value=\"1\"]")

    view |> form("#t-pager-size-form", %{"per_page" => "50"}) |> render_change()
    assert length(order(view)) == 50
    Masu.Test.page(view, grid(view), 2)
    assert order(view) == Enum.map(51..61, &"n#{&1}") ++ ["unknown"]

    view |> element("#replace-rows") |> render_click()
    assert has_element?(view, "#t .masu-pager-range", "1–27 of 27")
    assert order(view) == Enum.map(1..27, &"n#{&1}")
  end

  test "live metric refreshes keep the reader's page when a population key is supplied", %{
    conn: conn
  } do
    rows = for n <- 1..60, do: %{id: "n#{n}", name: "row #{n}", cost: n}
    view = mount_table(conn, %{"rows" => rows, "page_key" => "pool-members"})
    Masu.Test.page(view, grid(view), 2)
    view |> element("#refresh-metrics") |> render_click()
    assert has_element?(view, "#t .masu-pager-range", "26–50 of 60")
    assert Enum.at(Masu.Test.rows(view, grid(view), from: 25, count: 1), 0)["cost"] == "27"
    view |> element("#replace-population") |> render_click()
    assert has_element?(view, "#t .masu-pager-range", "1–25 of 60")
  end

  test "pagination can be disabled for separately paged results", %{conn: conn} do
    rows = for n <- 1..26, do: %{id: "n#{n}", name: "row #{n}", cost: n}
    view = mount_table(conn, %{"rows" => rows, "paginate" => false})
    assert length(order(view)) == 26
    refute has_element?(view, "#t .masu-pager")
  end

  # A grid capped below its rows scrolls inside the page, and Masu's grid keeps
  # the wheel there. Every shown row, the header, the grid's two border pixels
  # and a sideways scrollbar fit under the cap, so the page scrolls instead.
  test "a table is as tall as the rows it shows, so the page scrolls past it", %{conn: conn} do
    fits = fn view, rows ->
      %{"autoHeight" => cap, "rowHeight" => row_height} = config(view)
      [px] = Regex.run(~r/^(\d+)px$/, cap, capture: :all_but_first)
      assert String.to_integer(px) >= (rows + 1) * row_height + 2 + 17
    end

    rows = for n <- 1..120, do: %{id: "n#{n}", name: "row #{n}", cost: n}
    view = mount_table(conn, %{"rows" => rows})
    fits.(view, 25)
    view |> form("#t-pager-size-form", %{"per_page" => "100"}) |> render_change()
    fits.(view, 100)

    view = mount_table(conn, %{"rows" => Enum.take(rows, 40), "paginate" => false})
    fits.(view, 40)
  end

  test "the first cell drills through the supplied href", %{conn: conn} do
    view = mount_table(conn)
    assert has_element?(view, ~s(#t-row-a a[href="/backends/a"]), "alpha")
  end

  test "typed filters and search refine raw values without admitting invented rows", %{conn: conn} do
    view = mount_table(conn)
    id = grid(view)
    Masu.Test.filter(view, id, [{:cost, :gte, 2}])
    assert order(view) == ~w(a d)
    Masu.Test.search(view, id, "alpha")
    assert order(view) == ~w(a)
    assert Masu.Test.total(view, id) == 1
    Masu.Test.search(view, id, "invented")
    assert order(view) == []
    Masu.Test.search(view, id, "")
    Masu.Test.filter(view, id, [{:cost, :is_nil}])
    assert order(view) == ~w(b)
  end

  test "multi-column order and temporary layout survive row updates", %{conn: conn} do
    rows = [%{id: "a", name: "same", cost: 3}, %{id: "b", name: "same", cost: 1}]
    view = mount_table(conn, %{"rows" => rows, "page_key" => "same-population"})
    id = grid(view)
    Masu.Test.sort(view, id, [{:name, :asc}, {:cost, :asc}])
    assert order(view) == ~w(b a)

    Masu.Test.layout(view, id,
      hidden: ["column-2"],
      pinned: %{name: :start},
      widths: %{cost: 210}
    )

    layout = Masu.Test.view(view, id)
    view |> element("#refresh-metrics") |> render_click()
    assert grid(view) == id
    assert Masu.Test.view(view, id) == layout
    assert order(view) == ~w(b a)
    assert Masu.Test.columns(view, id) == ["Name", "Cost"]
  end

  test "money filters and sorting preserve decimal precision and unknowns", %{conn: conn} do
    rows = [
      %{id: "larger", name: "larger", cost: Decimal.new("9007199254740993.02")},
      %{id: "unknown", name: "unknown", cost: nil},
      %{id: "smaller", name: "smaller", cost: Decimal.new("9007199254740993.01")}
    ]

    view = mount_table(conn, %{"rows" => rows, "sort" => {:cost, :asc}})
    assert order(view) == ~w(smaller larger unknown)
    Masu.Test.filter(view, grid(view), [{:cost, :gte, "9007199254740993.02"}])
    assert order(view) == ["larger"]
  end

  test "query tables normalize presented money, counts and UTC timestamps before querying", %{
    conn: conn
  } do
    query = %{
      columns: [
        %{name: "spend", kind: :measure, type: :decimal, unit: :usd},
        %{name: "calls", kind: :measure, type: :integer, unit: :count},
        %{name: "at", kind: :time, type: :timestamp, unit: nil}
      ],
      rows: [
        %{"spend" => "9.01", "calls" => "2", "at" => "2026-11-01T00:00:00Z"},
        %{"spend" => "12.005", "calls" => "10", "at" => "2026-11-02T00:00:00Z"},
        %{"spend" => nil, "calls" => nil, "at" => nil}
      ]
    }

    view = mount_table(conn, %{"query" => query})
    id = grid(view)
    Masu.Test.sort(view, id, {:spend, :desc})
    assert order(view) == [1, 0, 2]
    Masu.Test.filter(view, id, [{:spend, :gte, "10"}])
    assert order(view) == [1]
    Masu.Test.filter(view, id, [{:calls, :gte, 3}])
    assert order(view) == [1]
    Masu.Test.filter(view, id, [{:at, :gte, "2026-11-02T00:00:00Z"}])
    assert order(view) == [1]
  end

  @event_rows [
    %{id: "a", name: "alpha", retired?: false, current?: false},
    %{id: "b", name: "bravo", retired?: true, current?: true},
    %{id: "c", name: "charlie", retired?: false, current?: false}
  ]

  defp mount_events(conn) do
    {:ok, view, _} = live_isolated(conn, EventHost, session: %{"rows" => @event_rows})
    view
  end

  defp grid_config(view, outer),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{outer} [data-masu]")
      |> LazyHTML.attribute("data-masu")
      |> hd()
      |> Jason.decode!()

  test "row_event opens a row through the event its first cell's button pushes", %{conn: conn} do
    view = mount_events(conn)
    grid = IxwayWeb.GridHelpers.grid_id(view, "view-events")

    # Rows that open by an event keep single-cell selection, as drill rows do.
    assert grid_config(view, "view-events")["activates"] == true
    assert grid_config(view, "view-events")["rangeSelect"] == false
    # The colocated hook is addressed by its qualified name; a bare ".RowEvent"
    # reaches the browser unregistered ("unknown hook").
    assert has_element?(view, ~s(#view-events[phx-hook="IxwayWeb.DataTable.RowEvent"]))

    view |> element("#view-events-row-b button[data-row-link]", "bravo") |> render_click()
    assert has_element?(view, "#view-opened", "b")

    # A click on the row or Enter: Masu answers in the LiveView, and the
    # browser is told to push the same event to the same target.
    assert Masu.Test.activate_row(view, grid, "a") == :ok
    assert_push_event(view, "ix:row-event", %{id: "view-events", js: js})

    assert [["push", %{"event" => "open_row", "value" => %{"id" => "a"}} = push]] =
             Jason.decode!(js)

    refute Map.has_key?(push, "target")
    assert Masu.Test.activate_row(view, grid, "invented") == {:error, :refused}
  end

  test "row_event reaches a LiveComponent target, and a nil event leaves the row closed", %{
    conn: conn
  } do
    view = mount_events(conn)
    grid = IxwayWeb.GridHelpers.grid_id(view, "events")

    view |> element("#events-row-a button[data-row-link]", "alpha") |> render_click()
    assert has_element?(view, "#component-opened", "a")
    refute has_element?(view, "#view-opened", "a")

    assert Masu.Test.activate_row(view, grid, "b") == :ok
    assert_push_event(view, "ix:row-event", %{id: "events", js: js})
    assert [["push", %{"event" => "open_row", "target" => target}]] = Jason.decode!(js)
    assert is_integer(target)

    # A row whose function gives nil has no button and pushes nothing.
    refute has_element?(view, "#events-row-c button[data-row-link]")
    assert has_element?(view, "#events-row-c", "charlie")
    assert Masu.Test.activate_row(view, grid, "c") == :ok
    refute_push_event(view, "ix:row-event", %{id: "events"})
  end

  test "row_class and row_current mark every cell of their row", %{conn: conn} do
    view = mount_events(conn)

    assert has_element?(view, "#events-row-b.ix-row-current.ix-row-muted[aria-current=true]")
    refute has_element?(view, "#events-row-a.ix-row-current")
    refute has_element?(view, "#events-row-a[aria-current]")
    refute has_element?(view, "#events-row-a.ix-row-muted")

    # Every cell of the row carries the classes, so `:has()` finds the row
    # whichever columns a reader hides; only the identity cell is current.
    html = view |> element("#events") |> render() |> LazyHTML.from_fragment()
    assert html |> LazyHTML.query(".masu-cell .ix-row-muted") |> Enum.count() == 2
    assert html |> LazyHTML.query("[aria-current]") |> Enum.count() == 1
    assert has_element?(view, "#events .ix-row-muted #action-b")
  end

  test "a column can be pinned to an edge", %{conn: conn} do
    view = mount_events(conn)
    columns = grid_config(view, "events")["columns"]

    assert [%{"label" => "Name", "pinned" => nil}, %{"label" => "Actions", "pinned" => "end"}] =
             Enum.map(columns, &Map.take(&1, ["label", "pinned"]))
  end

  test "a table refuses both a drill and a row event" do
    assert_raise ArgumentError, ~r/row_drill or row_event/, fn ->
      IxwayWeb.DataTable.update(
        %{id: "both", rows: [], row_drill: &"/x/#{&1}", row_event: &{"x", %{"id" => &1}}},
        %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, initialized: false}}
      )
    end
  end

  for page_key <- [nil, "same-population"] do
    test "a drill that changes over the same rows renders its new href (page_key #{inspect(page_key)})",
         %{conn: conn} do
      rows = for n <- 1..30, do: %{id: "n#{n}", name: "row #{n}", cost: n}

      {:ok, view, _} =
        live_isolated(conn, WindowHost,
          session: %{"rows" => rows, "page_key" => unquote(page_key)}
        )

      Masu.Test.sort(view, grid(view), {"cost", :desc})
      assert has_element?(view, ~s(#t-row-n1 a[href="/backends/n1?window=week"]))
      refute has_element?(view, ".ix-row-current")
      before = grid(view)

      view |> element("#month") |> render_click()

      assert has_element?(view, ~s(#t-row-n30 a[href="/backends/n30?window=month"]))
      refute has_element?(view, ~s(a[href$="window=week"]))

      # Row state that reads the page, not the row, follows it too.
      assert has_element?(view, "#t-row-n30.ix-row-current[aria-current=true]")

      # The reader's sort survives the new grid.
      assert grid(view) != before
      assert config(view)["query"]["sorts"] == [%{"key" => "cost", "dir" => "desc"}]
      assert order(view) == Enum.map(30..6//-1, &"n#{&1}")

      # Activation reads the new drill too (and navigates away).
      assert Masu.Test.activate_row(view, grid(view), "n2") ==
               {:navigate, "/backends/n2?window=month"}
    end
  end

  test "a render with the same rows and links keeps the reader's grid and page", %{conn: conn} do
    rows = for n <- 1..30, do: %{id: "n#{n}", name: "row #{n}", cost: n}
    {:ok, view, _} = live_isolated(conn, WindowHost, session: %{"rows" => rows})
    before = grid(view)
    Masu.Test.page(view, before, 2)

    view |> element("#rerender") |> render_click()

    assert grid(view) == before
    assert has_element?(view, "#t .masu-pager-range", "26–30 of 30")
  end
end
