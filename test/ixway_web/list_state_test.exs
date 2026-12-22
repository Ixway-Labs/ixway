defmodule IxwayWeb.ListStateTest do
  use ExUnit.Case, async: true

  alias IxwayWeb.{ListState, Pagination}

  @fields [:last_at, :cost_usd, :asserted_key]
  @default {:last_at, :desc}

  defp paging, do: Pagination.new(25, [25, 50, 100, :all])

  test "reads a sort, a direction, a page and a size" do
    assert {{:cost_usd, :asc}, %{page: 3, per_page: 50}} =
             ListState.parse(
               %{"sort" => "cost_usd", "dir" => "asc", "page" => "3", "per_page" => "50"},
               @fields,
               @default,
               paging()
             )

    assert {_sort, %{per_page: :all}} =
             ListState.parse(%{"per_page" => "all"}, @fields, @default, paging())
  end

  test "anything the page does not offer reads as its default" do
    params = %{"sort" => "secret", "dir" => "up", "page" => "0", "per_page" => "7"}

    assert {@default, %{page: 1, per_page: 25}} =
             ListState.parse(params, @fields, @default, paging())

    assert {{:cost_usd, :desc}, _} =
             ListState.parse(%{"sort" => "cost_usd", "dir" => "x"}, @fields, @default, paging())
  end

  test "encodes only what differs from the default, and round-trips" do
    defaults = {@default, paging()}
    assert ListState.encode(@default, paging(), defaults) == %{}

    state = {{:asserted_key, :asc}, %{paging() | page: 2, per_page: 100}}
    params = ListState.encode(elem(state, 0), elem(state, 1), defaults)

    assert params == %{
             "sort" => "asserted_key",
             "dir" => "asc",
             "page" => "2",
             "per_page" => "100"
           }

    assert ListState.parse(params, @fields, @default, paging()) == state
  end

  test "base drops only the list params" do
    assert ListState.base(%{"model" => "m", "via" => "spend", "sort" => "x", "page" => "2"}) ==
             %{"model" => "m", "via" => "spend"}
  end

  test "path leaves a bare path bare" do
    assert ListState.path("/sessions", %{}) == "/sessions"
    assert ListState.path("/sessions", %{"page" => "2"}) == "/sessions?page=2"
  end
end
