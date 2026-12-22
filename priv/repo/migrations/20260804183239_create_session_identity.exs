defmodule Ixway.Repo.Migrations.CreateSessionIdentity do
  use Ecto.Migration

  # Session identity derived from the prefix graph.
  #
  # ## A session is not a prefix root
  #
  # The tempting shortcut is to call the root of a prefix chain a conversation.
  # It is wrong, and the corpus proves it: a compaction starts a new prefix root
  # *inside the same conversation*, every subagent has its own root, and the
  # reference session has SIX roots under one asserted id. "Session = root
  # request" would shred every session in the session view.
  #
  # So sessions get their own identity, and requests point at it.
  #
  # ## Conflict lives on the request, not in its own table
  #
  # A header/content disagreement is a fact about the request that asserted it,
  # and the codebase already carries per-request structured findings this way —
  # `routing_decision`, `counterfactual`, `cost_breakdown` are all JSONB on the
  # row. A separate table would add a join to the session view for something
  # that is read exactly where the request is read.

  def change do
    create table(:sessions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :virtual_key_id, references(:virtual_keys, type: :binary_id, on_delete: :nilify_all)

      # What the client called it, when it called it anything. Kept alongside
      # derived identity rather than replaced by it: content is ground truth
      # and headers a fast path, and keeping both is what makes a
      # disagreement detectable at all.
      add :asserted_key, :text
      add :source, :text, null: false

      add :account_uuid, :text
      add :device_id, :text
      add :client_version, :text

      add :started_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
      add :request_count, :integer, null: false, default: 0

      timestamps(type: :utc_datetime_usec)
    end

    # No denormalized token or cost totals here on purpose: a second place for
    # spend to be wrong, and the ledger already answers it exactly.
    create index(:sessions, [:virtual_key_id, :last_seen_at])

    # The bridge lookup — a root request joins the session its key already
    # asserted, which is how six prefix roots stay one conversation.
    create unique_index(:sessions, [:virtual_key_id, :asserted_key],
             where: "asserted_key IS NOT NULL",
             name: :sessions_asserted_key_idx
           )

    alter table(:gateway_requests) do
      add :derived_session_id, references(:sessions, type: :binary_id, on_delete: :nilify_all)

      # How this request's session was decided: inherited from its prefix
      # parent, bridged from an asserted key, or opened fresh.
      add :session_method, :text

      add :request_class, :text
      add :request_subclass, :text
      add :class_method, :text
      add :class_confidence, :text
      add :in_thread, :boolean

      # Both sides recorded, and flagged. A client asserting session X whose
      # content extends session Y means either the client is reusing ids or we
      # have a bug — surfacing that is the product; silently resolving it is
      # not.
      add :identity_conflict, :map
    end

    create constraint(:gateway_requests, :gateway_requests_request_class_known,
             check: """
             request_class IS NULL OR request_class IN
               ('subagent', 'compaction', 'utility', 'main')
             """
           )

    create index(:gateway_requests, [:derived_session_id, :requested_at],
             where: "derived_session_id IS NOT NULL"
           )

    create index(:gateway_requests, [:request_class, :requested_at],
             where: "request_class IS NOT NULL"
           )

    create index(:gateway_requests, [:requested_at],
             name: :gateway_requests_identity_conflict_idx,
             where: "identity_conflict IS NOT NULL"
           )
  end
end
