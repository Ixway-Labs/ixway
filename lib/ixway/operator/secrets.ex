defmodule Ixway.Operator.Secrets do
  @moduledoc """
  Encrypted-at-rest credentials managed by the authenticated instance admin.

  Plaintext is accepted only at the write boundary, encrypted with AES-256-GCM
  under an independent, named encryption key, and
  placed in a protected ETS table for request-path reads. Listing returns only
  name, purpose, and timestamps.
  """

  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Operator.{GatewayConfig, Secret, SecretChange, SecretsCache, Settings}
  alias Ixway.Repo
  alias Ixway.Security.Keyring

  @aad "ixway/operator-secret/v1"
  @max_bytes 32 * 1_024

  @doc "Returns stored credential records in name order without decrypting them."
  @spec list() :: [Secret.t()]
  def list do
    Repo.all(from s in Secret, order_by: [asc: s.name])
  end

  @doc "Looks up a credential in the local cache without checking its purpose."
  @spec fetch(String.t()) :: {:ok, String.t()} | :error
  def fetch(name) when is_binary(name) do
    case :ets.lookup(SecretsCache.table(), name) do
      [{^name, {_purpose, value}}] -> {:ok, value}
      # Preserve the generic reader during a rolling code/cache transition.
      # Customer provider reads below never trust an unclassified old entry.
      [{^name, value}] -> {:ok, value}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Resolve a customer provider credential from one purpose-bound cache entry, without SQL."
  @spec fetch_provider(name :: String.t()) :: {:ok, String.t()} | :error
  def fetch_provider(name) when is_binary(name) do
    if String.starts_with?(name, "deployment.") do
      :error
    else
      case :ets.lookup(SecretsCache.table(), name) do
        [{^name, {"provider", value}}] -> {:ok, value}
        _ -> :error
      end
    end
  rescue
    ArgumentError -> :error
  end

  @doc false
  @spec provider_reference?(name :: String.t()) :: boolean()
  def provider_reference?(name) when is_binary(name) do
    not String.starts_with?(name, "deployment.") and
      case :ets.lookup(SecretsCache.table(), name) do
        [] -> true
        [{^name, {"provider", _value}}] -> true
        _ -> false
      end
  rescue
    ArgumentError -> false
  end

  @doc "Resolve a typed export credential. Deployment references require an explicitly deployment-owned destination."
  @spec fetch_export(name :: String.t(), opts :: keyword()) :: {:ok, String.t()} | :error
  def fetch_export(name, opts \\ []) when is_binary(name) do
    if String.starts_with?(name, "deployment.") and
         not Keyword.get(opts, :allow_deployment, false) do
      :error
    else
      case :ets.lookup(SecretsCache.table(), name) do
        [{^name, {"export", value}}] -> {:ok, value}
        _ -> :error
      end
    end
  rescue
    ArgumentError -> :error
  end

  @doc """
  Resolve the credential an operator-named destination (OTLP endpoint, trace
  export, labeling endpoint) sends, bound to one secret purpose.

  A setting only names a secret; `fetch/1` would hand any stored secret to any
  host the setting's writer chooses. This resolves only a secret stored with
  `purpose` and never a `deployment.` reference. On a managed installation
  these settings are host-owned and a customer cannot write them, so the
  host's reference resolves as it always did.
  """
  @spec fetch_destination(name :: String.t(), purpose :: String.t()) ::
          {:ok, String.t()} | :error
  def fetch_destination(name, purpose) when is_binary(name) and is_binary(purpose) do
    cond do
      Ixway.ManagedPolicy.managed?() ->
        fetch(name)

      String.starts_with?(name, "deployment.") ->
        :error

      true ->
        case :ets.lookup(SecretsCache.table(), name) do
          [{^name, {^purpose, value}}] -> {:ok, value}
          _ -> :error
        end
    end
  rescue
    ArgumentError -> :error
  end

  @doc false
  @spec provider_reference_current?(name :: String.t()) :: boolean()
  def provider_reference_current?(name) when is_binary(name) do
    not String.starts_with?(name, "deployment.") and
      case Repo.get(Secret, name) do
        nil -> true
        %{purpose: "provider"} -> true
        _ -> false
      end
  end

  @doc "Persists and publishes a credential after the caller has handled authorization."
  @spec put(map(), binary() | nil, String.t()) ::
          {:ok, Secret.t()}
          | {:error, :encryption_key_unavailable | :managed_secret | Ecto.Changeset.t()}
  def put(attrs, actor_id \\ nil, source \\ "internal") do
    with :ok <- Keyring.require_key(),
         {:ok, secret} <- persist(attrs, actor_id, source) do
      publish(secret)
      {:ok, secret}
    end
  end

  @doc "Authorizes and persists a secret atomically, publishing only committed ciphertext."
  @spec put_checked(scope :: Scope.t(), attrs :: map(), source :: String.t()) ::
          {:ok, Secret.t()} | {:error, atom() | Ecto.Changeset.t()}
  def put_checked(%Scope{} = scope, attrs, source \\ "internal") do
    result =
      Repo.transact(fn ->
        Access.lock!()

        with :ok <- Access.authorize(scope, :secret_manage),
             {:ok, secret} <- persist(attrs, scope.user && scope.user.id, source) do
          {:ok, _} = Access.audit(scope, :secret_put, secret.name, :allowed)
          {:ok, secret}
        end
      end)

    case result do
      {:ok, secret} ->
        publish(secret)

      _ ->
        Ixway.Commands.after_response(fn ->
          Access.audit(scope, :secret_put, audit_name(attrs), :denied)
        end)
    end

    result
  end

  @doc "Persists a credential inside a caller-owned transaction without publishing it."
  @spec persist(map(), binary() | nil, String.t()) ::
          {:ok, Secret.t()}
          | {:error, :encryption_key_unavailable | :managed_secret | Ecto.Changeset.t()}
  def persist(attrs, actor_id, source) do
    with :ok <- Keyring.require_key(), do: do_persist(attrs, actor_id, source, true)
  end

  @doc "Creates a new encrypted credential without overwriting an existing name."
  @spec persist_new(map(), binary() | nil, String.t()) :: {:ok, Secret.t()} | {:error, term()}
  def persist_new(attrs, actor_id, source) do
    with :ok <- Keyring.require_key(), do: do_persist(attrs, actor_id, source, false)
  end

  defp do_persist(attrs, actor_id, source, replace?) do
    name = attr(attrs, :name)
    purpose = attr(attrs, :purpose)
    value = attr(attrs, :credential) || attr(attrs, :value)
    identity = Secret.reference_changeset(%Secret{}, %{name: name, purpose: purpose})

    case {validate_plaintext(value), identity.valid?} do
      {{:error, reason}, _validity} ->
        {:error, Ecto.Changeset.add_error(identity, :credential, reason)}

      {:ok, false} ->
        {:error, identity}

      {:ok, true} ->
        encrypted = encrypt(name, purpose, value)

        Repo.transaction(fn ->
          Repo.query!("SELECT pg_advisory_xact_lock(19102026, hashtext($1))", [name])
          old = Repo.get(Secret, name)

          enforce_managed_write!(name, purpose, old)

          changes =
            encrypted
            |> Map.merge(%{name: name, purpose: purpose, updated_by_id: actor_id})

          secret =
            %Secret{}
            |> Secret.changeset(changes)
            |> persist_secret(replace?, changes)

          Repo.insert!(%SecretChange{
            correlation_id: Ixway.Commands.correlation_id(),
            plan_id: Ixway.Commands.plan_id(),
            secret_name: name,
            purpose: purpose,
            action: if(old, do: "replaced", else: "created"),
            changed_by_id: actor_id,
            source: Ixway.Changes.source(source)
          })

          secret
        end)
    end
  end

  defp enforce_managed_write!(name, purpose, old) do
    case Ixway.ManagedPolicy.secret_write(name, purpose, old && old.purpose) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp persist_secret(changeset, false, _changes) do
    case Repo.insert(
           Ecto.Changeset.unique_constraint(changeset, :name, name: :operator_secrets_pkey)
         ) do
      {:ok, secret} -> secret
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp persist_secret(changeset, true, changes) do
    Repo.insert!(changeset,
      on_conflict: [
        set: Map.to_list(Map.drop(changes, [:name])) ++ [updated_at: DateTime.utc_now()]
      ],
      conflict_target: :name,
      returning: true
    )
  end

  @doc "Publishes a committed credential to this node and its peers."
  @spec publish(Secret.t()) :: :ok
  def publish(secret) do
    Ixway.Commands.after_commit(fn ->
      SecretsCache.put(secret)
      broadcast(secret.name)
    end)

    :ok
  end

  @doc "Deletes an unused credential by name and records the supplied actor and source."
  @spec delete(String.t(), binary() | nil, String.t()) ::
          {:ok, Secret.t()} | {:error, :not_found | :in_use | :managed_secret}
  def delete(name, actor_id \\ nil, source \\ "internal") do
    case Repo.get(Secret, name) do
      nil ->
        {:error, :not_found}

      %Secret{} = secret ->
        delete_existing(secret, actor_id, source)
    end
  end

  @doc "Checks current authority under the same lock as access changes before deletion."
  @spec delete_checked(scope :: Scope.t(), name :: term(), source :: String.t()) ::
          {:ok, Secret.t()} | {:error, atom()}
  def delete_checked(scope, name, source \\ "internal")

  def delete_checked(%Scope{} = scope, name, source) when is_binary(name) do
    result =
      Repo.transact(fn ->
        Access.lock!()

        with :ok <- Access.authorize(scope, :secret_manage),
             %Secret{} = secret <- Repo.get(Secret, name),
             :ok <- Ixway.ManagedPolicy.secret_write(name, secret.purpose, secret.purpose),
             false <- in_use?(name) do
          persist_deletion(secret, scope.user && scope.user.id, source)
          {:ok, _} = Access.audit(scope, :secret_delete, secret.name, :allowed)
          {:ok, secret}
        else
          nil -> {:error, :not_found}
          true -> {:error, :in_use}
          error -> error
        end
      end)

    case result do
      {:ok, secret} ->
        publish_deletion(secret.name)

      _ ->
        Ixway.Commands.after_response(fn ->
          Access.audit(scope, :secret_delete, name, :denied)
        end)
    end

    result
  end

  def delete_checked(%Scope{} = scope, _name, _source) do
    Ixway.Commands.after_response(fn ->
      Access.audit(scope, :secret_delete, nil, :denied)
    end)

    {:error, :not_found}
  end

  defp delete_existing(secret, actor_id, source) do
    with :ok <- Ixway.ManagedPolicy.secret_write(secret.name, secret.purpose, secret.purpose),
         false <- in_use?(secret.name) do
      persist_deletion(secret, actor_id, source)
      publish_deletion(secret.name)
      {:ok, secret}
    else
      true -> {:error, :in_use}
      error -> error
    end
  end

  defp publish_deletion(name) do
    Ixway.Commands.after_commit(fn ->
      SecretsCache.delete(name)
      broadcast(name)
    end)

    :ok
  end

  defp persist_deletion(secret, actor_id, source) do
    Repo.transaction(fn ->
      Repo.delete!(secret)

      Repo.insert!(%SecretChange{
        correlation_id: Ixway.Commands.correlation_id(),
        plan_id: Ixway.Commands.plan_id(),
        secret_name: secret.name,
        purpose: secret.purpose,
        action: "deleted",
        changed_by_id: actor_id,
        source: Ixway.Changes.source(source)
      })
    end)
  end

  @doc false
  @spec decrypt(Secret.t()) :: {:ok, String.t()} | {:error, :invalid_ciphertext}
  def decrypt(%Secret{} = secret) do
    Keyring.open(
      %{
        key_id: secret.encryption_key_id,
        nonce: secret.nonce,
        ciphertext: secret.ciphertext,
        tag: secret.tag
      },
      aad(secret.name, secret.purpose),
      @aad
    )
  rescue
    _exception -> {:error, :invalid_ciphertext}
  end

  @doc false
  @spec encrypt(name :: String.t(), purpose :: String.t(), value :: binary()) :: map()
  def encrypt(name, purpose, value) do
    {:ok, sealed} = Keyring.seal(value, aad(name, purpose), @aad)
    sealed |> Map.delete(:key_id) |> Map.put(:encryption_key_id, sealed.key_id)
  end

  defp aad(name, purpose), do: [@aad, 0, to_string(name), 0, to_string(purpose)]

  defp validate_plaintext(value) when is_binary(value) and value != "" do
    if byte_size(value) <= @max_bytes, do: :ok, else: {:error, "is too large"}
  end

  defp validate_plaintext(_value), do: {:error, "must not be blank"}

  defp in_use?(name) do
    document = GatewayConfig.editable()

    topology_reference =
      Enum.any?(Map.get(document, "backends", []), fn backend ->
        secret_reference?(backend["auth"], name) or
          Enum.any?(Map.get(backend, "credentials", []), &secret_reference?(&1["auth"], name))
      end)

    setting_reference =
      Enum.any?(
        ~w(extract.api_key_secret extract.gateway_key_secret extract.classification_key_secret execution.export_bearer_secret metrics.scrape_token_secret metrics.otlp_bearer_secret mailer.api_key_secret analytics.maintainer_bearer_secret),
        &(Settings.value!(&1) == name)
      )

    judgment_reference =
      Enum.any?(Settings.value!("routing.system_one.profiles"), fn {_profile, config} ->
        secret_reference?(config["credential"], name)
      end)

    intelligence_reference =
      Enum.any?(Settings.value!("intelligence.connections"), fn {_name, connection} ->
        secret_reference?(connection, name)
      end)

    topology_reference or setting_reference or judgment_reference or intelligence_reference
  end

  defp secret_reference?(%{"secret" => name}, name), do: true
  defp secret_reference?(_auth, _name), do: false

  defp broadcast(name) do
    Phoenix.PubSub.broadcast(
      Ixway.PubSub,
      SecretsCache.topic(),
      {__MODULE__, node(), {:changed, name}}
    )
  end

  defp attr(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  defp audit_name(attrs) do
    name = attr(attrs, :name)
    if is_binary(name) and Regex.match?(~r/^[a-z][a-z0-9_.-]{1,63}$/, name), do: name
  end
end
