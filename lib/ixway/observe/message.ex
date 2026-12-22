defmodule Ixway.Observe.Message do
  @moduledoc """
  One unique message in an agent's accreted thread.

  `identity` is deliberately **not** unique. The same content genuinely recurs
  on different branches of the thread — the reference corpus has two such
  identities — and minting a second row is what keeps those branches distinct
  rather than silently merging them.

  `turn_id` is self-referential: a boundary message opens its own turn and
  points at itself. Assigned in one pass at row creation, which is measurably
  identical to walking each row back to its nearest boundary and needs no tree
  traversal.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "messages" do
    field :agent_id, :binary_id
    field :identity, :binary
    field :role, :string
    field :seq, :integer
    field :turn_id, :binary_id
    field :turn_boundary, :boolean, default: false
    # Which request minted this row. Since ADR-0144 it is also how a thread
    # is read: a request that extends its parent's thread records no rows of
    # its own, and its contribution is exactly the messages it minted.
    field :first_request_id, :binary_id
    # How this message came to exist (ADR-0036): `client` if the client sent
    # it as `messages`, `template` if it was parsed back out of a rendered
    # chat template, `prompt` if it is a whole `/v1/completions` prompt held
    # as one message. A reconstructed thread is a weaker claim than an
    # asserted one and readers must not sum them.
    field :provenance, :string, default: "client"
    field :inserted_at, :utc_datetime_usec
  end
end
