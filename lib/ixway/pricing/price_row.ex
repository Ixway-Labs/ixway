defmodule Ixway.Pricing.PriceRow do
  @moduledoc """
  One effective-dated price fact: `pattern × usage_type × [effective_from,
  effective_to) → usd_per_million`, with provenance.

  Patterns are model ids with an optional trailing `*`. `backend_id` scopes a
  row to one deployment (per-deployment pricing); nil rows apply to
  any backend.
  """

  use Ecto.Schema

  import Ecto.Query
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}

  # `web_search` is a per-call fee meter (ADR-0277): its `usd_per_million` is
  # dollars per million searches, so a line item's `tokens` are calls.
  @usage_types ~w(input output cache_read cache_write cache_write_5m cache_write_1h web_search)
  @provenances ~w(catalog override negotiated amortized)

  # A hand-entered rate has to say where it came from — a contract id, an
  # amendment, a ticket. `catalog` and `amortized` rows are exempt because
  # their source *is* the mechanism that wrote them (llm_db, the on-prem cost
  # model); a `negotiated` or `override` row is somebody typing a number, and
  # a number nobody can trace back is the one an auditor discounts entirely.
  @sourced_provenances ~w(override negotiated)

  schema "price_rows" do
    field :pattern, :string
    field :usage_type, :string
    field :usd_per_million, :decimal
    field :effective_from, :utc_datetime
    field :effective_to, :utc_datetime
    field :provenance, :string
    field :source_ref, :string
    field :backend_id, :string

    timestamps(type: :utc_datetime)
  end

  @typedoc "An effective-dated rate for one usage meter, optionally scoped to a backend."
  @type t :: %__MODULE__{
          pattern: String.t() | nil,
          usage_type: String.t() | nil,
          usd_per_million: Decimal.t() | nil,
          effective_from: DateTime.t() | nil,
          effective_to: DateTime.t() | nil,
          provenance: String.t() | nil,
          source_ref: String.t() | nil,
          backend_id: String.t() | nil
        }

  @doc "Lists the supported token and per-call meters for an effective-dated price."
  @spec usage_types() :: [String.t()]
  def usage_types, do: @usage_types

  @doc false
  @spec snapshot_query() :: Ecto.Query.t()
  def snapshot_query do
    from r in __MODULE__,
      select: %{
        id: r.id,
        pattern: r.pattern,
        usage_type: r.usage_type,
        usd_per_million: r.usd_per_million,
        effective_from: r.effective_from,
        effective_to: r.effective_to,
        provenance: r.provenance,
        feed: like(r.source_ref, "tariff:%"),
        backend_id: r.backend_id
      }
  end

  @doc false
  @spec changeset(row :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(row, attrs) do
    row
    |> cast(attrs, [
      :pattern,
      :usage_type,
      :usd_per_million,
      :effective_from,
      :effective_to,
      :provenance,
      :source_ref,
      :backend_id
    ])
    |> validate_required([:pattern, :usage_type, :usd_per_million, :effective_from, :provenance])
    |> validate_inclusion(:usage_type, @usage_types)
    |> validate_inclusion(:provenance, @provenances)
    |> validate_number(:usd_per_million, greater_than_or_equal_to: 0)
    |> require_source_ref()
  end

  defp require_source_ref(changeset) do
    if get_field(changeset, :provenance) in @sourced_provenances do
      validate_required(changeset, [:source_ref],
        message: "is required for a negotiated or override rate — name the contract or ticket"
      )
    else
      changeset
    end
  end
end
