defmodule Ixway.Repo.Migrations.CreateObservedModels do
  use Ecto.Migration

  @moduledoc """
  ADR-0083 decision 3: the first catalogue persistence ixway has, and
  deliberately not a catalogue.

  `observed_models` is a **log of what clients sent** — one row per
  `(backend_id, model)` a key default served under the `fail_open` posture,
  with when it was first and last seen and how often. It is separate from
  `declared_capabilities`, which is what the operator wrote down, so the two
  can be reconciled by a person (`mix ixway.models.observed`). Nothing here
  claims a capability class; `Ixway.Gateway.Capability` reads these rows into
  ETS as `provenance: :observed, class: nil`, which answers "does ixway know
  this model exists" and nothing else.

  No foreign key on `backend_id`: backends are configuration, not rows, the
  same reasoning `add_default_intent_to_virtual_keys` gives for intents.
  """

  def change do
    create table(:observed_models, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :backend_id, :string, null: false
      add :model, :string, null: false
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
      add :request_count, :bigint, null: false, default: 0

      timestamps(type: :utc_datetime_usec)
    end

    # The upsert's conflict target: settlement writes one statement per batch
    # and never reads first.
    create unique_index(:observed_models, [:backend_id, :model])
  end
end
