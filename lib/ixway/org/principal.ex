defmodule Ixway.Org.Principal do
  @moduledoc """
  Someone or something spend can be attributed to.

  A `human` is a person; an `agent` is a harness or orchestrator with its own
  virtual key (an orchestrator, a CI runner); a `service` is an ixway-owned or
  application identity (the labeler, an ADR-0049 application). All three sit
  in the same tree so a department's spend can include the agents working
  for it — `owner_principal_id` is what makes "Maya's agents" one filter.

  A principal is never deleted: the ledger's identities resolve to it at
  read time, and retiring it (`status: retired`) keeps history honest.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Execution.Project

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @kinds ~w(human agent service)
  @statuses ~w(active retired)

  @type t :: %__MODULE__{}

  schema "principals" do
    field :project_id, :binary_id
    field :kind, :string
    field :display_name, :string
    field :external_ref, :string
    field :owner_principal_id, :binary_id
    field :status, :string, default: "active"
    # ADR-0086: the intent every plain model this principal's keys request is
    # routed through, when the key itself carries no `default_intent`. Same
    # semantics as the key column — a bare intent name, blank reads as nil,
    # existence is a request-time question the Registry answers. Never read
    # on the request path: `Ixway.Org.RoutingPolicy` projects it into ETS.
    field :default_intent, :string
    # ADR-0090 decision 1: when set, this default claims every key bound to
    # this principal even where the key carries its own. Most-specific-wins
    # stays the default; this is the operator's explicit cascade.
    field :default_intent_override, :boolean, default: false
    # The signed-in account this human is (ADR-0215). Written only by
    # `link_changeset/2`, never cast from attrs: linking is its own audited
    # command, and the database keeps it unique and human-only.
    field :user_id, :binary_id

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The principal kinds, in display order."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc false
  @spec changeset(principal :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(principal, attrs) do
    principal
    |> cast(attrs, [
      :project_id,
      :kind,
      :display_name,
      :external_ref,
      :owner_principal_id,
      :status,
      :default_intent,
      :default_intent_override
    ])
    |> put_default(:project_id, Project.default_id())
    |> validate_required([:project_id, :kind, :display_name])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:status, @statuses)
    |> validate_length(:display_name, min: 1, max: 255)
    |> validate_length(:external_ref, max: 255)
    |> validate_project_immutable()
    |> validate_owner_kind()
    |> check_constraint(:kind, name: :principals_kind_check)
    |> check_constraint(:kind,
      name: :principals_user_human_check,
      message: "must remain human while linked to an account"
    )
    |> check_constraint(:status, name: :principals_status_check)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:owner_principal_id)
    |> foreign_key_constraint(:owner_principal_id, name: :principals_owner_project_fkey)
    |> check_constraint(:owner_principal_id, name: :principals_owned_service_check)
  end

  @doc """
  Links (or, with `nil`, unlinks) a signed-in account. Only a human can be
  linked; one account links to at most one principal.
  """
  @spec link_changeset(t(), user_id :: Ecto.UUID.t() | nil) :: Ecto.Changeset.t()
  def link_changeset(principal, user_id) do
    principal
    |> change(user_id: user_id)
    |> validate_linkable()
    |> foreign_key_constraint(:user_id)
    |> unique_constraint(:user_id,
      name: :principals_user_id_index,
      message: "is already linked to another principal"
    )
    |> check_constraint(:user_id,
      name: :principals_user_human_check,
      message: "only a human principal can be linked to an account"
    )
  end

  defp validate_linkable(changeset) do
    if get_field(changeset, :user_id) && get_field(changeset, :kind) != "human",
      do: add_error(changeset, :user_id, "only a human principal can be linked to an account"),
      else: changeset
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

  defp validate_owner_kind(changeset) do
    if get_field(changeset, :owner_principal_id) &&
         get_field(changeset, :kind) not in ["agent", "service"] do
      add_error(changeset, :owner_principal_id, "only agents and services can have an owner")
    else
      changeset
    end
  end

  defp put_default(changeset, field, default) do
    case get_field(changeset, field) do
      nil -> put_change(changeset, field, default)
      _present -> changeset
    end
  end
end
