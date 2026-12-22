defmodule Ixway.Query.View.Turns do
  @moduledoc """
  The `ixq_turns` view as an Ecto schema, built from
  `Ixway.Query.Model.Surface.Schema.typed_columns/1` so every parameter and every
  loaded value is typed. Read-only by construction: nothing writes to a
  view, and `Ixway.QueryRepo` has no write functions.
  """

  use Ecto.Schema

  alias Ixway.Query.Model.Surface.Schema

  @primary_key false
  schema "ixq_turns" do
    for {column, type} <- Schema.typed_columns(:turns),
        do: field(column, type)
  end

  @type t :: %__MODULE__{}
end
