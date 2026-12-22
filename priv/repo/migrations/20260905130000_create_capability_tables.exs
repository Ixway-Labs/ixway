defmodule Ixway.Repo.Migrations.CreateCapabilityTables do
  use Ecto.Migration

  @moduledoc """
  ADR-0084: the graded sibling of `Ixway.Gateway.Capability`.

  Four tables. `model_capability_scores` is the table of record — one
  append-only row per measurement, at a grain ADR-0084 decision 1 amends:
  `variant` joins the unique key, because Epoch publishes one model under
  several reasoning-effort labels and each is its own measurement.
  `capability_sources` carries trust and *terms*, so a licence obligation
  travels with the rows it belongs to.
  `capability_model_aliases` is the join from a publisher's spelling to a
  model id this deployment knows. `capability_current` is the projection the
  request path's ETS table is warmed from.

  Two things no column here does. There is no `class` column: the table
  proposes a capability class and never declares one (ADR-0084 decision 8).
  And `backend_id` stays NULL on every external row — a publisher measured
  *some* endpoint, and a local quantization of the same weights is not that
  endpoint, which is the distinction `Ixway.Gateway.Capability` exists to keep.

  No foreign keys to backends: backends are configuration, not rows, the same
  reasoning `create_observed_models` gives.
  """

  def change do
    create table(:capability_sources, primary_key: false) do
      # The source's name *is* its identity — 'epoch_ai', 'swebench_verified',
      # 'ixway_observed' — and every score row carries it, so a surrogate key
      # here would buy a join and nothing else.
      add :name, :string, primary_key: true
      add :display_name, :string, null: false
      add :trust_weight, :float, null: false, default: 1.0
      add :default_provenance, :string, null: false
      add :license, :string
      add :terms_url, :string
      add :attribution_text, :text
      add :refresh_interval_s, :integer
      add :last_synced_at, :utc_datetime_usec
      add :last_sync_status, :string
      # Off by default, every one of them. A source has terms, and accepting
      # them is the operator's decision (ADR-0084 decision 4).
      add :enabled, :boolean, null: false, default: false

      timestamps(type: :utc_datetime_usec)
    end

    create table(:model_capability_scores, primary_key: false) do
      add :id, :uuid, primary_key: true

      # Grain.
      add :model_ref, :string, null: false
      add :backend_id, :string
      add :task_class, :string, null: false
      add :complexity_level, :string, null: false

      # The measurement, verbatim from the publisher plus the derived rank.
      add :score_raw, :float, null: false
      add :score_unit, :string, null: false
      add :score_pct, :float
      add :cohort_n, :integer
      add :sample_n, :integer
      add :ci_low, :float
      add :ci_high, :float

      # Provenance.
      add :source, :string, null: false
      add :provenance, :string, null: false
      add :benchmark_id, :string, null: false
      add :benchmark_version, :string, null: false
      # The publisher's effort suffix, stripped off the label by the alias
      # resolution and kept here so two efforts of one model are two rows
      # rather than a conflict. `''` — not NULL — because it joins a unique
      # index, and NULLs there would stop the index refusing a duplicate.
      add :variant, :string, null: false, default: ""
      add :harness, :string
      add :scaffold_notes, :text
      add :source_url, :string, null: false
      add :license, :string
      add :observed_at, :utc_datetime_usec, null: false
      add :ingested_at, :utc_datetime_usec, null: false
      add :superseded_at, :utc_datetime_usec

      # Honesty.
      add :confidence, :string, null: false, default: "unknown"
      add :contaminated, :boolean, null: false, default: false
      add :caveat, :text

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(
             :model_capability_scores,
             [
               :model_ref,
               :task_class,
               :complexity_level,
               :source,
               :benchmark_id,
               :benchmark_version,
               :variant,
               :observed_at
             ],
             name: :model_capability_scores_grain
           )

    # The projection's read: live rows only, and it walks by class and level.
    create index(:model_capability_scores, [:task_class, :complexity_level],
             where: "superseded_at IS NULL",
             name: :model_capability_scores_live
           )

    create index(:model_capability_scores, [:model_ref])

    create table(:capability_model_aliases, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :source, :string, null: false
      # Verbatim, as published.
      add :source_model_label, :string, null: false
      # NULL means unresolved, deliberately.
      add :model_ref, :string
      add :match_method, :string, null: false
      add :confidence, :float
      add :resolved_by, :string

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:capability_model_aliases, [:source, :source_model_label])

    create table(:capability_current, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :model_ref, :string, null: false
      add :task_class, :string, null: false
      add :complexity_level, :string, null: false

      add :score, :float, null: false
      add :n_sources, :integer, null: false
      # An aggregate must be able to name its parents.
      add :sources, {:array, :string}, null: false, default: []
      # Population stddev across per-source means. Disagreement is the
      # staleness alarm, not noise to average away.
      add :agreement, :float
      add :oldest_observed_at, :utc_datetime_usec
      add :newest_observed_at, :utc_datetime_usec
      add :min_sample_n, :integer
      add :confidence, :string, null: false
      # `complexity_level != 'unstratified'`, denormalized so the ETS warm
      # reads a column rather than re-deriving the rule on every row.
      add :stratified, :boolean, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:capability_current, [:model_ref, :task_class, :complexity_level])
  end
end
