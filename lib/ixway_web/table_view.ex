defmodule IxwayWeb.TableView do
  @moduledoc """
  Masu view state owned by the current LiveView process. It expires with the
  page and contains no records or authority. A changed result population
  resets its page while keeping the reader's sorting and column layout.
  Named, persistent views remain Ixway's existing saved-view workflow.
  """
  @behaviour Masu.Views

  @impl true
  def last(grid, _user), do: Process.get({__MODULE__, grid})
  @impl true
  def put_last(grid, _user, params) do
    Process.put({__MODULE__, grid}, params)
    :ok
  end

  @impl true
  def list(_grid, _user), do: []
  @impl true
  def save(_grid, _user, _name, _params, _shared),
    do: {:error, "Use Saved views in the page heading."}

  @impl true
  def delete(_grid, _user, _id), do: :ok

  @doc false
  def reset_page(grid) do
    case last(grid, nil) do
      nil -> :ok
      params -> put_last(grid, nil, Map.delete(params, "page"))
    end
  end
end
