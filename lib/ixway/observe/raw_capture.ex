defmodule Ixway.Observe.RawCapture do
  @moduledoc """
  Verbatim request/response bytes plus chunk timings for one request —
  the replay substrate every derived table must be reproducible from
  (docs/architecture.md#observation-and-storage). Headers are stored scrubbed: credential values are
  reduced to fingerprints before they reach this row.

  The request body is stored as content-addressed chunks since ADR-0144 —
  the replayed conversation is the same bytes turn after turn — so read it
  through `Ixway.Observe.CaptureBody.request_body/1`, which reassembles
  either shape byte for byte. Read response and shaped upstream bytes through
  `CaptureBody.response_body/1` and `CaptureBody.forwarded_body/1`: compressed
  storage keeps the response codec beside its payload and shares shaped
  bodies through the same chunk store.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "raw_captures" do
    belongs_to :gateway_request, Ixway.Observe.RequestRecord

    field :method, :string
    field :path, :string
    field :request_headers, :map
    field :response_headers, :map
    # Inline on rows written before ADR-0144; NULL on chunked rows, whose
    # body is `request_chunks` in order — read either through
    # `Ixway.Observe.CaptureBody.request_body/1`, never this field alone.
    field :request_body, :binary
    field :request_chunks, {:array, :binary}
    field :request_bytes, :integer
    field :request_sha256, :binary
    # The bytes that went upstream when request shaping changed them; NULL
    # when the wire carried `request_body` unchanged. Replay and identity
    # read `request_body`; this exists for fidelity audit.
    field :forwarded_body, :binary
    field :forwarded_chunks, {:array, :binary}
    field :forwarded_bytes, :integer
    field :forwarded_sha256, :binary
    field :response_body, :binary
    field :response_codec, :integer, default: 0
    field :chunk_timings, {:array, {:array, :integer}}

    field :inserted_at, :utc_datetime_usec
  end
end
