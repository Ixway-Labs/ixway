defmodule Ixway.Observe.Session do
  @moduledoc """
  One reconstructed conversation.

  Distinct from a prefix root by design: a compaction opens a new root inside
  the same conversation, and every subagent has its own, so the reference
  corpus carries six roots under one asserted id.

  `tree_total_tokens` is the one denormalized total: the
  sum of the live attribution rows, kept current per request by
  `Ixway.Observe.Tree.record_total/1` so the sessions list can sort by it
  without a per-row tree walk. Costs stay off this table — the ledger answers
  those exactly, and a second copy is a second place for spend to be wrong.

  A client can assert the same key across many unrelated conversations — a
  long-running terminal that never restarts, `/clear`s and all — so an
  asserted key names a *sequence* of sessions, not one forever. `closed_at`
  (nil while a session is the current one for its key) is what makes that
  representable; see `Ixway.Observe.Identity`'s idle boundary.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "sessions" do
    field :virtual_key_id, :binary_id
    # Authorization custody is maintained by the occurrence-assignment
    # database trigger. Once mixed/unknown it stays unscoped after pruning;
    # a reporting claim or the key's current project never repairs the proof.
    field :project_id, :binary_id
    field :project_scope_state, :string, default: "unseen"
    field :asserted_key, :string
    field :source, :string
    # The opening request's client-asserted identity (account, device and the
    # asserted user), written by `Identity.open/1` (the only inserter) and
    # backfilled by `mix ixway.org.backfill`; the per-request truth stays on
    # `gateway_requests`. `harness` is derived from the same request by
    # `Ixway.Observe.Harness`, and `client_version` is the release that
    # harness's allowlisted user agent reported (`Harness.client_version/1`);
    # NULL when the agent is unlisted or names a different harness.
    field :account_uuid, :string
    field :device_id, :string
    field :asserted_user, :string
    field :harness, :string
    field :harness_source, :string
    field :client_version, :string
    field :started_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :request_count, :integer, default: 0
    field :tree_total_tokens, :integer

    # Set once a request arrives long enough after `last_seen_at` that it
    # reads as a new conversation rather than a continuation (see
    # `Ixway.Observe.Identity`'s idle boundary). NULL means "the open session
    # for its asserted key" — `sessions_asserted_key_idx` enforces at most one
    # per key at a time, not at most one ever.
    field :closed_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
