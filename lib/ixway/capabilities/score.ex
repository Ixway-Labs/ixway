defmodule Ixway.Capabilities.Score do
  @moduledoc """
  One measurement of one model on one benchmark, at the grain ADR-0084
  decision 1 fixes.

  Append-only. A refresh inserts and sets `superseded_at` on what it replaces;
  nothing here is ever `UPDATE`d in place except `score_pct`/`cohort_n`, which
  are *derived* from the live rows around it and so are recomputed by
  `Ixway.Capabilities.Projection` rather than published by anyone.

  `score_raw` is whatever the publisher printed, in `score_unit`. Nothing
  downstream reads it for a decision — a pass rate, an Elo and a time horizon
  in minutes enter as their own unit and leave as `score_pct`, a rank within
  their own cohort (ADR-0084 decision 2). `score_pct` is nullable and NULL
  means *not yet routable*, the same posture `Ixway.Gateway.Capability` takes
  toward `:unknown`.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "model_capability_scores" do
    field :model_ref, :string
    field :backend_id, :string
    field :task_class, :string
    field :complexity_level, :string

    field :score_raw, :float
    field :score_unit, :string
    field :score_pct, :float
    field :cohort_n, :integer
    field :sample_n, :integer
    field :ci_low, :float
    field :ci_high, :float

    field :source, :string
    field :provenance, :string
    field :benchmark_id, :string
    field :benchmark_version, :string
    field :variant, :string
    field :harness, :string
    field :scaffold_notes, :string
    field :source_url, :string
    field :license, :string
    field :observed_at, :utc_datetime_usec
    field :ingested_at, :utc_datetime_usec
    field :superseded_at, :utc_datetime_usec

    field :confidence, :string
    field :contaminated, :boolean
    field :caveat, :string

    timestamps(type: :utc_datetime_usec)
  end
end
