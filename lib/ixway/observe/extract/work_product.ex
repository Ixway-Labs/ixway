defmodule Ixway.Observe.Extract.WorkProduct do
  @moduledoc """
  One produced thing — a commit, a document, an answered question — with the
  evidence posture that earns it a row (ADR-0030).

  `source` records how the row came to exist: `deterministic` is a detector
  hit the LLM never saw or never confirmed, `confirmed` a detector candidate
  the LLM titled, `llm` a soft kind only the model can see. The changeset
  carries the iron rule: a hard kind (`Taxonomy.hard_kind?/1`) with
  `source: "llm"` is refused — the model may title a commit, never invent
  one — as the last line of defense behind the Labeler's reconciliation.

  Rows reconciled during labeling hang off their `turn_insight_id` and are
  replaced with it on relabel; `turn_id`/`tool_call_id` are the audit's
  referential anchors and nilify on reingest like every insight reference.
  `output_id` points at the durable output the row is the label's view of
  (ADR-0067), written by `Ixway.Observe.Outputs.Link` after each label and
  by the relink backfill; it nilifies with the output.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.Taxonomy

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @sources ~w(deterministic confirmed llm)

  @type t :: %__MODULE__{}

  schema "work_products" do
    field :turn_insight_id, :binary_id
    field :turn_id, :binary_id
    field :tool_call_id, :binary_id
    field :output_id, :binary_id
    field :kind, :string
    field :title, :string
    field :detail, :string
    field :source, :string
    field :refs, :map, default: %{}

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Builds the row, refusing hard kinds without hard evidence."
  @spec changeset(product :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(product, attrs) do
    product
    |> cast(attrs, [
      :turn_insight_id,
      :turn_id,
      :tool_call_id,
      :output_id,
      :kind,
      :title,
      :detail,
      :source,
      :refs
    ])
    |> validate_required([:kind, :source])
    |> validate_inclusion(:kind, Taxonomy.kind_names())
    |> validate_inclusion(:source, @sources)
    |> validate_hard_evidence()
    |> check_constraint(:source, name: :work_products_source_known)
  end

  defp validate_hard_evidence(changeset) do
    kind = get_field(changeset, :kind)
    source = get_field(changeset, :source)

    if is_binary(kind) and Taxonomy.hard_kind?(kind) and source == "llm" do
      add_error(changeset, :source, "hard kinds require a detector or confirmed candidate")
    else
      changeset
    end
  end
end
