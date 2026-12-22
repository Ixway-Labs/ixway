defmodule Ixway.Observe.TokenAttribution do
  @moduledoc """
  One block's share of one request's billed tokens.

  `basis` says what the span's budget meant — `delta` for incremental new
  content, `full` for a whole prompt, `repeat` for content suppressed because
  an earlier unchainable call already carried it. Without it the three are
  indistinguishable in a sum, which is how the reconciliation identity became
  impossible.

  `method` says how the number was arrived at, and is rendered as desaturation
  in the UI: an estimate that looks like a measurement is worse than no number.

  `superseded_by` makes L2 pinning non-destructive — a better measurement
  supersedes an estimate rather than overwriting it, so the provenance of a
  changed number survives.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "token_attributions" do
    field :gateway_request_id, :binary_id
    field :agent_id, :binary_id
    field :block_hash, :binary
    field :direction, :string
    field :tokens, :integer
    field :method, :string
    field :basis, :string
    field :superseded_by, :binary_id
    field :inserted_at, :utc_datetime_usec
  end
end
