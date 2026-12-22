defmodule Ixway.Automation do
  @moduledoc """
  Scoped platform API keys, separate from inference credentials.

  Browser-issued keys remain bounded by their active human custodian's current
  permissions and project access. Lifecycle changes require current human
  owner/operator authority and fresh privileged authentication; ongoing service
  use does not depend on the custodian keeping a browser session open.

  An explicitly nil `expires_at` means no automatic expiry. New browser-managed
  credentials must supply either that choice or a future expiry; omitted and
  blank dates never silently create a key without expiry. Revocation, rotation,
  scope and current custody checks apply to credentials with either lifetime.

  The trusted deployment CLI retains recovery-owned automation. Browser callers
  cannot select deployment custody or replace an immutable human custodian.
  Only hashes are persisted; create and rotate return the plaintext once.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.{Scope, User}
  alias Ixway.Execution.Project

  defmodule Identity do
    @moduledoc """
    Persisted named platform authority returned by the trusted CLI compatibility
    APIs. Browser management APIs return safe metadata maps instead of this schema.
    Tokens are represented only by redacted hashes; plaintext is never persisted.
    Use `Ixway.Automation` for checked lifecycle mutations and authentication.
    """
    use Ecto.Schema
    @primary_key {:id, :binary_id, autogenerate: true}
    @type t :: %__MODULE__{}
    schema "automation_identities" do
      field :name, :string
      field :token_hash, :binary, redact: true
      field :actions, {:array, :string}, default: []
      field :project_ids, {:array, :binary_id}, default: []
      field :global, :boolean, default: false
      field :status, :string, default: "active"
      field :expires_at, :utc_datetime
      field :revision, :integer, default: 1
      field :custody_kind, :string, default: "deployment"
      field :custodian_user_id, :binary_id
      field :rotated_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end
  end

  @doc "Returns the topic used to invalidate automation credentials."
  @spec topic() :: String.t()
  def topic, do: "ixway:automation"

  @spec list_keys(scope :: Scope.t() | nil) :: [map()]
  defdelegate list_keys(scope), to: __MODULE__, as: :list

  @spec create_key(scope :: Scope.t() | nil, attrs :: map()) ::
          {:ok, map(), String.t()} | {:error, term()}
  defdelegate create_key(scope, attrs), to: __MODULE__, as: :create

  @spec update_key(
          scope :: Scope.t() | nil,
          id :: Ecto.UUID.t(),
          attrs :: map(),
          revision :: integer()
        ) ::
          {:ok, map()} | {:error, term()}
  defdelegate update_key(scope, id, attrs, revision), to: __MODULE__, as: :update

  @spec rotate_key(scope :: Scope.t() | nil, id :: Ecto.UUID.t(), revision :: integer()) ::
          {:ok, map(), String.t()} | {:error, term()}
  defdelegate rotate_key(scope, id, revision), to: __MODULE__, as: :rotate

  @spec revoke_key(scope :: Scope.t() | nil, id :: Ecto.UUID.t(), revision :: integer()) ::
          {:ok, map()} | {:error, term()}
  defdelegate revoke_key(scope, id, revision), to: __MODULE__, as: :revoke

  @doc "Explicit platform capabilities; none admits inference requests."
  @spec scope_choices() :: [map()]
  def scope_choices do
    [
      choice(:query_read, "Query data", "Run queries within authorized projects."),
      choice(:aggregate_read, "Read aggregates", "Read spend and usage totals."),
      choice(:people_read, "Read people", "Disclose identities in authorized project data."),
      choice(:content_read, "Read content", "Disclose retained request and response content."),
      choice(
        :export_aggregate,
        "Export aggregates",
        "Context capability; no platform HTTP export endpoint is currently available."
      ),
      choice(
        :export_content,
        "Export content",
        "Context capability; no platform HTTP export endpoint is currently available."
      ),
      choice(
        :credential_issue,
        "Manage inference keys",
        "Issue and manage bounded inference credentials."
      ),
      choice(
        :project_configure,
        "Configure projects",
        "Manage projects and organization mappings."
      ),
      choice(
        :access_manage,
        "Manage access",
        "Context capability; no platform HTTP account-management endpoint is currently available."
      ),
      choice(:secret_manage, "Manage secrets", "Manage deployment provider credentials."),
      choice(:maintenance_run, "Run maintenance", "Start deployment maintenance operations."),
      choice(:operator_read, "Read deployment", "Read deployment administration data."),
      choice(:operator_manage, "Manage deployment", "Change deployment administration settings.")
    ]
  end

  @doc "Safe metadata for current human deployment administrators; fresh assurance is not needed to read."
  @spec list(scope :: Scope.t() | nil) :: [map()]
  def list(scope) do
    if manager?(scope, :operator_read),
      do:
        Repo.all(from i in Identity, order_by: [desc: i.inserted_at, asc: i.id])
        |> Enum.map(&metadata/1),
      else: []
  end

  @doc "Create a key with immutable custody assigned to the current authenticated human issuer."
  @spec create(scope :: Scope.t() | nil, attrs :: map()) ::
          {:ok, map(), String.t()} | {:error, term()}
  def create(scope, attrs) when is_map(attrs) do
    checked(scope, :platform_key_create, nil, fn ->
      current = Access.current(scope)
      token = new_token()

      cs =
        %Identity{custody_kind: "human", custodian_user_id: current.user.id}
        |> key_changeset(attrs)
        |> Ecto.Changeset.put_change(:token_hash, hash(token))
        |> validate_scope(current)

      with {:ok, identity} <- Repo.insert(cs) do
        finish(scope, :platform_key_create, identity)
        {:ok, metadata(identity), token}
      end
    end)
  end

  def create(_scope, _attrs), do: {:error, :invalid_input}

  @doc "Update explicit scopes, name or expiry using the displayed revision. Custody cannot change."
  @spec update(
          scope :: Scope.t() | nil,
          id :: Ecto.UUID.t(),
          attrs :: map(),
          revision :: integer()
        ) ::
          {:ok, map()} | {:error, term()}
  def update(scope, id, attrs, revision) when is_map(attrs) do
    checked(scope, :platform_key_update, id, fn ->
      with {:ok, identity} <- editable_identity(id, revision),
           {:ok, custodian} <- issuance_custodian(identity),
           cs =
             identity
             |> key_changeset(attrs)
             |> validate_scope(Access.current(scope))
             |> validate_scope(custodian)
             |> Ecto.Changeset.put_change(:revision, identity.revision + 1),
           {:ok, updated} <- Repo.update(cs) do
        finish(scope, :platform_key_update, updated)
        {:ok, metadata(updated)}
      end
    end)
  end

  def update(_scope, _id, _attrs, _revision), do: {:error, :invalid_input}

  @doc "Rotate an active key; its old token and authenticated revision immediately lose authority."
  @spec rotate(scope :: Scope.t() | nil, id :: Ecto.UUID.t(), revision :: integer()) ::
          {:ok, map(), String.t()} | {:error, term()}
  def rotate(scope, id, revision) do
    checked(scope, :platform_key_rotate, id, fn ->
      with {:ok, identity} <- editable_identity(id, revision),
           true <- effective_status(identity) == "active" do
        rotate_identity(scope, identity)
      else
        false -> {:error, :inactive_custodian}
        {:error, _} = error -> error
      end
    end)
  end

  @doc "Revoke a key, including expired or blocked keys, using the displayed revision."
  @spec revoke(scope :: Scope.t() | nil, id :: Ecto.UUID.t(), revision :: integer()) ::
          {:ok, map()} | {:error, term()}
  def revoke(scope, id, revision) do
    checked(scope, :platform_key_revoke, id, fn ->
      with {:ok, identity} <- matching_identity(id, revision),
           {:ok, updated} <- revoke_identity(identity, scope, :platform_key_revoke),
           do: {:ok, metadata(updated)}
    end)
  end

  @doc "Operator CLI seam. Plaintext is returned once; never persisted or audited."
  @spec provision(
          name :: String.t(),
          actions :: [atom() | String.t()],
          project_ids :: [Ecto.UUID.t()],
          expires_at :: DateTime.t(),
          opts :: keyword()
        ) ::
          {:ok, Identity.t(), String.t()} | {:error, term()}
  def provision(name, actions, project_ids, expires_at, opts \\ []) do
    token = "ixa_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    attrs = %{
      name: name,
      actions: Enum.map(actions, &to_string/1),
      project_ids: project_ids,
      expires_at: expires_at,
      global: Keyword.get(opts, :global, false),
      token_hash: hash(token)
    }

    cs =
      %Identity{}
      |> Ecto.Changeset.cast(attrs, [
        :name,
        :actions,
        :project_ids,
        :expires_at,
        :global,
        :token_hash
      ])
      |> Ecto.Changeset.validate_required([:name, :actions, :expires_at, :token_hash])
      |> Ecto.Changeset.validate_subset(:actions, Enum.map(Access.actions(), &to_string/1))
      |> Ecto.Changeset.unique_constraint(:name)

    with %DateTime{} <- expires_at,
         true <- DateTime.after?(expires_at, DateTime.utc_now()),
         {:ok, row} <- Repo.insert(cs) do
      Access.audit(Access.deployment_operator(), :automation_provision, row.id, :allowed)
      {:ok, row, token}
    else
      false -> {:error, :invalid_expiry}
      {:error, _} = error -> error
      _ -> {:error, :invalid_expiry}
    end
  end

  @doc "Resolves a valid platform API token to its current service scope."
  @spec authenticate(token :: term()) :: Scope.t() | nil
  def authenticate("ixa_" <> suffix = token) when byte_size(suffix) == 43 do
    case Repo.get_by(Identity, token_hash: hash(token)) do
      nil -> nil
      identity -> scope_for_identity(identity, identity.revision)
    end
  end

  def authenticate(_), do: nil

  @doc "Checks the automation identity and optional revision before returning its service scope."
  @spec current_scope(id :: term(), revision :: integer() | nil) :: Scope.t() | nil
  def current_scope(id, revision \\ nil) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Identity{} = identity <- Repo.get(Identity, id) do
      scope_for_identity(identity, revision)
    else
      _ -> nil
    end
  end

  defp scope_for_identity(identity, revision) do
    with %Identity{status: "active"} <- identity,
         true <- is_nil(revision) or identity.revision == revision,
         true <- unexpired?(identity),
         true <- custody_current?(identity) do
      %Scope{
        actor_type: :service,
        actor_id: identity.id,
        role: "automation",
        access_version: identity.revision,
        permissions: MapSet.new(effective_actions(identity))
      }
    else
      _ -> nil
    end
  end

  @doc "Checks the service’s permitted actions and project boundary."
  @spec allowed?(scope :: Scope.t() | nil, action :: atom(), project_id :: Ecto.UUID.t() | nil) ::
          boolean()
  def allowed?(
        %Scope{actor_type: :service, actor_id: id, access_version: revision},
        action,
        project_id
      ) do
    case get_identity(id) do
      %Identity{status: "active"} = identity ->
        action in Access.actions() and (is_nil(revision) or identity.revision == revision) and
          permitted_identity?(identity, action) and permitted_project?(identity, project_id) and
          custody_allows?(identity, action, project_id)

      _ ->
        false
    end
  end

  def allowed?(_scope, _action, _project_id), do: false

  defp permitted_identity?(identity, action),
    do:
      unexpired?(identity) and
        to_string(action) in identity.actions

  defp permitted_project?(identity, nil), do: identity.global

  defp permitted_project?(identity, project_id),
    do: (identity.global or project_id in identity.project_ids) and active_project?(project_id)

  defp active_project?(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Repo.exists?(from p in Project, where: p.id == ^id and p.status == "active")

      _ ->
        false
    end
  end

  @doc "Returns the projects available to the current service revision for an action."
  @spec projects(scope :: Scope.t() | nil, action :: atom()) :: [Ecto.UUID.t()]
  def projects(%Scope{actor_type: :service, actor_id: id, access_version: revision}, action) do
    case get_identity(id) do
      %Identity{status: "active"} = i ->
        if identity_permission?(i, action, revision) do
          from(p in Project, where: p.status == "active", select: p.id)
          |> Repo.all()
          |> Enum.filter(&((i.global or &1 in i.project_ids) and custody_allows?(i, action, &1)))
        else
          []
        end

      _ ->
        []
    end
  end

  def projects(_scope, _action), do: []

  defp identity_permission?(identity, action, revision),
    do:
      action in Access.actions() and (is_nil(revision) or identity.revision == revision) and
        permitted_identity?(identity, action)

  @doc "Revokes the expected automation identity revision under deployment recovery authority."
  @spec revoke(id :: Ecto.UUID.t(), revision :: integer()) ::
          {:ok, Identity.t()} | {:error, term()}
  def revoke(id, revision) do
    Repo.transact(fn ->
      Access.lock!()

      with {:ok, identity} <- matching_identity(id, revision),
           do: revoke_identity(identity, Access.deployment_operator(), :automation_revoke)
    end)
  end

  defp rotate_identity(scope, identity) do
    token = new_token()

    with {:ok, updated} <-
           Repo.update(
             Ecto.Changeset.change(identity,
               token_hash: hash(token),
               revision: identity.revision + 1,
               rotated_at: now()
             )
           ) do
      finish(scope, :platform_key_rotate, updated)
      {:ok, metadata(updated), token}
    end
  end

  defp revoke_identity(%Identity{status: "revoked"}, _scope, _action), do: {:error, :revoked}

  defp revoke_identity(%Identity{revision: revision} = identity, scope, action) do
    with {:ok, updated} <-
           Repo.update(Ecto.Changeset.change(identity, status: "revoked", revision: revision + 1)) do
      finish(scope, action, updated)
      {:ok, updated}
    end
  end

  defp checked(scope, action, resource, fun),
    do:
      Commands.run(scope, &manager?(&1, :operator_manage), fun, fn -> {:error, :forbidden} end, %{
        action: action,
        resource: resource
      })

  defp manager?(scope, action) do
    case Access.current(scope) do
      %Scope{actor_type: :human, role: role} = current when role in ~w(owner operator) ->
        Access.allowed?(current, action)

      _ ->
        false
    end
  end

  defp key_changeset(identity, attrs) do
    attrs =
      for field <- [:name, :actions, :project_ids, :global, :expires_at],
          Map.has_key?(attrs, field) or Map.has_key?(attrs, to_string(field)),
          into: %{},
          do: {field, Map.get(attrs, to_string(field), Map.get(attrs, field))}

    attrs =
      case Map.get(attrs, :actions) do
        actions when is_list(actions) ->
          Map.put(
            attrs,
            :actions,
            Enum.map(actions, fn
              value when is_atom(value) or is_binary(value) -> to_string(value)
              value -> value
            end)
          )

        _ ->
          attrs
      end

    identity
    |> Ecto.Changeset.cast(attrs, [:name, :actions, :project_ids, :global, :expires_at])
    |> Ecto.Changeset.validate_required([:name, :actions, :project_ids, :global])
    |> validate_expiry_selection(identity, attrs)
    |> require_actions()
    |> Ecto.Changeset.update_change(:name, &String.trim/1)
    |> Ecto.Changeset.validate_length(:name, min: 1, max: 120, count: :codepoints)
    |> Ecto.Changeset.validate_length(:actions, min: 1, max: 20)
    |> Ecto.Changeset.validate_subset(:actions, Enum.map(scope_choices(), & &1.action))
    |> Ecto.Changeset.update_change(:actions, &(Enum.uniq(&1) |> Enum.sort()))
    |> Ecto.Changeset.update_change(:project_ids, &(Enum.uniq(&1) |> Enum.sort()))
    |> validate_expiry()
    |> Ecto.Changeset.unique_constraint(:name)
    |> Ecto.Changeset.unique_constraint(:token_hash)
    |> Ecto.Changeset.foreign_key_constraint(:custodian_user_id)
    |> Ecto.Changeset.check_constraint(:custody_kind, name: :automation_custody_consistent)
  end

  defp require_actions(cs) do
    if Ecto.Changeset.get_field(cs, :actions) == [],
      do: Ecto.Changeset.add_error(cs, :actions, "select at least one capability"),
      else: cs
  end

  defp validate_expiry_selection(cs, identity, attrs) do
    cond do
      not Map.has_key?(attrs, :expires_at) and Ecto.get_meta(identity, :state) == :built ->
        Ecto.Changeset.add_error(
          cs,
          :expires_at,
          "choose an expiry date or explicitly select never expire"
        )

      Map.has_key?(attrs, :expires_at) and not is_nil(attrs.expires_at) and
          is_nil(Ecto.Changeset.get_field(cs, :expires_at)) ->
        Ecto.Changeset.add_error(
          cs,
          :expires_at,
          "choose an expiry date or explicitly select never expire"
        )

      true ->
        cs
    end
  end

  defp validate_expiry(cs) do
    case Ecto.Changeset.get_field(cs, :expires_at) do
      %DateTime{} = expiry ->
        if DateTime.after?(expiry, now()) and DateTime.diff(expiry, now()) <= 365 * 86_400,
          do: cs,
          else:
            Ecto.Changeset.add_error(cs, :expires_at, "must be in the future and within 365 days")

      _ ->
        cs
    end
  end

  defp validate_scope(cs, custodian) do
    actions = Ecto.Changeset.get_field(cs, :actions, [])
    global = Ecto.Changeset.get_field(cs, :global, false)
    projects = Ecto.Changeset.get_field(cs, :project_ids, [])

    cond do
      not cs.valid? ->
        cs

      not global and projects == [] ->
        Ecto.Changeset.add_error(cs, :project_ids, "select at least one active project")

      not all_active_projects?(projects) ->
        Ecto.Changeset.add_error(cs, :project_ids, "contains an inactive or unknown project")

      not scope_subset?(custodian, actions, projects, global) ->
        Ecto.Changeset.add_error(cs, :actions, "exceeds current custodian or issuer permissions")

      true ->
        cs
    end
  end

  defp all_active_projects?(projects) do
    if Enum.all?(projects, &match?({:ok, _}, Ecto.UUID.cast(&1))) do
      active =
        Repo.all(
          from p in Project, where: p.id in ^projects and p.status == "active", select: p.id
        )

      Enum.all?(projects, &(&1 in active))
    else
      false
    end
  end

  defp scope_subset?(%Scope{actor_type: :system}, _actions, _projects, _global), do: true

  defp scope_subset?(%Scope{actor_type: :human} = custodian, actions, projects, global) do
    action_map = Map.new(Access.actions(), &{to_string(&1), &1})
    populations = if global, do: [nil], else: projects

    Enum.all?(actions, fn value ->
      action = Map.get(action_map, value)

      not is_nil(action) and
        Enum.all?(populations, &policy_allows?(custodian, action, &1, global))
    end)
  end

  defp scope_subset?(_scope, _actions, _projects, _global), do: false

  defp policy_allows?(custodian, action, nil, true),
    do: custodian.role in ~w(owner operator) and MapSet.member?(custodian.permissions, action)

  defp policy_allows?(custodian, action, project_id, _global),
    do: project_id in Access.projects(custodian, action)

  defp custody_allows?(
         %Identity{custody_kind: "deployment", custodian_user_id: nil},
         _action,
         _project
       ),
       do: Ixway.ManagedAuthority.installation?()

  defp custody_allows?(%Identity{custody_kind: "human"} = identity, action, project_id) do
    with %Scope{actor_type: :human} = custodian <- Access.scope(%{id: identity.custodian_user_id}),
         true <- not identity.global or custodian.role in ~w(owner operator),
         do: policy_allows?(custodian, action, project_id, identity.global),
         else: (_ -> false)
  end

  defp custody_allows?(_identity, _action, _project), do: false

  defp custody_current?(%Identity{custody_kind: "deployment", custodian_user_id: nil}),
    do: Ixway.ManagedAuthority.installation?()

  defp custody_current?(%Identity{custody_kind: "human"} = identity),
    do: effective_actions(identity) != []

  defp custody_current?(_identity), do: false

  defp effective_actions(identity) do
    Access.actions()
    |> Enum.filter(fn action ->
      to_string(action) in identity.actions and effective_action?(identity, action)
    end)
  end

  defp effective_action?(%Identity{global: true} = identity, action),
    do: custody_allows?(identity, action, nil)

  defp effective_action?(identity, action),
    do:
      Enum.any?(
        identity.project_ids,
        &(active_project?(&1) and custody_allows?(identity, action, &1))
      )

  defp matching_identity(id, revision) do
    case get_identity(id) do
      nil -> {:error, :not_found}
      %Identity{revision: ^revision} = identity -> {:ok, identity}
      _ -> {:error, :stale_version}
    end
  end

  defp editable_identity(id, revision) do
    with {:ok, identity} <- matching_identity(id, revision),
         do: if(identity.status == "active", do: {:ok, identity}, else: {:error, :revoked})
  end

  defp get_identity(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Identity, id)
      _ -> nil
    end
  end

  defp issuance_custodian(%Identity{custody_kind: "deployment"}),
    do: {:ok, Access.deployment_operator()}

  defp issuance_custodian(%Identity{custody_kind: "human", custodian_user_id: id}) do
    case Access.scope(%{id: id}) do
      %Scope{} = current -> {:ok, current}
      _ -> {:error, :inactive_custodian}
    end
  end

  defp finish(scope, action, identity) do
    {:ok, _} = Access.audit(scope, action, identity.id, :allowed, %{version: identity.revision})

    Commands.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ixway.PubSub, topic(), {:platform_keys_changed, identity.id})
    end)

    :ok
  end

  defp metadata(identity) do
    custodian = identity.custodian_user_id && Repo.get(User, identity.custodian_user_id)

    identity
    |> Map.take([
      :id,
      :name,
      :actions,
      :project_ids,
      :global,
      :status,
      :expires_at,
      :revision,
      :custody_kind,
      :custodian_user_id,
      :inserted_at,
      :updated_at,
      :rotated_at
    ])
    |> Map.put(:custodian_email, custodian && custodian.email)
    |> Map.put(:effective_status, effective_status(identity))
    |> Map.put(:effective_actions, Enum.map(effective_actions(identity), &to_string/1))
  end

  defp effective_status(%Identity{status: "revoked"}), do: "revoked"

  defp effective_status(identity) do
    cond do
      not unexpired?(identity) -> "expired"
      not custody_current?(identity) -> "blocked"
      true -> "active"
    end
  end

  defp choice(action, label, description),
    do: %{action: to_string(action), label: label, description: description}

  defp unexpired?(%Identity{expires_at: nil}), do: true
  defp unexpired?(%Identity{expires_at: %DateTime{} = expiry}), do: DateTime.after?(expiry, now())
  defp unexpired?(_identity), do: false

  defp new_token, do: "ixa_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  defp now, do: DateTime.utc_now(:second)
  defp hash(token), do: :crypto.hash(:sha256, token)
end
