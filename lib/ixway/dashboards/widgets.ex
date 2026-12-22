defmodule Ixway.Dashboards.Widgets do
  @moduledoc """
  The Ecto type of a dashboard's `widgets` column: a jsonb array of maps.

  Ecto's `:map` writes any JSON value to a jsonb column, but only accepts a
  map; this type is `:map` that accepts the list. It validates nothing about
  a widget: `Ixway.Dashboards` normalizes a widget (and checks the viewer can
  run it) before it is ever put in the list.
  """

  use Ecto.Type

  @impl true
  def type, do: :map

  @impl true
  def cast(widgets) when is_list(widgets), do: {:ok, widgets}
  def cast(_other), do: :error

  @impl true
  def load(widgets) when is_list(widgets), do: {:ok, widgets}
  def load(_other), do: :error

  @impl true
  def dump(widgets) when is_list(widgets), do: {:ok, widgets}
  def dump(_other), do: :error
end
