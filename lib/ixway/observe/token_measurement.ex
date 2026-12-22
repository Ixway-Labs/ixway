defmodule Ixway.Observe.TokenMeasurement do
  @moduledoc """
  One measured token count for one piece of content under one tokenizer
  family.

  The L2 memo (ADR-0028). `protocol` records how the number was obtained —
  `isolated` anchor differencing, or `anchor` for the anchor itself — or
  that obtaining it failed (`isolated-failed`, `tokens: -1`), which is
  memoized precisely so it is never retried. Keyed by content hash and
  tokenizer family because the same bytes count differently across
  families, and never differenced across them (that is a `model_switch`
  prefix break for the same reason).

  The hash was a content block's until request shaping: `Ixway.Observe.ShapeSavings`
  memoizes both forms of a shaped block here — the client's and the
  forwarded bytes, keyed by the SHA-256 of the wire bytes — and the shaped
  form is not a content block, so the foreign key to `content_blocks` went
  with that migration. A row is a measured number for some bytes; what the
  bytes were is the caller's to know.
  """

  use Ecto.Schema

  @primary_key false

  @type t :: %__MODULE__{}

  schema "token_measurements" do
    field :content_hash, :binary, primary_key: true
    field :tokenizer_family, :string, primary_key: true
    field :protocol, :string, primary_key: true
    field :tokens, :integer
    field :model, :string
    field :measured_at, :utc_datetime_usec
  end
end
