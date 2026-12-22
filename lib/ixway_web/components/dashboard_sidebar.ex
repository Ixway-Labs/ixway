defmodule IxwayWeb.DashboardSidebar do
  @moduledoc "Keeps navigation mounted across page filter updates with the same navigation context."
  use Phoenix.LiveComponent

  @impl true
  def update(assigns, socket),
    do: {:ok, socket |> assign_new(:setup_complete?, fn -> false end) |> assign(assigns)}

  @impl true
  defdelegate render(assigns), to: IxwayWeb.Layouts, as: :sidebar_drawer
end
