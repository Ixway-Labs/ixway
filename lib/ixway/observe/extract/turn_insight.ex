defmodule Ixway.Observe.Extract.TurnInsight do
  @moduledoc """
  One labeled turn: the one-line summary, the two closed axes, and the
  normalized keywords, memoized by the L0 digest hash (ADR-0030).

  `digest_hash` is the identity that matters, and since ADR-0033 the schema
  says so: this row is the label, one per digest, and `LabeledTurn` carries
  which turns it describes — many, wherever that content recurred. The row
  held a single `turn_id` until then, so a memo hit had to move the anchor
  off whichever turn had it, silently unlabeling it. Re-attachment goes by
  digest hash, never by row id, because reingest re-mints every `binary_id`.
  The row also carries its full unit of measurement — model id, backend id,
  taxonomy version — so a changed model or taxonomy makes it detectably
  stale rather than silently mixed into a rollup.

  In a scoped hybrid trial (ADR-0180), `source_digest_hash` retains the L0
  content hash and `digest_hash` includes the trial/key/connection revision.
  `model_id` and `backend_id` describe the prose generator. `decision` records
  the categorical model, judgment and ledger IDs, revisions and applied versus
  fallback axes; it also retains the generator's request identity.

  The changeset is the enforcement layer of the labeling contract: categories
  degrade to `"unknown"`, keyword violations are dropped — never the row —
  and the taxonomy version is stamped here, not trusted from the caller.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.{Taxonomy, Topics, WorkContext}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "turn_insights" do
    field :source_digest_hash, :binary
    field :decision, :map, default: %{}
    field :digest_hash, :binary
    field :summary, :string
    field :activity, :string
    field :domain, :string
    field :work_context, :map, default: %{"contexts" => []}
    field :topics, {:array, :string}, default: []
    field :keywords, {:array, :string}, default: []
    field :model_id, :string
    field :backend_id, :string
    field :taxonomy_version, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Builds the row from raw label output. Expects atom keys (the Labeler is
  the caller); `activity`, `domain`, and `keywords` may hold anything the
  backend produced — they normalize, they never reject.
  """
  @spec changeset(insight :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(insight, attrs) do
    normalized =
      Map.merge(attrs, %{
        activity: Taxonomy.normalize_activity(Map.get(attrs, :activity)),
        domain: Taxonomy.normalize_domain(Map.get(attrs, :domain)),
        work_context: WorkContext.normalize(Map.get(attrs, :work_context)),
        topics: Topics.normalize(Map.get(attrs, :topics), 5),
        keywords: Taxonomy.normalize_keywords(Map.get(attrs, :keywords)),
        taxonomy_version: Taxonomy.version()
      })

    insight
    |> cast(normalized, [
      :source_digest_hash,
      :decision,
      :digest_hash,
      :summary,
      :activity,
      :domain,
      :work_context,
      :topics,
      :keywords,
      :model_id,
      :backend_id,
      :taxonomy_version
    ])
    |> update_change(:summary, &String.trim/1)
    |> validate_required([
      :digest_hash,
      :summary,
      :activity,
      :domain,
      :model_id,
      :backend_id,
      :taxonomy_version
    ])
    |> validate_inclusion(:activity, Taxonomy.activity_names())
    |> validate_inclusion(:domain, Taxonomy.domain_names())
    |> unique_constraint(:digest_hash)
  end
end
