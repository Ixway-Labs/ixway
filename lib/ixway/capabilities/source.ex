defmodule Ixway.Capabilities.Source do
  @moduledoc """
  A publisher of capability scores, with its trust weight and its *terms*.

  Every row ships `enabled: false`, Epoch's included (ADR-0084 decision 4).
  Its CC-BY is the least burdensome licence among the sources reviewed and is
  still an attribution obligation at the point of display, and a deployment
  that cannot accept an obligation must be able to run without the source
  rather than discover it later. `mix ixway.capabilities.seed` ingests rows either
  way — stored, superseding, inert — and turns the source on only under
  `--enable`, which is the operator saying they read the terms.

  `attribution_text` is a column rather than a string in code so it cannot
  drift from the rows it belongs to.
  """

  use Ecto.Schema

  @primary_key {:name, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "capability_sources" do
    field :display_name, :string
    field :trust_weight, :float
    field :default_provenance, :string
    field :license, :string
    field :terms_url, :string
    field :attribution_text, :string
    field :refresh_interval_s, :integer
    field :last_synced_at, :utc_datetime_usec
    field :last_sync_status, :string
    field :enabled, :boolean

    timestamps(type: :utc_datetime_usec)
  end
end
