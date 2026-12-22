defmodule Ixway.Observe.Extract.LabeledRequest do
  @moduledoc """
  The ephemeral tier's anchor: one request, and the label of the turn it
  closed (ADR-0073).

  `LabeledTurn` says "this turn carries this label" and needs a `messages`
  row to point at. A deployment that retains nothing has none, so the
  ephemeral tier shipped writing a label that nothing could reach — correct
  by ADR-0031's letter ("only the label persists") and useless in practice,
  because every read path in `Ixway.Observe.Extract.Insights` joins through
  `labeled_turns.turn_id`.

  The ledger row is the identity that survives: `gateway_requests` is written
  whatever retention says, and carries the derived session, the key, the
  model and the cost. Anchoring here is therefore a **pairing**, not content
  — it reconstructs no prompt, and pairing is exactly what ADR-0031 keeps in
  the tier below this one.

  ## One row per request, and what that means for counting

  A turn spanning a tool loop is closed by *every* request of the turn after
  it, because a `tool_result`-only message is not a boundary and the closed
  turn does not move. So several requests legitimately anchor one label, and
  a reader counting turns must count `distinct turn_insight_id` within a
  session rather than counting rows. That undercounts a session which ran the
  same turn twice byte-for-byte — the memo gives both one label — and
  undercounting is the safe direction here: the alternative reports a tool
  loop as five turns of work.

  ## A closed turn and a finished one (ADR-0282)

  The last turn of a thread is never closed: no later request opens a new
  turn after it. So a request whose response ends its turn — no tool call
  asked for — also anchors that turn, as a `finished` row. A reader placing
  requests on runs of closed labels (`Insights`' ephemeral runs) reads only
  `closed` rows; a reader asking what was labeled reads both.

  "Labeled" still means anchored, exactly as at the other grains. A turn
  whose label was dropped or refused leaves no row, and the coverage that
  makes visible is the point rather than an omission.

  `observed` anchors a provisional snapshot of the request's current turn
  while its completed response is still calling tools. It targets the last
  boundary, as `finished` does, but does not claim the turn finished and
  never displaces a complete turn label. Only closed anchors participate in
  the legacy run-shift inference above.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.TurnInsight

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  @boundaries ~w(closed finished observed)

  schema "labeled_requests" do
    field :gateway_request_id, :binary_id
    # ADR-0282: `closed` is the turn this request's new boundary closed;
    # `finished` is the turn its final response finished. A request can carry
    # one of each.
    field :boundary, :string, default: "closed"
    belongs_to :turn_insight, TurnInsight

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Builds one anchor. Both sides are required — a half-anchor is not a row."
  @spec changeset(anchor :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(anchor, attrs) do
    anchor
    |> cast(attrs, [:gateway_request_id, :turn_insight_id, :boundary])
    |> validate_required([:gateway_request_id, :turn_insight_id, :boundary])
    |> validate_inclusion(:boundary, @boundaries)
    |> unique_constraint([:gateway_request_id, :boundary])
  end
end
