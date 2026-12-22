defmodule Ixway.Observe.Extract.SessionInsight do
  @moduledoc """
  One labeled session: what it was for, how it went, and what the model was
  shown when it said so (ADR-0034).

  `session_key_hash` is the identity, exactly as `digest_hash` is for a turn
  — the label describes *content*, and `LabeledSession` carries which
  sessions hold that content. On an early deployment 111 of 235 sessions
  shared a key, so this is a measured many-to-one, not a hypothetical.

  In a scoped hybrid trial (ADR-0180), `source_digest_hash` retains the original
  session digest and `session_key_hash` includes the trial/key/connection
  revision. `model_id` and `backend_id` still name the prose generator;
  `decision` carries separate classifier provenance, metering and fallback.

  Two fields are free prose and the rest are closed axes, deliberately.
  `purpose` and `narrative` exist because no vocabulary expresses *"port the
  ADR-0033 anchor split into the audit"* — that sentence is the deliverable.
  Everything else has a small answer space and degrades to `unknown` rather
  than inventing one.

  ## The `delivered` gate

  ADR-0030's iron rule is that detectors prove existence and the labeler only
  names. `outcome` is where that rule could be lost, because a model asked
  how a session went will tend to say it went well. So `delivered` is checked
  against `hard_products` — work products a deterministic detector found or
  confirmed — and degrades to `partial` without one. It degrades; it never
  rejects the row, matching the keyword rule's "violations cost the field,
  never the row".

  The counted fields (`turns_seen`, `turns_total`, `truncated`) are not
  decoration either: a purpose inferred from 60 of 1,418 turns is a different
  claim from one inferred from all six, and the row has to be able to say so.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.{Taxonomy, Topics, WorkContext}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  @purpose_words 20
  @narrative_words 60

  schema "session_insights" do
    field :source_digest_hash, :binary
    field :decision, :map, default: %{}
    field :session_key_hash, :binary
    field :purpose, :string
    field :narrative, :string
    field :primary_activity, :string
    field :primary_domain, :string
    field :archetype, :string
    field :outcome, :string
    field :work_context, :map, default: %{"contexts" => []}
    field :topics, {:array, :string}, default: []
    field :keywords, {:array, :string}, default: []

    field :turns_seen, :integer, default: 0
    field :turns_total, :integer, default: 0
    field :turns_labeled, :integer, default: 0
    field :truncated, :boolean, default: false
    field :hard_products, :integer, default: 0

    field :model_id, :string
    field :backend_id, :string
    field :taxonomy_version, :string
    field :session_taxonomy_version, :string
    field :digest_version, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Builds the row from raw label output plus the counted facts the caller
  measured. Every axis normalizes rather than rejects; the versions are
  stamped here, never trusted from the caller.
  """
  @spec changeset(insight :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(insight, attrs) do
    normalized =
      Map.merge(attrs, %{
        primary_activity: Taxonomy.normalize_activity(Map.get(attrs, :primary_activity)),
        primary_domain: Taxonomy.normalize_domain(Map.get(attrs, :primary_domain)),
        archetype: Taxonomy.normalize_archetype(Map.get(attrs, :archetype)),
        outcome: Taxonomy.normalize_outcome(Map.get(attrs, :outcome)),
        work_context: WorkContext.normalize(Map.get(attrs, :work_context)),
        topics: Topics.normalize(Map.get(attrs, :topics), 8),
        keywords: Taxonomy.normalize_keywords(Map.get(attrs, :keywords)),
        taxonomy_version: Taxonomy.version(),
        session_taxonomy_version: Taxonomy.session_version()
      })

    insight
    |> cast(normalized, [
      :source_digest_hash,
      :decision,
      :session_key_hash,
      :purpose,
      :narrative,
      :primary_activity,
      :primary_domain,
      :archetype,
      :outcome,
      :work_context,
      :topics,
      :keywords,
      :turns_seen,
      :turns_total,
      :turns_labeled,
      :truncated,
      :hard_products,
      :model_id,
      :backend_id,
      :taxonomy_version,
      :session_taxonomy_version,
      :digest_version
    ])
    |> update_change(:purpose, &clamp_words(&1, @purpose_words))
    |> update_change(:narrative, &clamp_words(&1, @narrative_words))
    |> gate_delivered()
    |> validate_required([
      :session_key_hash,
      :purpose,
      :primary_activity,
      :primary_domain,
      :archetype,
      :outcome,
      :model_id,
      :backend_id,
      :taxonomy_version,
      :session_taxonomy_version,
      :digest_version
    ])
    |> validate_inclusion(:primary_activity, Taxonomy.activity_names())
    |> validate_inclusion(:primary_domain, Taxonomy.domain_names())
    |> validate_inclusion(:archetype, Taxonomy.archetype_names())
    |> validate_inclusion(:outcome, Taxonomy.outcome_names())
    |> unique_constraint(:session_key_hash)
  end

  # A session with no detector-proven work product did not *deliver* anything
  # this plane can point at, whatever the model concluded. Degrade to the
  # honest neighbour rather than drop the label.
  defp gate_delivered(changeset) do
    if get_field(changeset, :outcome) == "delivered" and
         (get_field(changeset, :hard_products) || 0) < 1 do
      put_change(changeset, :outcome, "partial")
    else
      changeset
    end
  end

  defp clamp_words(nil, _limit), do: nil

  defp clamp_words(text, limit) do
    words = text |> String.trim() |> String.split(~r/\s+/, trim: true)

    if length(words) <= limit do
      Enum.join(words, " ")
    else
      words |> Enum.take(limit) |> Enum.join(" ") |> Kernel.<>("…")
    end
  end
end
