defmodule Ixway.Observe.RequestMessage do
  @moduledoc """
  The ordered message rows that made up one request's thread.

  This is what makes accretion branch-scoped. A request inherits its prefix
  parent's thread — this exact list — and a per-agent query cannot express
  that: on a tree the agent's rows include branches this request never saw,
  and consuming from them silently merges them.

  It is also the consumption pool the flame tree needs, so it is not
  bookkeeping added for one caller.
  """

  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "request_messages" do
    field :gateway_request_id, :binary_id, primary_key: true
    field :position, :integer, primary_key: true
    field :message_id, :binary_id
  end
end
