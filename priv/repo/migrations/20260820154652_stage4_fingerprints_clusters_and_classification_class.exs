defmodule Ixway.Repo.Migrations.Stage4FingerprintsClustersAndClassificationClass do
  @moduledoc """
  ADR-0023 and ADR-0033: fingerprint rows and their anchors, prompt
  clusters and their assignments, and the `ixway_classification` request
  class for the ladder's metered escalation calls.

  The generation triple — `model_id`, `model_revision`, `pipeline_version` —
  is NOT NULL from the first row because ADR-0023 says a corpus that cannot
  name the model that produced it cannot be fixed later. A model or pipeline
  change appends rows in a new generation beside the old; nothing ever
  compares across the triple.
  """

  use Ecto.Migration

  def up do
    create table(:turn_fingerprints, primary_key: false) do
      add :id, :binary_id, primary_key: true

      # Content identity: the turn digest hash, same key `turn_insights`
      # memoizes on — which is what lets the ladder's local rung join labels
      # to fingerprints instead of re-deriving anything.
      add :digest_hash, :binary, null: false

      # The unit of measurement (ADR-0023). Comparability is scoped to rows
      # sharing all three.
      add :model_id, :text, null: false
      add :model_revision, :text, null: false
      add :pipeline_version, :text, null: false

      # The float embedding stays local (a distillation under ADR-0031 —
      # storable, surviving content deletion); the packed, DP-noised
      # fingerprint is the only artifact contribution ever sends out.
      add :dims, :integer, null: false
      add :embedding, :binary, null: false
      add :bits, :integer, null: false
      add :epsilon, :float, null: false
      add :fingerprint, :binary, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:turn_fingerprints, [
             :digest_hash,
             :model_id,
             :model_revision,
             :pipeline_version
           ])

    # Clustering and the ladder scan one generation at a time.
    create index(:turn_fingerprints, [:model_id, :model_revision, :pipeline_version])

    # The anchor (ADR-0033 shape): many turns per fingerprint wherever content
    # recurred. CASCADE as at every other grain — reingest re-mints message
    # ids, and the next fingerprint pass re-anchors by digest hash at zero
    # model calls.
    create table(:fingerprinted_turns, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :turn_id, references(:messages, type: :binary_id, on_delete: :delete_all), null: false

      add :turn_fingerprint_id,
          references(:turn_fingerprints, type: :binary_id, on_delete: :delete_all),
          null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # One anchor per turn **per generation**, not one per turn. A turn's
    # content maps to exactly one fingerprint within a generation (the
    # fingerprint's own unique index above), so this pair expresses that — and
    # it is what lets two generations coexist, which ADR-0023 requires: "a
    # model change produces a new generation alongside the old". A bare
    # `[:turn_id]` unique index would make re-fingerprinting under a new model
    # *move* the anchor off the old generation's row, unanchoring it and
    # feeding it to the retention sweep — an upgrade quietly destroying the
    # corpus the new generation was supposed to be compared against.
    create unique_index(:fingerprinted_turns, [:turn_id, :turn_fingerprint_id])
    create index(:fingerprinted_turns, [:turn_id])
    create index(:fingerprinted_turns, [:turn_fingerprint_id])

    # One clustering run's output for one generation: rows are replaced
    # wholesale per generation on re-cluster (the attribution pattern, not the
    # insight pattern — an assignment describes the run, not the content).
    create table(:prompt_clusters, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :model_id, :text, null: false
      add :model_revision, :text, null: false
      add :pipeline_version, :text, null: false

      add :cluster_index, :integer, null: false
      add :size, :integer, null: false
      add :centroid, :binary, null: false

      # How this run was produced: k, seed, silhouette — versioned so a
      # changed clustering recipe is a detectable re-run, never silent drift.
      add :config_version, :text, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:prompt_clusters, [
             :model_id,
             :model_revision,
             :pipeline_version,
             :cluster_index
           ])

    create table(:cluster_assignments, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :turn_fingerprint_id,
          references(:turn_fingerprints, type: :binary_id, on_delete: :delete_all),
          null: false

      add :prompt_cluster_id,
          references(:prompt_clusters, type: :binary_id, on_delete: :delete_all),
          null: false

      add :distance, :float, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:cluster_assignments, [:turn_fingerprint_id])
    create index(:cluster_assignments, [:prompt_cluster_id])

    # The ladder's escalation calls loop back through the gateway under a
    # `role: classification` key (ADR-0030's mechanism, second role value as
    # the role migration promised) and settle as `ixway_classification` —
    # distinguishable, netted, excluded from eligibility.
    drop constraint(:gateway_requests, :gateway_requests_request_class_known)

    create constraint(:gateway_requests, :gateway_requests_request_class_known,
             check: """
             request_class IS NULL OR request_class IN
               ('subagent', 'compaction', 'utility', 'main', 'ixway_extraction',
                'ixway_classification')
             """
           )
  end

  def down do
    drop constraint(:gateway_requests, :gateway_requests_request_class_known)

    create constraint(:gateway_requests, :gateway_requests_request_class_known,
             check: """
             request_class IS NULL OR request_class IN
               ('subagent', 'compaction', 'utility', 'main', 'ixway_extraction')
             """
           )

    drop table(:cluster_assignments)
    drop table(:prompt_clusters)
    drop table(:fingerprinted_turns)
    drop table(:turn_fingerprints)
  end
end
