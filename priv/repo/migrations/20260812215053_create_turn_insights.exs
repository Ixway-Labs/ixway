defmodule Ixway.Repo.Migrations.CreateTurnInsights do
  use Ecto.Migration

  # The insight tables (ADR-0030): turn_insights and call_insights are
  # memoized LLM derivations, work_products the evidence ledger under them.
  #
  # Identity discipline: insight rows re-attach by digest_hash, never by row
  # id — `mix ixway.reingest` re-mints every binary_id, so the message and
  # tool_call references here are conveniences that nilify on delete and get
  # re-paired (by digest hash, and the wire tool_use_id for calls), while the
  # digest hash is the durable anchor and the memo key. There is no `turns`
  # table: a turn is identified by its boundary message, so turn_id points at
  # `messages`.
  #
  # No DB check on activity/domain/kind: those lists are taxonomy-versioned
  # (rows labeled under an old version stay valid), so inclusion is enforced
  # by changesets against the version being written. `source` is ours and
  # closed, so it gets a check like token_measurements.protocol.
  def change do
    create table(:turn_insights, primary_key: false) do
      add :id, :binary_id, primary_key: true

      # sha256 of the L0 digest — the memo key and re-attach anchor.
      add :digest_hash, :binary, null: false

      add :turn_id, references(:messages, type: :binary_id, on_delete: :nilify_all)

      add :summary, :text, null: false
      add :activity, :text, null: false
      add :domain, :text, null: false
      add :keywords, {:array, :text}, null: false, default: []

      # Provenance: the taxonomy and the model are units of measurement
      # (ADR-0023 applied twice) — a changed one makes rows detectably stale.
      add :model_id, :text, null: false
      add :backend_id, :text, null: false
      add :taxonomy_version, :text, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:turn_insights, [:digest_hash])
    create index(:turn_insights, [:turn_id], where: "turn_id IS NOT NULL")

    create table(:call_insights, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :digest_hash, :binary, null: false

      add :tool_call_id, references(:tool_calls, type: :binary_id, on_delete: :nilify_all)

      # The wire id (`toolu_…`) — re-pairing anchor alongside the digest
      # hash, since tool_call rows re-mint on reingest.
      add :tool_use_id, :text, null: false

      add :summary, :text, null: false

      add :model_id, :text, null: false
      add :backend_id, :text, null: false
      add :taxonomy_version, :text, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:call_insights, [:digest_hash])
    create index(:call_insights, [:tool_call_id], where: "tool_call_id IS NOT NULL")

    create table(:work_products, primary_key: false) do
      add :id, :binary_id, primary_key: true

      # LLM-reconciled rows hang off their insight and are replaced with it
      # on relabel; purely deterministic rows may leave this NULL.
      add :turn_insight_id, references(:turn_insights, type: :binary_id, on_delete: :delete_all)

      add :turn_id, references(:messages, type: :binary_id, on_delete: :nilify_all)
      add :tool_call_id, references(:tool_calls, type: :binary_id, on_delete: :nilify_all)

      add :kind, :text, null: false
      add :title, :text
      add :detail, :text

      # deterministic: a detector hit the LLM never saw or never confirmed.
      # confirmed: a detector candidate the LLM titled. llm: soft kinds only
      # the model can see — changesets refuse llm on hard kinds.
      add :source, :text, null: false

      # Kind-shaped evidence pointers (commit sha, file paths, …) — open map,
      # same open-list discipline as the wire format.
      add :refs, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:work_products, :work_products_source_known,
             check: "source IN ('deterministic', 'confirmed', 'llm')"
           )

    create index(:work_products, [:turn_insight_id], where: "turn_insight_id IS NOT NULL")
    create index(:work_products, [:turn_id], where: "turn_id IS NOT NULL")
    create index(:work_products, [:tool_call_id], where: "tool_call_id IS NOT NULL")
  end
end
