defmodule Ixway.Observe.Output do
  @moduledoc """
  One concrete thing a session produced — a commit, a pull request, a merge,
  a file, a deployment — derived at accretion from `tool_calls` and the
  content in hand (ADR-0067).

  An output is durable in a way a `work_product` is not: it exists without
  an extraction backend, survives relabeling, and re-anchors across a
  thread reset by `(session_id, tool_use_id)` rather than by the row ids
  that reset re-mints. `locator` is the canonical string (a sha, an absolute
  URL, a repo-relative path, or — when a producing call's result carried no
  locator at all — the clipped command), and `confidence` says how it was
  read: `exact` from the producer's own result, `inferred` from the input
  alone or from a neighbouring line, `reported` by a client.

  Home prefixes are stripped and paths made repo-relative *before* a row is
  written; `title` and `evidence` are free text and exist only while
  `outputs.free_text` is on (`Ixway.Observe.Outputs`).
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  @kinds ~w(commit pull_request merge tag release file document deployment message ticket page data_change)
  @locator_kinds ~w(sha url path key command)
  @provenances ~w(result input client llm resolved)
  @confidences ~w(exact inferred reported)

  schema "outputs" do
    field :project_id, :binary_id
    field :session_id, :binary_id
    field :agent_id, :binary_id
    field :turn_id, :binary_id
    field :tool_call_id, :binary_id
    field :tool_use_id, :string
    field :kind, :string
    field :locator_kind, :string
    field :locator, :string
    field :repository, :string
    field :workspace, :string
    field :branch, :string
    field :title, :string
    field :provenance, :string
    field :confidence, :string
    field :evidence, :map, default: %{}
    field :observed_at, :utc_datetime_usec
    field :resolution, :map

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The closed list of output kinds."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The closed list of locator kinds."
  @spec locator_kinds() :: [String.t()]
  def locator_kinds, do: @locator_kinds

  @doc "The closed list of provenances."
  @spec provenances() :: [String.t()]
  def provenances, do: @provenances

  @doc "The closed list of confidences."
  @spec confidences() :: [String.t()]
  def confidences, do: @confidences
end
