defmodule Ixway.Capabilities.ModelAlias do
  @moduledoc """
  The join from a publisher's spelling to a model id this deployment knows.

  `model_ref` NULL means **unresolved, deliberately**: the
  label was seen, recorded, and matched nothing, which is a listing for an
  operator rather than a gap to guess across. `match_method` on such a row is
  the last method attempted.

  Only two of the four methods route. `exact` and `catalog_alias` are string
  identities; `operator_mapped` is a person writing the pair down with
  `mix ixway.capabilities.alias`. `proposed_fuzzy` is a heuristic's candidate
  — stored with its confidence, listed by the seed's summary, and **never
  consumed** by `Ixway.Capabilities.Projection` or by any seed until an
  operator promotes it, because a near-miss between a model and its `-codex`
  sibling routes coding traffic on the wrong model's score and looks like the
  router being bad rather than a string bug (ADR-0084 decision 3).
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "capability_model_aliases" do
    field :source, :string
    field :source_model_label, :string
    field :model_ref, :string
    field :match_method, :string
    field :confidence, :float
    field :resolved_by, :string

    timestamps(type: :utc_datetime_usec)
  end
end
