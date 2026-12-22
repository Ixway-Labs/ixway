defmodule Ixway.Observe.FlameNode do
  @moduledoc """
  One node of a session's accretion tree.

  `self_tokens` is the single source of truth for width; `total_tokens` is
  denormalized convenience recomputed on every rebuild. Only block and overhead
  nodes carry `self` — every structural node's width is what it contains, which
  is what makes the graph readable as containment.

  `sort_key` is a materialized path of zero-padded indexes, so one indexed
  column gives ordering, ancestry and depth at once, and it survives a rebuild
  where row ids would not.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "flame_nodes" do
    field :session_id, :binary_id
    field :parent_id, :binary_id
    field :sort_key, :string
    field :depth, :integer
    field :kind, :string
    field :name, :string
    field :self_tokens, :integer, default: 0
    field :total_tokens, :integer, default: 0
    field :method, :string
    field :ref_kind, :string
    field :ref_id, :string
    field :inserted_at, :utc_datetime_usec
  end
end
