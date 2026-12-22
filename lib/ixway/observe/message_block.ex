defmodule Ixway.Observe.MessageBlock do
  @moduledoc """
  Which blocks make up a message, in order.

  The join attribution walks to reach a message's content without storing that
  content twice — the blocks themselves are shared across every request and
  every message that ever sent them.
  """

  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "message_blocks" do
    field :message_id, :binary_id, primary_key: true
    field :position, :integer, primary_key: true
    field :block_hash, :binary
    field :prefix_visible, :boolean, default: true
  end
end
