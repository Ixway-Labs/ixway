defmodule Ixway.Org.Unit do
  @moduledoc """
  One node of the org tree.

  Arbitrary depth: `kind` (`org`, `department`, `team`, `custom`) is a label
  for the reader, not a level the schema enforces, so a three-level company
  and a nine-level one use the same table. `path` is materialized —
  `/engineering/platform` — unique per project, and is what makes "this unit
  and everything under it" a prefix match rather than a recursive query.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Execution.Project

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @kinds ~w(org department team custom)
  @statuses ~w(active retired)

  @type t :: %__MODULE__{}

  schema "org_units" do
    field :project_id, :binary_id
    field :parent_id, :binary_id
    field :kind, :string, default: "custom"
    field :name, :string
    field :path, :string
    field :status, :string, default: "active"
    # Whether every member of the unit exists as a principal — the people
    # who never use AI included. Adoption is shown only when this is set.
    field :roster_complete, :boolean, default: false
    # ADR-0086: the intent a member principal's keys route through when
    # neither the key nor the principal carries a default. Inherited down the
    # tree — the nearest ancestor with one wins — by `Ixway.Org.RoutingPolicy`,
    # off the request path.
    field :default_intent, :string
    # ADR-0090 decisions 1 and 2: an override claims every key beneath this
    # unit, and among overrides the *least* specific wins — so a root
    # override beats a team's and a team cannot carve itself out of one.
    field :default_intent_override, :boolean, default: false

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The unit kinds, in display order."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  The changeset. `parent_path` is the parent's materialized path (`nil` for a
  root); the caller looks it up so this stays pure.
  """
  @spec changeset(unit :: t(), attrs :: map(), parent_path :: String.t() | nil) ::
          Ecto.Changeset.t()
  def changeset(unit, attrs, parent_path \\ nil) do
    unit
    |> cast(attrs, [
      :project_id,
      :parent_id,
      :kind,
      :name,
      :status,
      :roster_complete,
      :default_intent,
      :default_intent_override
    ])
    |> put_default(:project_id, Project.default_id())
    |> validate_required([:project_id, :kind, :name])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:status, @statuses)
    |> validate_length(:name, min: 1, max: 255)
    |> validate_project_immutable()
    |> validate_format(:name, ~r{^[^/]+$}, message: "cannot contain a slash")
    |> put_path(parent_path)
    |> unique_constraint([:project_id, :path],
      error_key: :path,
      message: "already exists under this parent"
    )
    |> check_constraint(:kind, name: :org_units_kind_check)
    |> check_constraint(:status, name: :org_units_status_check)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:parent_id)
    |> foreign_key_constraint(:parent_id, name: :org_units_parent_project_fkey)
  end

  defp validate_project_immutable(changeset) do
    case fetch_change(changeset, :project_id) do
      {:ok, project_id} when changeset.data.__meta__.state == :loaded ->
        if project_id == changeset.data.project_id,
          do: changeset,
          else: add_error(changeset, :project_id, "cannot change after creation")

      _ ->
        changeset
    end
  end

  defp put_path(changeset, parent_path) do
    case get_field(changeset, :name) do
      nil -> changeset
      name -> put_change(changeset, :path, (parent_path || "") <> "/" <> slug(name))
    end
  end

  @doc """
  One path segment for a unit name. Lower-cased, spaces to dashes: a path is
  an address, not a label, and `Platform Eng` and `platform-eng` naming two
  different units is the confusion a materialized path exists to remove.
  """
  @spec slug(name :: String.t()) :: String.t()
  def slug(name) do
    name
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/\s+/, "-")
  end

  defp put_default(changeset, field, default) do
    case get_field(changeset, field) do
      nil -> put_change(changeset, field, default)
      _present -> changeset
    end
  end
end
