defmodule IxwayWeb.GridHelpers do
  @moduledoc false
  def grid_id(view, outer_id) do
    [id] =
      view
      |> Phoenix.LiveViewTest.render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{outer_id} [data-masu]")
      |> LazyHTML.attribute("id")

    id
  end

  def page_rows(view, outer_id) do
    [wire] =
      view
      |> Phoenix.LiveViewTest.render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{outer_id} [data-masu]")
      |> LazyHTML.attribute("data-masu")

    config = Jason.decode!(wire)

    Masu.Test.rows(view, grid_id(view, outer_id),
      from: config["page"] * config["pageSize"],
      count: config["pageSize"]
    )
  end

  @doc "The row (all pages) whose `key` cell reads `text`, or nil."
  def find_row(view, outer_id, key, text) do
    view
    |> Masu.Test.rows(grid_id(view, outer_id), count: 1_000)
    |> Enum.find(&(String.trim(to_string(&1[key])) == text))
  end
end
