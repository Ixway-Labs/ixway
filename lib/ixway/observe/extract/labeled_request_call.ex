defmodule Ixway.Observe.Extract.LabeledRequestCall do
  @moduledoc """
  The ephemeral tier's call anchor: one wire tool call, the label made from
  its bytes in memory, and the request that carried it (ADR-0279).

  `LabeledCall` needs a `tool_calls` row, which accretion mints after the
  request settles. This row holds the pairing until then. When the label
  lands, and again when the request accretes
  (`Ixway.Observe.Extract.Ephemeral.pin_request_calls/1`), it becomes a
  `LabeledCall` for every stored call with the same wire id and exact use/result
  signatures. Wire ids can be reused for unrelated content. The composite
  identity keeps those calls separate while pairing repeated offers once.
  It reconstructs no content.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.CallInsight

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "labeled_request_calls" do
    field :gateway_request_id, :binary_id
    field :tool_use_id, :string
    field :use_signature, :binary
    field :result_signature, :binary
    belongs_to :call_insight, CallInsight

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Builds one pairing. Every field is required."
  @spec changeset(anchor :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(anchor, attrs) do
    anchor
    |> cast(attrs, [
      :gateway_request_id,
      :tool_use_id,
      :use_signature,
      :result_signature,
      :call_insight_id
    ])
    |> validate_required([
      :gateway_request_id,
      :tool_use_id,
      :use_signature,
      :result_signature,
      :call_insight_id
    ])
    |> unique_constraint([:tool_use_id, :use_signature, :result_signature],
      name: :labeled_request_calls_identity_index
    )
  end
end
