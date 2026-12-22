defmodule Ixway.Admin do
  @moduledoc "The shared administration API used by HTTP, LiveView, and Mix consumers."

  alias Ixway.Execution
  alias Ixway.Gateway.Keys
  alias Ixway.Harness
  alias Ixway.Operability.Webhooks
  alias Ixway.Operator.{Operations, Secrets, Settings}
  alias Ixway.Org
  alias Ixway.Pricing.Table

  # A minted key gets its principal at once, not at the next boot: the
  # Spend page would otherwise show its first requests as unattributed until
  # a restart.
  @doc "Issues a system key and creates its attribution principal before returning the plaintext token."
  @spec create_key(map()) ::
          {:ok, Ixway.Gateway.Key.t(), String.t()} | {:error, Ecto.Changeset.t()}
  def create_key(attrs) do
    with {:ok, key, token} <- Keys.create_key(attrs) do
      :ok = Org.ensure_key_principal(key)
      {:ok, key, token}
    end
  end

  defdelegate update_key(name, attrs), to: Keys
  defdelegate revoke_key(name), to: Keys
  defdelegate list_keys(), to: Keys
  defdelegate create_project(scope, attrs), to: Execution
  defdelegate update_project(scope, project_id, attrs), to: Execution
  defdelegate list_projects(scope), to: Execution
  defdelegate create_harness_bundle(scope, attrs), to: Harness, as: :create_bundle

  defdelegate create_telemetry_credential(scope, project_id, attrs),
    to: Execution,
    as: :create_credential

  defdelegate list_telemetry_credentials(scope, project_id), to: Execution, as: :list_credentials

  defdelegate revoke_telemetry_credential(scope, project_id, id),
    to: Execution,
    as: :revoke_credential

  defdelegate create_project(attrs), to: Execution
  defdelegate update_project(project_id, attrs), to: Execution
  defdelegate list_projects(), to: Execution
  defdelegate create_harness_bundle(attrs), to: Harness, as: :create_bundle

  defdelegate create_telemetry_credential(project_id, attrs),
    to: Execution,
    as: :create_credential

  defdelegate list_telemetry_credentials(project_id), to: Execution, as: :list_credentials

  defdelegate revoke_telemetry_credential(project_id, credential_id),
    to: Execution,
    as: :revoke_credential

  defdelegate declare_price(attrs), to: Table, as: :declare
  defdelegate create_webhook(attrs), to: Webhooks, as: :create_endpoint
  defdelegate list_settings(), to: Settings, as: :catalog
  defdelegate org_roster(), to: Org, as: :roster
  defdelegate org_tree(), to: Org, as: :tree
  defdelegate list_principals(), to: Org
  defdelegate create_principal(attrs), to: Org
  defdelegate update_principal(id, attrs), to: Org
  defdelegate list_units(), to: Org
  defdelegate create_unit(attrs), to: Org
  defdelegate update_unit(id, attrs), to: Org
  defdelegate list_memberships(principal_id), to: Org
  defdelegate create_membership(attrs), to: Org
  defdelegate end_membership(id), to: Org
  defdelegate list_identities(opts \\ []), to: Org
  defdelegate claim_identity(attrs), to: Org
  defdelegate release_identity(id), to: Org
  defdelegate list_secrets(), to: Secrets, as: :list
  defdelegate list_operations(), to: Operations, as: :list

  @doc "Persists an operator setting with its actor and change source."
  @spec put_setting(String.t(), term(), binary() | nil, String.t()) :: tuple()
  def put_setting(key, value, actor_id \\ nil, source \\ "internal"),
    do: Settings.put(key, value, actor_id, source)

  @doc "Removes an operator override so the underlying setting applies again."
  @spec reset_setting(String.t(), binary() | nil, String.t()) :: tuple()
  def reset_setting(key, actor_id \\ nil, source \\ "internal"),
    do: Settings.reset(key, actor_id, source)

  @doc "Stores a credential, using the authority-checked writer when given a caller scope."
  @spec put_secret(
          scope_or_attrs :: Ixway.Accounts.Scope.t() | map(),
          attrs_or_actor :: map() | binary() | nil,
          source :: String.t()
        ) :: tuple()
  def put_secret(attrs, actor_id \\ nil, source \\ "internal")

  def put_secret(%Ixway.Accounts.Scope{} = scope, attrs, source),
    do: Secrets.put_checked(scope, attrs, source)

  def put_secret(attrs, actor_id, source),
    do: Secrets.put(attrs, actor_id, source)

  @doc "Removes an unused credential, rechecking authority when invoked with a scope."
  @spec delete_secret(
          scope_or_name :: Ixway.Accounts.Scope.t() | String.t(),
          name_or_actor :: String.t() | binary() | nil,
          source :: String.t()
        ) :: tuple()
  def delete_secret(name, actor_id \\ nil, source \\ "internal")

  def delete_secret(%Ixway.Accounts.Scope{} = scope, name, source),
    do: Secrets.delete_checked(scope, name, source)

  def delete_secret(name, actor_id, source),
    do: Secrets.delete(name, actor_id, source)

  @doc "Enqueues an allowlisted maintenance operation under a scope or internal actor."
  @spec request_operation(String.t(), map(), binary() | nil, String.t()) :: tuple()
  @spec request_operation(Ixway.Accounts.Scope.t(), String.t(), map(), String.t()) :: tuple()
  def request_operation(kind, params, actor_id \\ nil, source \\ "internal")

  def request_operation(%Ixway.Accounts.Scope{} = scope, kind, params, source),
    do: Operations.request(scope, kind, params, source)

  def request_operation(kind, params, actor_id, source),
    do: Operations.request(kind, params, actor_id, source)

  defdelegate cancel_operation(operation_id), to: Operations, as: :cancel
  defdelegate cancel_operation(scope, operation_id), to: Operations, as: :cancel
  defdelegate confirm_worker_stopped(scope, operation_id), to: Operations

  @doc "Checked key issuance for an authenticated human or named service."
  @spec create_key(scope :: Ixway.Accounts.Scope.t() | nil, attrs :: map()) ::
          {:ok, Ixway.Gateway.Key.t(), String.t()} | {:error, term()}
  def create_key(scope, attrs) do
    with {:ok, key, token} <- Keys.create_key(scope, attrs) do
      :ok = Org.ensure_key_principal(key)
      {:ok, key, token}
    end
  end

  defdelegate update_key(scope, name, attrs, expected_version), to: Keys
  defdelegate update_key(scope, name, attrs), to: Keys
  defdelegate revoke_key(scope, name), to: Keys
  defdelegate list_keys(scope), to: Keys
end
