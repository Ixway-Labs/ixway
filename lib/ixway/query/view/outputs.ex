defmodule Ixway.Query.View.Outputs do
  @moduledoc """
  The `ixq_outputs` view as an Ecto schema, built from
  `Ixway.Query.Model.Surface.Schema.typed_columns/1` so every parameter and every
  loaded value is typed. Read-only by construction: nothing writes to a
  view, and `Ixway.QueryRepo` has no write functions.
  """

  use Ecto.Schema

  alias Ixway.Query.Model.Surface.Schema

  @primary_key false
  schema "ixq_outputs" do
    for {column, type} <- Schema.typed_columns(:outputs),
        do: field(column, type)
  end

  @type t :: %__MODULE__{}
end
