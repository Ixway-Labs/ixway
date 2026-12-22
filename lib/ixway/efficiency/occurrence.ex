defmodule Ixway.Efficiency.Occurrence do
  @moduledoc """
  Persisted efficiency occurrence; written through `Ixway.Efficiency` (ADR-0201).

  ## Identity

  An occurrence is unique per `(finding_id, request_id, kind, discriminator)`.

    * `kind = "input_position"`: a reconstructed input position. `position` and
      `block_hash` are required. The discriminator is
      `"<position>:<lowercase hex block_hash>"`, built by `position_discriminator/2`
      (the migration backfills existing rows with the same encoding in SQL).
    * `kind = "request"`: one request-level occurrence. `position` and
      `block_hash` are both NULL (a check constraint enforces both shapes). The
      discriminator is a stable cause code from the owning method's fixed
      vocabulary (`c:Ixway.Efficiency.Method.cause_codes/0`), or `""` when the
      type has one occurrence per request.

  The compared-against request is evidence, not identity:
  `predecessor_request_id` is refreshed on conflict and never makes a new
  occurrence. Request-kind rows may also carry per-occurrence tier measurements
  (`cold_tokens` is uncached input plus cache write). Missing measurements stay
  `nil`; money follows the waste ledger: `cost_usd` is `nil` when unknown and
  `cost_unpriced` marks tokens that are known while their money is not.
  """
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_occurrences" do
    field :finding_id, :binary_id
    field :request_id, :binary_id
    field :kind, :string, default: "input_position"
    field :discriminator, :string, default: ""
    field :position, :integer
    field :block_hash, :binary
    field :predecessor_request_id, :binary_id
    field :requested_at, :utc_datetime_usec
    field :stored_bytes, :integer
    field :local_tokens, :integer
    field :tokenizer, :string
    field :cold_tokens, :integer
    field :cache_write_tokens, :integer
    field :cache_read_tokens, :integer
    field :cost_usd, :decimal
    field :cost_unpriced, :boolean, default: false
    timestamps(type: :utc_datetime_usec)
  end

  @doc "Discriminator of an input-position occurrence: `\"<position>:<lowercase hex hash>\"`."
  @spec position_discriminator(position :: non_neg_integer(), block_hash :: binary()) ::
          String.t()
  def position_discriminator(position, block_hash) when is_integer(position) and position >= 0,
    do: Integer.to_string(position) <> ":" <> Base.encode16(block_hash, case: :lower)
end
