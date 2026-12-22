defmodule IxwayWeb.PaginationTest do
  @moduledoc """
  The one property that matters here is that **sorting happens before slicing**.

  The tempting implementation sorts the rows already on screen, which produces a
  table where "sort by cost, descending" means "the most expensive of the
  twenty-five you happen to be looking at". Every row order below is asserted
  against the whole corpus, not against a page of it.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.Pagination

  # 1..100, deliberately shuffled: a slice of an unsorted list only coincides
  # with a slice of the sorted one if the input was already in order.
  defp rows, do: Enum.shuffle(for n <- 1..100, do: %{n: n, name: "row-#{n}"})

  defp keyer(row, field), do: Map.get(row, field)

  describe "page/4" do
    test "sorts the whole corpus before taking a page" do
      {visible, _meta} = Pagination.page(rows(), {:n, :desc}, &keyer/2, Pagination.new())

      # The largest twenty-five in the corpus, not the largest of any subset.
      assert Enum.map(visible, & &1.n) == Enum.to_list(100..76//-1)
    end

    test "a later page continues the same global order" do
      state = Pagination.new() |> Pagination.to_page(3)
      {visible, meta} = Pagination.page(rows(), {:n, :desc}, &keyer/2, state)

      assert Enum.map(visible, & &1.n) == Enum.to_list(50..26//-1)
      assert meta.from == 51
      assert meta.to == 75
    end

    test "reversing the sort reverses across the corpus, not within the page" do
      state = Pagination.new()
      {descending, _meta} = Pagination.page(rows(), {:n, :desc}, &keyer/2, state)
      {ascending, _meta} = Pagination.page(rows(), {:n, :asc}, &keyer/2, state)

      # Page one of each is a different set of rows entirely. If sorting were
      # confined to the page, these would hold the same twenty-five in opposite
      # orders — which is the bug this whole module is shaped to prevent.
      assert Enum.map(descending, & &1.n) == Enum.to_list(100..76//-1)
      assert Enum.map(ascending, & &1.n) == Enum.to_list(1..25)
    end

    test "unknowns stay at the bottom of the corpus, so they land on the last page" do
      # `sort_rows/3` keeps a nil last in both directions (a row with
      # nothing recorded is not the smallest one). Paging must not promote it.
      corpus = [%{n: nil} | for(n <- 1..30, do: %{n: n})]

      {last_page, _meta} =
        Pagination.page(corpus, {:n, :asc}, &keyer/2, Pagination.new() |> Pagination.to_page(2))

      assert List.last(last_page).n == nil
    end
  end

  describe "page/2, for tables with no sort of their own" do
    test "preserves the order it was given" do
      corpus = for n <- 1..40, do: %{n: n}
      {visible, meta} = Pagination.page(corpus, Pagination.new())

      assert Enum.map(visible, & &1.n) == Enum.to_list(1..25)
      assert meta.total == 40
      assert meta.pages == 2
    end
  end

  describe "meta" do
    test "counts the corpus, not the page" do
      {_visible, meta} = Pagination.page(rows(), Pagination.new())

      assert meta.total == 100
      assert meta.pages == 4
      assert meta.from == 1
      assert meta.to == 25
    end

    test "the last page is short and says so" do
      corpus = for n <- 1..30, do: %{n: n}
      {visible, meta} = Pagination.page(corpus, Pagination.new() |> Pagination.to_page(2))

      assert length(visible) == 5
      assert meta.from == 26
      assert meta.to == 30
    end

    test "an empty corpus reports one page and an empty range rather than 1-0 of 0" do
      {visible, meta} = Pagination.page([], Pagination.new())

      assert visible == []
      assert meta.total == 0
      assert meta.pages == 1
      assert meta.from == 0
      assert meta.to == 0
      refute meta.paged?
    end

    test "paged? is about the corpus, not the chosen size" do
      # Someone who has selected "All" still needs the control that got them
      # there, or there is no way back to twenty-five.
      state = Pagination.resize(Pagination.new(), "all")
      {visible, meta} = Pagination.page(rows(), state)

      assert length(visible) == 100
      assert meta.pages == 1
      assert meta.paged?
    end

    test "a corpus that fits in one default page is not paged" do
      corpus = for n <- 1..25, do: %{n: n}
      {_visible, meta} = Pagination.page(corpus, Pagination.new())

      refute meta.paged?
    end

    test "the threshold follows the table's own smallest size" do
      # A table that opens at ten and hides its pager until twenty-five would
      # show ten of a fifteen-row corpus and say nothing about the other five —
      # the silent truncation this module exists to remove, reintroduced by the
      # threshold rather than by a `take`.
      state = Pagination.new(10, [10, 25, :all])
      {visible, meta} = Pagination.page(for(n <- 1..15, do: %{n: n}), state)

      assert length(visible) == 10
      assert meta.paged?
      assert meta.pages == 2
    end

    test "a bigger chosen size keeps the pager while the corpus warrants one" do
      # Otherwise selecting 100 on a 40-row table makes the control that did it
      # disappear, and there is no way back to 25.
      state = Pagination.new() |> Pagination.resize("100")
      {visible, meta} = Pagination.page(for(n <- 1..40, do: %{n: n}), state)

      assert length(visible) == 40
      assert meta.pages == 1
      assert meta.paged?
    end

    test "carries the table's own option list, which the menu draws from" do
      {_visible, meta} = Pagination.page([], Pagination.new(25, [25, 50, 100, 200]))

      assert meta.options == [25, 50, 100, 200]
    end
  end

  describe "clamping" do
    test "a corpus that shrinks under the reader lands them on the last page" do
      # This is not hypothetical: these tables fold live traffic, and a filter
      # applied on page 9 routinely leaves fewer than nine pages.
      state = Pagination.to_page(Pagination.new(), 9)
      {visible, meta} = Pagination.page(for(n <- 1..30, do: %{n: n}), state)

      assert meta.page == 2
      assert Enum.map(visible, & &1.n) == Enum.to_list(26..30)
    end

    test "an emptied corpus lands on page one rather than page zero" do
      state = Pagination.to_page(Pagination.new(), 5)
      {visible, meta} = Pagination.page([], state)

      assert meta.page == 1
      assert visible == []
    end
  end

  describe "resize/2" do
    test "keeps the reader near the rows they were looking at" do
      # Row 100 of 400 is on page 4 at twenty-five a page and page 2 at fifty.
      # Snapping to page 1 on every resize loses the reader's place, which is
      # the whole reason they reached for a bigger page.
      state = Pagination.new() |> Pagination.to_page(4) |> Pagination.resize("50")

      assert state.per_page == 50
      assert state.page == 2
    end

    test "choosing All collapses to one page" do
      state = Pagination.new() |> Pagination.to_page(4) |> Pagination.resize("all")

      assert state.per_page == :all
      assert state.page == 1
    end

    test "ignores a size nobody offered" do
      # The value arrives from a form post, so "37" and "0" are both reachable
      # by hand. An unoffered size is not a new page size.
      state = Pagination.new()

      assert Pagination.resize(state, "37") == state
      assert Pagination.resize(state, "0") == state
      assert Pagination.resize(state, "-1") == state
    end

    test "checks against this table's sizes, not the module's" do
      # The requests ledger cannot honour "All" — its query caps at 500 rows —
      # so it must not be reachable there even though every other table has it.
      ledger = Pagination.new(25, [25, 50, 100, 200])

      assert Pagination.resize(ledger, "all") == ledger
      assert Pagination.resize(ledger, "200").per_page == 200

      # And a size only one table offers is refused everywhere else.
      assert Pagination.resize(Pagination.new(), "10") == Pagination.new()
      assert Pagination.resize(Pagination.new(10, [10, 25]), "10").per_page == 10
    end
  end

  describe "to_page/2" do
    test "accepts the string a click sends" do
      assert Pagination.to_page(Pagination.new(), "3").page == 3
    end

    test "refuses a page below one" do
      state = Pagination.new() |> Pagination.to_page(3)

      assert Pagination.to_page(state, "0").page == 3
      assert Pagination.to_page(state, "-2").page == 3
      assert Pagination.to_page(state, "nonsense").page == 3
    end
  end

  # What a deep link into a paged table needs — a fragment never reaches
  # the server, so a link to a row on any page but the first was a dead
  # scroll until the server could page to it.
  describe "page_of/3" do
    @rows Enum.to_list(1..27)

    test "lands on the page holding the first row the predicate accepts" do
      state = Pagination.new(10, [10, 25, :all])

      assert %{page: 1} = Pagination.page_of(@rows, state, &(&1 == 3))
      assert %{page: 2} = Pagination.page_of(@rows, state, &(&1 == 11))
      assert %{page: 3} = Pagination.page_of(@rows, state, &(&1 == 27))
    end

    test "respects the size the reader chose" do
      state = Pagination.new(10, [10, 25, :all]) |> Pagination.resize(25)

      assert %{page: 2} = Pagination.page_of(@rows, state, &(&1 == 26))
      assert %{page: 1} = Pagination.page_of(@rows, Pagination.resize(state, :all), &(&1 == 26))
    end

    test "a row that is nowhere leaves the page where it was" do
      state = Pagination.new(10, [10, 25, :all]) |> Pagination.to_page(2)

      assert %{page: 2} = Pagination.page_of(@rows, state, &(&1 == 99))
    end
  end
end
