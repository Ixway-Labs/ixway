defmodule IxwayWeb.SpendMapComponentsTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Org
  alias Ixway.Org.{Gate, SpendMap}
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus

  defmodule Host do
    use Phoenix.LiveView

    alias Ixway.Org.Gate
    alias IxwayWeb.{Pagination, SpendMapComponents}

    def mount(_params, session, socket) do
      {:ok,
       assign(socket,
         map: session["map"],
         zoom: session["zoom"],
         filter: session["filter"],
         paging: %{"map-sessions" => Pagination.new()}
       )}
    end

    def handle_event(event, params, socket) when event in ~w(paginate page_size),
      do: {:noreply, update(socket, :paging, &Pagination.apply_event(&1, params))}

    def render(assigns) do
      ~H"""
      <SpendMapComponents.spend_map
        id="map"
        map={@map}
        zoom={@zoom}
        split={:person}
        gate={%Gate{}}
        ctx={%{window: :day}}
        filter={@filter}
        page={@paging["map-sessions"]}
      />
      """
    end
  end

  test "the outer session pager alone owns 50, 100 and All rows", %{conn: conn} do
    corpus = WorkforceCorpus.seed()
    filter = %{Filter.new(:requests) | time_range: %{window: :day, from: nil, to: nil}}
    map = SpendMap.read(filter, Org.spend(filter), %Gate{})
    block = Enum.find(map.blocks, &(&1.key == {:unit, corpus.engineering.id}))
    group = Enum.find(block.splits.person, &(&1.key == corpus.ann.id))
    rows = for _ <- 1..125, do: %{hd(group.leaves) | session_id: Ecto.UUID.generate()}

    groups =
      Enum.map(
        block.splits.person,
        &if(&1.key == group.key, do: Map.put(&1, :session_rows, rows), else: &1)
      )

    block = put_in(block.splits.person, groups)
    map = %{map | blocks: Enum.map(map.blocks, &if(&1.key == block.key, do: block, else: &1))}

    {:ok, view, _} =
      live_isolated(conn, Host,
        session: %{
          "map" => map,
          "zoom" => %{block: "unit:#{corpus.engineering.id}", group: corpus.ann.id},
          "filter" => filter
        }
      )

    for {size, count} <- [{"50", 50}, {"100", 100}, {"all", 125}] do
      view |> form("#map-sessions-pager-size-form", %{"per_page" => size}) |> render_change()

      [grid] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#map-session-table [data-masu]")
        |> LazyHTML.attribute("id")

      assert Masu.Test.total(view, grid) == count
      assert length(Masu.Test.ids(view, grid, count: 125)) == count

      refute has_element?(view, "#map-session-table-pager")
      assert has_element?(view, "#map-sessions-pager-range", "1–#{count} of 125")
    end
  end
end
