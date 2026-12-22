defmodule Ixway.Gateway.Keys do
  @moduledoc """
  Credential lifecycle and its off-path authorization projection.

  Browser/API commands take a current server scope. The original arities are
  trusted system entry points retained for application bootstrap, Mix and test
  fixtures; external parameters must go through the scope-taking commands.
  Ownership, application and project are immutable. Legacy rows carry no personal identity.
  A project administrator can issue for an entitled person or an application
  with an approved human custodian. Members issue only for themselves. Explicit
  application identities share the execution telemetry directory; reporting
  principals never establish credential ownership.
  Dated personal and application keys inherit the project's lifetime ceiling.
  A human project administrator can explicitly select no expiry; membership,
  custody, project limits and the authority lease still apply to these keys.
  Authentication reads only bounded, leased node-local ETS state.
  """
  import Ecto.Query
  alias Ixway.{Access, Changes, Commands, Repo}
  alias Ixway.Accounts.{AccessGrant, Scope, User}
  alias Ixway.Execution.{App, Project}
  alias Ixway.Gateway.{Key, KeyCache, NewKeyCapture}

  @typep issue_result :: {:ok, Key.t(), String.t()} | {:error, term()}
  @typep change_result :: {:ok, Key.t()} | {:error, term()}

  @table :ixway_gateway_keys
  @role_table :ixway_gateway_key_roles
  @topic "ixway:gateway:keys"
  @token_prefix "ixk_"

  @doc "Names the local ETS table of gateway credentials."
  @spec table() :: atom()
  def table, do: @table
  @doc false
  @spec role_table() :: atom()
  def role_table, do: @role_table

  @doc "Returns the PubSub topic for credential invalidations."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Trusted system issuance. External callers use create_key/2."
  @spec create_key(attrs :: map()) :: issue_result()
  def create_key(attrs), do: create_key_system(attrs)

  @doc "Issues a system credential for trusted callers and returns the plaintext token once."
  @spec create_key_system(attrs :: map()) :: issue_result()
  def create_key_system(attrs) do
    {changeset, token} = prepare_key(attrs)
    insert_prepared(changeset, token)
  end

  @doc "Checks ownership and project limits under the authority lock before issuing and auditing a key."
  @spec create_key(scope :: Scope.t() | nil, attrs :: map()) :: issue_result()
  def create_key(scope, attrs) do
    result =
      Repo.transaction(fn ->
        Access.lock!()

        with {:ok, {changeset, token}} <- prepare_key(scope, attrs),
             {:ok, key} <- Repo.insert(changeset),
             :ok <- audit_credential(scope, :credential_issue, key),
             :ok <- record_created(scope, key),
             do: {key, token},
             else: (error -> Repo.rollback(error))
      end)

    response =
      case result do
        {:ok, {key, token}} ->
          publish_key(key)
          {:ok, key, token}

        {:error, error} ->
          error
      end

    audit_command(scope, :credential_issue, response)
    response
  end

  defp insert_prepared(changeset, token) do
    insert =
      Repo.transact(fn ->
        with {:ok, key} <- Repo.insert(changeset),
             :ok <- record_created(nil, key, "internal"),
             do: {:ok, key}
      end)

    with {:ok, key} <- insert do
      publish_key(key)
      {:ok, key, token}
    end
  end

  # The change log (ADR-0281 decision 5). Only the key's policy and identity
  # are recorded: never its token, hash or anything that authenticates.
  @logged_fields [
    :name,
    :status,
    :custody_kind,
    :expires_at,
    :budget_usd,
    :budget_window,
    :rpm_limit,
    :tpm_limit,
    :raw_capture,
    :privacy_mode,
    :role,
    :policy_override,
    :default_intent,
    :allowed_intents,
    :intent_mapping_patterns
  ]

  @doc """
  Records a key's issuance in the change log, inside the issuing
  transaction. `Ixway.Harness` calls it for the model key of a bundle.
  """
  @spec record_created(scope :: term(), key :: Key.t(), source :: String.t()) :: :ok
  def record_created(scope, %Key{} = key, source \\ "browser") do
    log_key(scope, key, "created", nil, Changes.summary(key, @logged_fields), source)
  end

  @doc """
  Records keys revoked by a bulk SQL update (offboarding, restore), one row
  per key, inside that transaction. Each row is `[id, name, project_id]`, as
  the update's `RETURNING id::text, name, project_id::text` gives them.
  """
  @spec record_revoked_rows(rows :: [[String.t() | nil]], source :: String.t()) :: :ok
  def record_revoked_rows(rows, source) do
    Enum.each(rows, fn [id, name, project_id] ->
      log_key(
        nil,
        %{id: id, name: name, project_id: project_id},
        "revoked",
        nil,
        %{"status" => "revoked"},
        source
      )
    end)
  end

  defp record_update(scope, old, new, action, source) do
    case Changes.diff(old, new, @logged_fields) do
      :unchanged when action == "rotated" ->
        log_key(
          scope,
          new,
          action,
          nil,
          %{"credential_version" => new.credential_version},
          source
        )

      :unchanged ->
        :ok

      {before, after_} ->
        log_key(scope, new, action, before, after_, source)
    end
  end

  defp log_key(scope, key, action, before, after_, source) do
    Changes.record!(
      %{
        subject_type: "key",
        subject_id: key.id,
        project_id: key.project_id,
        action: action,
        before: before,
        after: after_ && Map.put(after_, "name", key.name),
        source: source
      },
      Changes.actor_id(scope)
    )

    :ok
  end

  @doc false
  @spec prepare_key(attrs :: map()) :: {Ecto.Changeset.t(), String.t()}
  def prepare_key(attrs), do: prepare_owned(Map.put(normalize(attrs), :custody_kind, "system"))

  @doc "Prepares caller-owned issuance for an atomic harness transaction."
  @spec prepare_key(scope :: Scope.t() | nil, attrs :: map()) ::
          {:ok, {Ecto.Changeset.t(), String.t()}} | {:error, term()}
  def prepare_key(scope, attrs) do
    attrs = normalize(attrs)
    project_id = Map.get(attrs, :project_id, Project.default_id())
    scope = Access.current(scope)

    with :ok <- writable(),
         :ok <- Access.authorize(scope, :credential_issue, project_id),
         :ok <- issuance_authority(scope, attrs, project_id),
         :ok <- nonexpiring_issuance_authority(scope, attrs, project_id),
         {:ok, owned} <- ownership(scope, attrs, project_id),
         {:ok, bounded} <- bounded_attributes(project_id, owned, true) do
      {:ok, prepare_owned(bounded)}
    end
  end

  @doc false
  @spec credential_attributes(scope :: Scope.t() | nil, project_id :: String.t(), attrs :: map()) ::
          {:ok, map()} | {:error, term()}
  def credential_attributes(scope, project_id, attrs) do
    authority = normalize(attrs) |> Map.put(:project_id, project_id)
    scope = Access.current(scope)

    with :ok <- writable(),
         :ok <- Access.authorize(scope, :credential_issue, project_id),
         :ok <- issuance_authority(scope, authority, project_id),
         {:ok, owned} <- ownership(scope, authority, project_id),
         {:ok, bounded} <- bounded_attributes(project_id, owned) do
      {:ok,
       Map.take(bounded, [
         :owner_user_id,
         :service_custodian_user_id,
         :custody_kind,
         :expires_at,
         :issued_by_user_id
       ])}
    end
  end

  defp prepare_owned(attrs) do
    token = @token_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    attrs = Map.put_new(attrs, :project_id, Project.default_id())

    changeset =
      %Key{}
      |> Key.changeset(attrs)
      |> new_key_capture(attrs)
      |> Ecto.Changeset.put_change(:key_hash, hash_token(token))

    {changeset, token}
  end

  # The instance's New key capture setting decides a new client key's capture
  # (`Ixway.Gateway.NewKeyCapture`); a role key keeps what its issuer set. A
  # creator's choice a locked setting forbids is refused, never overridden.
  defp new_key_capture(changeset, %{role: role}) when role not in [nil, ""], do: changeset

  defp new_key_capture(changeset, attrs) do
    case attrs |> Map.get(:raw_capture) |> requested_capture() |> NewKeyCapture.resolve() do
      {:ok, capture} -> Ecto.Changeset.put_change(changeset, :raw_capture, capture)
      {:error, message} -> Ecto.Changeset.add_error(changeset, :raw_capture, message)
    end
  end

  defp requested_capture(value) when value in [true, "true"], do: true
  defp requested_capture(value) when value in [false, "false"], do: false
  defp requested_capture(_unset), do: nil

  defp issuance_authority(scope, attrs, project_id) do
    with :ok <- issuance_status(scope, attrs[:status]),
         :ok <- inference_role_authority(scope, attrs[:role]),
         :ok <- policy_override_authority(scope, attrs) do
      custody_authority(scope, attrs[:custody_kind], project_id)
    end
  end

  defp nonexpiring_issuance_authority(scope, %{expires_at: nil}, project_id) do
    case scope do
      %{user: %{id: _}} -> require_authority(scope, :project_configure, project_id)
      _ -> {:error, :forbidden}
    end
  end

  defp nonexpiring_issuance_authority(_scope, _attrs, _project_id), do: :ok

  # Caller-issued credentials start active, or already revoked (inert; the demo
  # seeds custody-only keys that way). `qualified` authenticates like active but
  # is admitted to qualified-credential paths, so only the standalone owner who
  # may configure the gateway (the local-workflow mint, as in
  # `LocalInference.Control.owner/1`) may start one; trials use
  # `create_key_system/1`. Any other status is refused.
  defp issuance_status(_scope, status) when status in [nil, "", "active", "revoked"], do: :ok

  defp issuance_status(scope, "qualified") do
    if not Ixway.ManagedPolicy.managed?() and Access.owner?(scope),
      do: require_authority(scope, :configure_gateway),
      else: {:error, :forbidden}
  end

  defp issuance_status(_scope, _status), do: {:error, :forbidden}

  # Switching routing policy per request is gateway configuration.
  defp policy_override_authority(scope, %{policy_override: value})
       when value in [true, "true"],
       do: require_authority(scope, :configure_gateway)

  defp policy_override_authority(_scope, _attrs), do: :ok

  defp inference_role_authority(_scope, role) when role in [nil, ""], do: :ok
  defp inference_role_authority(scope, _role), do: require_authority(scope, :operator_manage)

  defp custody_authority(%{actor_type: :system} = scope, "system", _project_id),
    do: require_authority(scope, :operator_manage)

  defp custody_authority(_scope, "system", _project_id), do: {:error, :forbidden}

  defp custody_authority(scope, "service", project_id),
    do: require_authority(scope, :project_configure, project_id)

  defp custody_authority(_scope, _custody, _project_id), do: :ok

  defp writable, do: if(Commands.writable?(), do: :ok, else: {:error, :forbidden})

  defp require_authority(scope, action, project_id \\ nil),
    do: if(Access.allowed?(scope, action, project_id), do: :ok, else: {:error, :forbidden})

  defp ownership(scope, %{custody_kind: "service"} = attrs, project_id) do
    if custodian_authorized?(attrs[:service_custodian_user_id], project_id) and
         application_authorized?(attrs[:application_id], project_id),
       do:
         {:ok,
          attrs
          |> Map.put(:owner_user_id, nil)
          |> Map.put(:custody_kind, "service")
          |> issuer(scope)},
       else: {:error, :forbidden}
  end

  defp ownership(%{actor_type: :system} = scope, attrs, _project_id) do
    if Access.allowed?(scope, :operator_manage),
      do:
        {:ok,
         attrs
         |> Map.put(:owner_user_id, nil)
         |> Map.put(:service_custodian_user_id, nil)
         |> Map.put(:custody_kind, "system")
         |> issuer(scope)},
      else: {:error, :forbidden}
  end

  defp ownership(%{actor_type: :service}, _attrs, _project_id), do: {:error, :forbidden}

  defp ownership(%{user: %{id: id}} = scope, attrs, project_id) do
    owner_id = attrs[:owner_user_id] || id

    if attrs[:custody_kind] == "system" or not is_nil(attrs[:application_id]) or
         not personal_owner_authorized?(scope, id, owner_id, project_id) do
      {:error, :forbidden}
    else
      {:ok,
       attrs
       |> Map.put(:owner_user_id, owner_id)
       |> Map.put(:service_custodian_user_id, nil)
       |> Map.put(:custody_kind, "personal")
       |> Map.put(:issued_by_user_id, id)}
    end
  end

  defp ownership(_scope, _attrs, _project_id), do: {:error, :forbidden}

  defp personal_owner_authorized?(_scope, id, id, _project_id), do: true

  defp personal_owner_authorized?(scope, _id, owner_id, project_id),
    do:
      Access.allowed?(scope, :project_configure, project_id) and
        custodian_authorized?(owner_id, project_id)

  defp application_authorized?(nil, _project_id), do: true

  defp application_authorized?(id, project_id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.exists?(from a in App, where: a.id == ^id and a.project_id == ^project_id)
      :error -> false
    end
  end

  defp issuer(attrs, %{user: %{id: id}}), do: Map.put(attrs, :issued_by_user_id, id)
  defp issuer(attrs, _), do: Map.put(attrs, :issued_by_user_id, nil)

  defp bounded_attributes(project_id, attrs, allow_nonexpiring? \\ false) do
    case Repo.get(Project, project_id) do
      %Project{status: "active"} = project ->
        started_at =
          attrs[:expiry_policy_started_at] || attrs[:inserted_at] || DateTime.utc_now(:second)

        deadline = expiry_ceiling(started_at, project.credential_max_days)
        # An omitted expiry still creates a dated key. Non-expiring credentials
        # require an explicit choice and the existing authorization check.
        expiry =
          selected_expiry(
            attrs,
            deadline || DateTime.add(started_at, 30, :day),
            allow_nonexpiring?
          )

        attrs =
          attrs
          |> Map.put(:expires_at, expiry)
          |> default(:rpm_limit, project.credential_rpm_limit)
          |> default(:tpm_limit, project.credential_tpm_limit)
          |> default(:budget_usd, project.credential_budget_usd)
          |> default(:budget_window, project.credential_budget_window)
          |> default(:allowed_intents, project.credential_allowed_intents)

        cast = Ecto.Type.cast(:utc_datetime, attrs[:expires_at])

        violations =
          Enum.reject(
            [
              expiry_violation(cast, attrs[:expires_at], deadline, project, allow_nonexpiring?),
              limit_violation(:rpm_limit, attrs[:rpm_limit], project.credential_rpm_limit),
              limit_violation(:tpm_limit, attrs[:tpm_limit], project.credential_tpm_limit),
              limit_violation(:budget_usd, attrs[:budget_usd], project.credential_budget_usd),
              window_violation(attrs[:budget_window], project),
              intents_violation(attrs[:allowed_intents], project.credential_allowed_intents)
            ],
            &is_nil/1
          )

        case {cast, violations} do
          {{:ok, expiry}, []} -> {:ok, Map.put(attrs, :expires_at, expiry)}
          _ -> {:error, {:credential_policy_exceeded, violations}}
        end

      _ ->
        {:error, :forbidden}
    end
  end

  defp selected_expiry(%{expires_at: nil}, _deadline, true), do: nil

  defp selected_expiry(attrs, deadline, _allow_nonexpiring?),
    do: if(attrs[:expires_at] in [nil, ""], do: deadline, else: attrs[:expires_at])

  # Each check answers nil when the value is within the project's ceiling,
  # or a map naming the field, what was asked for and the ceiling it crossed,
  # so a refusal can say exactly which limit to change.
  defp expiry_violation(:error, raw, _deadline, _project, _allow_nonexpiring?),
    do: %{field: :expires_at, problem: :invalid, requested: raw}

  defp expiry_violation({:ok, nil}, _raw, _deadline, _project, true), do: nil

  defp expiry_violation({:ok, nil}, _raw, deadline, project, false),
    do: %{
      field: :expires_at,
      problem: :never_expires,
      ceiling: deadline,
      max_days: project.credential_max_days
    }

  defp expiry_violation({:ok, expiry}, _raw, deadline, project, _allow_nonexpiring?) do
    cond do
      not DateTime.after?(expiry, DateTime.utc_now()) ->
        %{field: :expires_at, problem: :past, requested: expiry}

      deadline && DateTime.after?(expiry, deadline) ->
        %{
          field: :expires_at,
          problem: :exceeds,
          requested: expiry,
          ceiling: deadline,
          max_days: project.credential_max_days
        }

      true ->
        nil
    end
  end

  defp default(attrs, field, value) do
    if attrs[field] in [nil, ""], do: Map.put(attrs, field, value), else: attrs
  end

  defp limit_violation(_field, _value, nil), do: nil

  defp limit_violation(field, value, limit) do
    if Decimal.compare(Decimal.new(to_string(value)), Decimal.new(to_string(limit))) == :gt,
      do: %{field: field, problem: :exceeds, requested: value, ceiling: limit}
  rescue
    _ -> %{field: field, problem: :invalid, requested: value, ceiling: limit}
  end

  defp window_violation(_window, %Project{credential_budget_usd: nil}), do: nil
  defp window_violation(window, %Project{credential_budget_window: window}), do: nil

  defp window_violation(window, project),
    do: %{
      field: :budget_window,
      problem: :exceeds,
      requested: window,
      ceiling: project.credential_budget_window
    }

  defp intents_violation(_value, nil), do: nil

  defp intents_violation(value, ceiling) when is_list(value) do
    case value -- ceiling do
      [] ->
        nil

      outside ->
        %{field: :allowed_intents, problem: :exceeds, requested: outside, ceiling: ceiling}
    end
  end

  defp intents_violation(value, ceiling),
    do: %{field: :allowed_intents, problem: :invalid, requested: value, ceiling: ceiling}

  @doc false
  @spec publish_key(key :: Key.t()) :: :ok
  def publish_key(%Key{} = key) do
    Ixway.Commands.after_commit(fn ->
      refresh_key(key.id)
      broadcast({:key_updated, key.id, key.credential_version})
    end)

    :ok
  end

  @doc "Trusted system revocation. External callers use revoke_key/2."
  @spec revoke_key(name :: String.t()) :: change_result()
  def revoke_key(name), do: revoke_key_system(name)

  @doc "Revokes a named key on behalf of the system and publishes the change after commit."
  @spec revoke_key_system(name :: String.t()) :: change_result()
  def revoke_key_system(name), do: mutate(name, %{status: "revoked"})

  @doc "Revokes the caller's authorized key at its current revision."
  @spec revoke_key(scope :: Scope.t() | nil, name :: String.t()) :: change_result()
  def revoke_key(scope, name) do
    result = scoped_mutate(scope, name, %{status: "revoked"}, :current, :credential_revoke)
    audit_command(scope, :credential_revoke, result)
    result
  end

  @doc """
  Refuses revocation if the credential changed since the caller inspected it.

  `:current` revokes whatever version is stored; it skips that comparison
  only, not authorization. A nil version is always stale.
  """
  @spec revoke_key(
          scope :: Ixway.Accounts.Scope.t() | nil,
          name :: String.t(),
          expected_version :: integer() | String.t() | :current | nil
        ) :: {:ok, Key.t()} | {:error, term()}
  def revoke_key(scope, name, expected_version) do
    result =
      scoped_mutate(scope, name, %{status: "revoked"}, expected_version, :credential_revoke)

    audit_command(scope, :credential_revoke, result)
    result
  end

  @doc """
  Rotates an active credential without changing ownership, history or expiry.

  Pass the version the caller last read, so a change made since then is
  refused as `:stale_version`. `:current` rotates whatever version is stored;
  it skips that comparison only, not authorization. A nil version is always
  stale.
  """
  @spec rotate_key(
          scope :: Ixway.Accounts.Scope.t() | nil,
          name :: String.t(),
          expected_version :: integer() | String.t() | :current | nil
        ) :: {:ok, Key.t(), String.t()} | {:error, term()}
  def rotate_key(scope, name, expected_version) do
    result =
      Repo.transaction(fn ->
        Access.lock!()

        with :ok <- writable(),
             {:ok, key} <- authorized_key(scope, name),
             :ok <- expected_revision(key, expected_version),
             true <- key.status in ["active", "qualified"],
             true <- credential_entitled?(key),
             {:ok, attrs} <- rotation_attributes(key),
             {changeset, token} <- prepare_rotation(key, attrs),
             {:ok, updated} <- Repo.update(changeset),
             :ok <- audit_credential(scope, :credential_rotate, updated),
             :ok <- record_update(scope, key, updated, "rotated", "browser"),
             do: {updated, token},
             else: (
               false -> Repo.rollback({:error, :forbidden})
               error -> Repo.rollback(error)
             )
      end)

    response =
      case result do
        {:ok, {key, token}} ->
          Ixway.Commands.after_commit(fn ->
            KeyCache.invalidate_key(key.id)
            refresh_key(key.id)
            broadcast({:key_updated, key.id, key.credential_version})
          end)

          {:ok, key, token}

        {:error, error} ->
          error
      end

    audit_command(scope, :credential_rotate, response)
    response
  end

  defp rotation_attributes(%Key{expires_at: nil}), do: {:ok, %{}}
  defp rotation_attributes(key), do: checked_update_attributes(key, %{})

  defp prepare_rotation(key, attrs) do
    token = @token_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    changeset =
      key |> policy_changeset(attrs) |> Ecto.Changeset.put_change(:key_hash, hash_token(token))

    {changeset, token}
  end

  @doc "Trusted system update. External callers use update_key/3."
  @spec update_key(name :: String.t(), attrs :: map()) :: change_result()
  def update_key(name, attrs), do: update_key_system(name, attrs)

  @doc "Applies a trusted system change to the named key and records its policy history."
  @spec update_key_system(name :: String.t(), attrs :: map()) :: change_result()
  def update_key_system(name, attrs), do: mutate(name, attrs)

  @doc "Checks the credential version supplied in the attributes before applying a policy change."
  @spec update_key(scope :: Scope.t() | nil, name :: String.t(), attrs :: map()) ::
          change_result()
  def update_key(scope, name, attrs),
    do:
      update_key(
        scope,
        name,
        attrs,
        Map.get(attrs, :expected_version, Map.get(attrs, "expected_version"))
      )

  @doc """
  Authorizes and audits a change against the specified credential version.

  Pass the version the caller last read, so a change made since then is
  refused as `:stale_version`. `:current` applies the change to whatever
  version is stored; it skips that comparison only, not authorization. A nil
  version is always stale.
  """
  @spec update_key(
          scope :: Scope.t() | nil,
          name :: String.t(),
          attrs :: map(),
          expected_version :: integer() | String.t() | :current | nil
        ) :: change_result()
  def update_key(scope, name, attrs, expected_version) do
    result = scoped_mutate(scope, name, normalize(attrs), expected_version, :credential_update)
    audit_command(scope, :credential_update, result)
    result
  end

  defp audit_command(scope, action, result) do
    case result do
      {:ok, %Key{}, _token} -> :ok
      {:ok, %Key{}} -> :ok
      _ -> Commands.after_response(fn -> Access.audit(scope, action, nil, :denied) end)
    end
  end

  defp audit_credential(scope, action, key) do
    {:ok, _} =
      Access.audit(scope, action, key.id, :allowed, %{
        project_id: key.project_id,
        version: key.credential_version
      })

    :ok
  end

  defp scoped_mutate(scope, name, attrs, expected_version, action) do
    result =
      Repo.transaction(fn ->
        Access.lock!()

        with :ok <- writable(),
             {:ok, key} <- authorized_key(scope, name),
             :ok <- expected_revision(key, expected_version),
             :ok <- update_authority(Access.current(scope), key, attrs),
             {:ok, bounded} <- checked_update_attributes(key, attrs),
             {:ok, updated} <- key |> policy_changeset(bounded) |> Repo.update(),
             :ok <- audit_credential(scope, action, updated),
             :ok <- record_update(scope, key, updated, change_action(action), "browser"),
             do: updated,
             else: (error -> Repo.rollback(error))
      end)

    case result do
      {:ok, updated} ->
        publish_key(updated)
        {:ok, updated}

      {:error, error} ->
        error
    end
  end

  defp expected_revision(_key, :current), do: :ok

  defp expected_revision(key, version) when is_binary(version) do
    case Integer.parse(version) do
      {version, ""} -> expected_revision(key, version)
      _ -> {:error, :stale_version}
    end
  end

  defp expected_revision(%{credential_version: version}, version), do: :ok
  defp expected_revision(_, _), do: {:error, :stale_version}

  defp update_authority(_scope, %{status: "revoked"}, %{status: "active"}),
    do: {:error, :forbidden}

  defp update_authority(_scope, _key, %{status: "revoked"}), do: :ok

  defp update_authority(scope, key, attrs) do
    operator? = Access.allowed?(scope, :project_configure, key.project_id)

    with :ok <- update_role_authority(scope, attrs),
         :ok <- update_policy_override_authority(scope, key, attrs),
         :ok <- nonexpiring_update_authority(scope, key, attrs),
         :ok <- update_custody_authority(operator?, key, attrs) do
      if operator? or not broader?(key, attrs), do: :ok, else: {:error, :forbidden}
    end
  end

  # Granting or withdrawing the flag both need gateway authority; restating
  # the current value does not.
  defp update_policy_override_authority(scope, key, %{policy_override: value}) do
    if Ecto.Type.cast(:boolean, value) == {:ok, key.policy_override},
      do: :ok,
      else: require_authority(scope, :configure_gateway)
  end

  defp update_policy_override_authority(_scope, _key, _attrs), do: :ok

  defp update_role_authority(scope, %{role: _}), do: require_authority(scope, :operator_manage)
  defp update_role_authority(_scope, _attrs), do: :ok

  defp nonexpiring_update_authority(scope, %{expires_at: %DateTime{}} = key, %{expires_at: nil}),
    do: nonexpiring_issuance_authority(scope, %{expires_at: nil}, key.project_id)

  defp nonexpiring_update_authority(_scope, _key, _attrs), do: :ok

  defp update_custody_authority(false, _key, %{service_custodian_user_id: _}),
    do: {:error, :forbidden}

  defp update_custody_authority(_operator?, %{custody_kind: "service"} = key, attrs) do
    custodian = Map.get(attrs, :service_custodian_user_id, key.service_custodian_user_id)
    if custodian_authorized?(custodian, key.project_id), do: :ok, else: {:error, :forbidden}
  end

  defp update_custody_authority(_operator?, _key, _attrs), do: :ok

  defp checked_update_attributes(_key, %{status: "revoked"} = attrs), do: {:ok, attrs}

  defp checked_update_attributes(key, attrs) do
    policy =
      key
      |> Map.from_struct()
      |> Map.merge(attrs)
      |> start_expiry_policy(key, attrs)

    with {:ok, bounded} <-
           bounded_attributes(key.project_id, policy, true),
         do:
           {:ok,
            Map.put(
              normalize(bounded),
              :expiry_policy_started_at,
              bounded[:expiry_policy_started_at]
            )}
  end

  defp start_expiry_policy(policy, %{expires_at: nil}, %{expires_at: expiry})
       when not is_nil(expiry),
       do: Map.put(policy, :expiry_policy_started_at, DateTime.utc_now(:second))

  defp start_expiry_policy(policy, _key, _attrs), do: policy

  defp policy_changeset(key, attrs) do
    changeset = Key.changeset(key, attrs)

    case Map.fetch(attrs, :expiry_policy_started_at) do
      {:ok, clock} -> Ecto.Changeset.put_change(changeset, :expiry_policy_started_at, clock)
      :error -> changeset
    end
  end

  defp broader?(key, attrs) do
    Enum.any?([:budget_usd, :rpm_limit, :tpm_limit], fn field ->
      Map.has_key?(attrs, field) and increased_limit?(Map.get(key, field), attrs[field])
    end) or
      (Map.has_key?(attrs, :expires_at) and expiry_extended?(key.expires_at, attrs[:expires_at])) or
      (Map.has_key?(attrs, :budget_window) and attrs[:budget_window] != key.budget_window) or
      (Map.has_key?(attrs, :allowed_intents) and
         broader_intents?(key.allowed_intents, attrs[:allowed_intents]))
  end

  defp increased_limit?(nil, _new), do: false
  defp increased_limit?(_old, new) when new in [nil, ""], do: true

  defp increased_limit?(old, new) do
    Decimal.compare(Decimal.new(to_string(new)), Decimal.new(to_string(old))) == :gt
  rescue
    _ -> true
  end

  defp broader_intents?(nil, _new), do: false
  defp broader_intents?(_old, nil), do: true

  defp broader_intents?(old, new) when is_list(new),
    do: not MapSet.subset?(MapSet.new(new), MapSet.new(old))

  defp broader_intents?(_old, _new), do: true
  defp expiry_extended?(nil, _new), do: false

  defp expiry_extended?(old, new) do
    case Ecto.Type.cast(:utc_datetime, new) do
      {:ok, %DateTime{} = expiry} -> DateTime.after?(expiry, old)
      _ -> true
    end
  end

  defp authorized_key(scope, name) do
    scope = Access.current(scope)

    case Repo.get_by(Key, name: name) do
      %Key{} = key ->
        owner? =
          case scope do
            %{user: %{id: id}} -> id == key.owner_user_id
            _ -> false
          end

        if Access.allowed?(scope, :project_configure, key.project_id) or
             (owner? and Access.allowed?(scope, :credential_issue, key.project_id)),
           do: {:ok, key},
           else: {:error, :not_found}

      nil ->
        {:error, :not_found}
    end
  end

  defp mutate(name, attrs) do
    result =
      Repo.transact(fn ->
        with %Key{} = key <- Repo.get_by(Key, name: name),
             {:ok, updated} <- key |> Key.changeset(attrs) |> Repo.update(),
             :ok <- record_update(nil, key, updated, mutation_action(key, updated), "internal") do
          {:ok, updated}
        else
          nil -> {:error, :not_found}
          error -> error
        end
      end)

    with {:ok, updated} <- result do
      Ixway.Commands.after_commit(fn -> publish_mutation(updated) end)
      {:ok, updated}
    end
  end

  defp change_action(:credential_revoke), do: "revoked"
  defp change_action(_action), do: "updated"

  defp mutation_action(%Key{status: old}, %Key{status: "revoked"}) when old != "revoked",
    do: "revoked"

  defp mutation_action(_old, _new), do: "updated"

  defp publish_mutation(updated) do
    refresh_key(updated.id)
    broadcast({:key_updated, updated.id, updated.credential_version})

    if updated.status == "revoked",
      do: broadcast({:key_revoked, updated.id, updated.key_hash, updated.credential_version})
  end

  @doc "Trusted system listing. External callers use list_keys/1."
  # Mint times have second precision. A non-ordering edit must not move a
  # tied row between pages; both inventories therefore end with a unique id.
  @spec list_keys() :: [Key.t()]
  def list_keys, do: Repo.all(from k in Key, order_by: [asc: k.inserted_at, asc: k.id])

  @doc "Lists keys in projects the caller administers and their own keys where they can issue them."
  @spec list_keys(scope :: Scope.t() | nil) :: [Key.t()]
  def list_keys(scope) do
    scope = Access.current(scope)
    projects = Access.projects(scope, :credential_issue)
    admin_projects = Access.projects(scope, :project_configure)

    owner_id =
      case scope do
        %{user: %{id: id}} -> id
        _ -> nil
      end

    query = from k in Key, where: k.project_id in ^admin_projects

    query =
      if owner_id,
        do:
          from(k in Key,
            where:
              k.project_id in ^admin_projects or
                (k.project_id in ^projects and k.owner_user_id == ^owner_id)
          ),
        else: query

    Repo.all(from k in query, order_by: [asc: k.inserted_at, asc: k.id])
    |> Repo.preload(
      project: from(p in Project),
      owner_user: from(u in User, select: struct(u, [:id, :email])),
      service_custodian_user: from(u in User, select: struct(u, [:id, :email, :status])),
      application: from(a in App)
    )
  end

  @doc "Current, minimal person/application choices for credential ownership."
  @spec association_options(
          scope :: Ixway.Accounts.Scope.t() | nil,
          project_id :: Ecto.UUID.t()
        ) :: %{
          people: [{Ecto.UUID.t(), String.t()}],
          applications: [{Ecto.UUID.t(), String.t(), String.t()}]
        }
  def association_options(scope, project_id) do
    scope = Access.current(scope)

    with %{actor_type: :human, user: %{id: id}} <- scope,
         {:ok, project_id} <- Ecto.UUID.cast(project_id),
         true <- project_id in Access.projects(scope, :credential_issue) do
      if project_id in Access.projects(scope, :project_configure) do
        %{
          people: entitled_people(project_id),
          applications:
            Repo.all(
              from a in App,
                where: a.project_id == ^project_id,
                order_by: [a.name, a.service_namespace],
                select: {a.id, a.name, a.service_namespace}
            )
        }
      else
        %{people: [{id, scope.user.email}], applications: []}
      end
    else
      _ -> %{people: [], applications: []}
    end
  end

  defp entitled_people(project_id) do
    entitled =
      from g in AccessGrant,
        where: g.project_id == ^project_id and g.role in ["member", "project_admin"],
        where: is_nil(g.expires_at) or g.expires_at > ^DateTime.utc_now(),
        select: g.user_id

    Repo.all(
      from u in User,
        where: u.status == "active",
        where: u.role in ["owner", "operator"] or u.id in subquery(entitled),
        order_by: u.email,
        select: {u.id, u.email}
    )
  end

  @doc "Registers a project application before its first telemetry or inference request."
  @spec create_application(
          scope :: Ixway.Accounts.Scope.t() | nil,
          project_id :: Ecto.UUID.t(),
          attrs :: map()
        ) :: {:ok, App.t()} | {:error, term()}
  def create_application(scope, project_id, attrs) do
    result =
      Repo.transact(fn ->
        Access.lock!()

        with :ok <- writable(),
             {:ok, project_id} <- Ecto.UUID.cast(project_id),
             :ok <- Access.authorize(scope, :project_configure, project_id) do
          now = DateTime.utc_now()

          %App{project_id: project_id, first_seen_at: now, last_seen_at: now}
          |> App.changeset(attrs)
          |> Repo.insert()
        else
          _ -> {:error, :forbidden}
        end
      end)

    audit_application(scope, project_id, result)
    result
  end

  defp audit_application(scope, project_id, result) do
    app =
      case result do
        {:ok, %App{} = app} -> app
        _ -> nil
      end

    audit = fn ->
      Access.audit(
        scope,
        :application_register,
        app && app.id,
        if(app, do: :allowed, else: :denied),
        %{
          project_id: project_id
        }
      )
    end

    if app, do: Ixway.Commands.after_commit(audit), else: Ixway.Commands.after_response(audit)
  end

  @doc "ETS only. Expired authority is unavailable, never database read-through."
  @spec authenticate(token :: term()) :: {:ok, Key.t()} | :error | {:error, atom()}
  def authenticate(token) when is_binary(token) do
    case KeyCache.authenticate_hash(hash_token(token)) do
      {:ok, %{role: "intelligence_check"}} -> :error
      result -> result
    end
  end

  def authenticate(_token), do: :error

  @doc "Looks up a leased internal credential and enforces the extra limits for intelligence checks."
  @spec key_for_role(role :: String.t()) :: {:ok, Key.t()} | :error | {:error, atom()}
  def key_for_role("intelligence_check" = role) do
    with {:ok, key} <- KeyCache.authenticate_role(role) do
      if Key.bounded_check?(key), do: {:ok, key}, else: :error
    end
  end

  def key_for_role(role) when is_binary(role) do
    KeyCache.authenticate_role(role)
  end

  @doc "Refreshes complete authority off-path, installing the snapshot atomically."
  @spec warm_cache() :: :ok | {:error, :authority_unavailable}
  def warm_cache do
    ticket = KeyCache.snapshot_ticket()
    {rows, started} = load_projection()
    KeyCache.install_snapshot(ticket, rows, started)
  end

  # The projection takes the organization-wide authority lock so a cache
  # snapshot is never torn by a concurrent authority change. `lock: false` is
  # for a provisional read whose caller re-checks under the lock before acting:
  # inside an enclosing transaction the lock would otherwise be held until that
  # transaction ends, stalling every authority read on the gateway.
  @doc false
  @spec load_projection(ids :: :all | [String.t()], opts :: keyword()) ::
          {[{Key.t(), boolean()}], integer()}
  def load_projection(ids \\ :all, opts \\ []) do
    started = System.monotonic_time(:millisecond)
    lock? = Keyword.get(opts, :lock, true)
    nested? = Repo.in_transaction?()

    {:ok, rows} =
      Repo.transaction(
        fn ->
          # SET LOCAL lasts until the outermost transaction ends.
          unless nested? and not lock?,
            do: Repo.query!("SET LOCAL statement_timeout = '10s'")

          if lock?, do: Access.lock!()
          query = from(k in Key)

          query =
            if ids == :all,
              do: from(k in query, where: k.status in ["active", "qualified"]),
              else: from(k in query, where: k.id in ^ids)

          keys = Repo.all(query)
          project_ids = keys |> Enum.map(& &1.project_id) |> Enum.uniq()

          user_ids =
            keys
            |> Enum.flat_map(&[&1.owner_user_id, &1.service_custodian_user_id])
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()

          projects =
            Repo.all(from p in Project, where: p.status == "active" and p.id in ^project_ids)
            |> Map.new(&{&1.id, &1})

          users =
            Repo.all(
              from u in "users",
                left_join: m in "managed_authority_principals",
                on: m.user_id == u.id,
                where: u.id in type(^user_ids, {:array, :binary_id}),
                select: %{
                  id: type(u.id, Ecto.UUID),
                  status: u.status,
                  role: u.role,
                  authority_generation: type(m.membership_generation, :integer)
                }
            )
            |> Map.new(&{&1.id, &1})

          now = DateTime.utc_now()

          grants =
            Repo.all(
              from g in "account_access_grants",
                where: g.user_id in type(^user_ids, {:array, :binary_id}),
                where: g.project_id in type(^project_ids, {:array, :binary_id}),
                where: is_nil(g.expires_at) or g.expires_at > ^now,
                select: %{
                  user_id: type(g.user_id, Ecto.UUID),
                  project_id: type(g.project_id, Ecto.UUID),
                  role: g.role,
                  expires_at: type(g.expires_at, :utc_datetime)
                }
            )

          grants = Map.new(grants, &{{&1.user_id, &1.project_id}, &1})
          Enum.map(keys, &project_key(&1, projects, users, grants))
        end,
        timeout: 15_000
      )

    {rows, started}
  end

  defp project_key(key, projects, users, grants) do
    user_id =
      if key.custody_kind == "personal",
        do: key.owner_user_id,
        else: key.service_custodian_user_id

    user = users[user_id]
    grant = grants[{user_id, key.project_id}]
    deadline = if user && user.role not in ["owner", "operator"] && grant, do: grant.expires_at
    projected = effective_key(key, projects[key.project_id])
    projected = observed(projected, projects[key.project_id])
    projected = privatized(projected, projects[key.project_id])
    deadline = earliest(deadline, projected.expires_at)

    projected = %{
      projected
      | authority_valid_until: deadline,
        authority_generation: user && user.authority_generation
    }

    managed_projection(projected, projects, users, grants)
  end

  # ADR-0271: every key in an observe-only project, whatever its custody —
  # unlike the ceilings, which clamp only issued keys.
  defp observed(key, %Project{observe_only: true}), do: %{key | observe_only: true}
  defp observed(key, _project), do: key

  # ADR-0280: likewise every key in a private project.
  defp privatized(key, %Project{privacy_mode: true}), do: %{key | project_private: true}
  defp privatized(key, _project), do: key

  defp managed_projection(projected, projects, users, grants) do
    case Ixway.ManagedAuthority.authorize_key(projected) do
      {:ok, effective} ->
        {effective,
         entitlement?(effective, projects, users, grants) and
           not_expired?(%{expires_at: effective.authority_valid_until})}

      _ ->
        {projected, false}
    end
  end

  @doc false
  @spec credential_entitled?(credential :: map()) :: boolean()
  def credential_entitled?(%{project_id: project_id} = credential) do
    case Repo.get(Project, project_id) do
      %Project{} = project -> credential_entitled?(credential, project)
      _ -> false
    end
  end

  @doc "Checks custody using the project already fetched by the current authentication query."
  @spec credential_entitled?(credential :: map(), project :: Project.t()) :: boolean()
  def credential_entitled?(
        %{project_id: id} = credential,
        %Project{id: id, status: "active"} = project
      ) do
    Ixway.ManagedAuthority.installation?() and credential_expiry_valid?(credential, project) and
      credential_custody?(credential, id)
  end

  def credential_entitled?(_credential, _project), do: false

  defp credential_custody?(credential, project_id) do
    case credential.custody_kind do
      "personal" -> custodian_authorized?(credential.owner_user_id, project_id)
      "service" -> custodian_authorized?(credential.service_custodian_user_id, project_id)
      "system" -> true
      "legacy" -> not Ixway.ManagedAuthority.managed?()
      _ -> false
    end
  end

  defp entitlement?(%Key{status: status}, _projects, _users, _grants)
       when status not in ["active", "qualified"],
       do: false

  defp entitlement?(key, projects, users, grants) do
    user_id =
      if key.custody_kind == "personal",
        do: key.owner_user_id,
        else: key.service_custodian_user_id

    Map.has_key?(projects, key.project_id) and not_expired?(key) and
      case key.custody_kind do
        kind when kind in ["legacy", "system"] ->
          true

        "personal" ->
          user_entitled?(users[user_id], key.project_id, grants)

        "service" ->
          custodian_entitled?(users[user_id], key.project_id, grants)

        _ ->
          false
      end
  end

  # A suspended person's personal keys leave the snapshot until they are
  # reactivated, and nothing is revoked. A service key belongs to an
  # application in production, so it keeps working while its custodian is
  # suspended, within the access the custodian's role and grant still
  # describe, and is flagged for reassignment (`custodian_suspended?/1`).
  # A closed or pending custodian still stops it.
  defp custodian_entitled?(%{status: "suspended"} = user, project_id, grants),
    do: user_entitled?(%{user | status: "active"}, project_id, grants)

  defp custodian_entitled?(user, project_id, grants),
    do: user_entitled?(user, project_id, grants)

  @doc """
  Whether a service key's custodian is suspended: the key still works and
  needs a new custodian. Reads the preloaded `service_custodian_user`.
  """
  @spec custodian_suspended?(key :: map()) :: boolean()
  def custodian_suspended?(%{
        custody_kind: "service",
        service_custodian_user: %{status: "suspended"}
      }),
      do: true

  def custodian_suspended?(_key), do: false

  defp user_entitled?(%{status: "active", role: role}, _project_id, _grants)
       when role in ["owner", "operator"], do: true

  defp user_entitled?(%{id: user_id, status: "active"}, project_id, grants),
    do:
      match?(
        %{role: role} when role in ["member", "project_admin"],
        grants[{user_id, project_id}]
      )

  defp user_entitled?(_user, _project_id, _grants), do: false

  defp custodian_authorized?(nil, _project_id), do: false

  defp custodian_authorized?(id, project_id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        case Repo.get(Ixway.Accounts.User, id) do
          nil -> false
          user -> project_id in Access.projects(Access.scope(user), :credential_issue)
        end

      :error ->
        false
    end
  end

  defp not_expired?(%{expires_at: nil}), do: true
  defp not_expired?(%{expires_at: expiry}), do: DateTime.after?(expiry, DateTime.utc_now())

  defp credential_expiry_valid?(%{custody_kind: kind} = credential, project)
       when kind in ["personal", "service"] do
    not_expired?(%{expires_at: project_expiry(credential, project)})
  end

  defp credential_expiry_valid?(credential, _), do: not_expired?(credential)

  @doc """
  What the gateway enforces for `key` under `project`'s ceilings: the same
  clamp the ETS projection applies (expiry, rate limits, budget, allowed
  profiles, the project's model list). For the Access › Credentials effective
  view.
  """
  @spec effective(key :: Key.t(), project :: Project.t() | nil) :: Key.t()
  def effective(key, project), do: effective_key(key, project)

  defp effective_key(%{custody_kind: kind} = key, project)
       when kind in ["personal", "service"] and not is_nil(project) do
    %{
      key
      | expires_at: project_expiry(key, project),
        rpm_limit: smaller(key.rpm_limit, project.credential_rpm_limit),
        tpm_limit: smaller(key.tpm_limit, project.credential_tpm_limit),
        budget_usd: smaller(key.budget_usd, project.credential_budget_usd),
        budget_window: project.credential_budget_window || key.budget_window,
        allowed_intents:
          narrower_intents(key.allowed_intents, project.credential_allowed_intents),
        allowed_models: model_envelope(project.allowed_models)
    }
  end

  defp effective_key(key, _), do: key

  # Split once here, off the request path, so the router's test per
  # candidate is one set lookup on the `{backend, model}` it already holds.
  defp model_envelope(nil), do: nil

  defp model_envelope(models) do
    MapSet.new(models, fn model ->
      [backend, model] = String.split(model, "/", parts: 2)
      {backend, model}
    end)
  end

  defp project_expiry(%Key{expires_at: nil}, _project), do: nil

  defp project_expiry(credential, project),
    do:
      earliest(
        credential.expires_at,
        expiry_ceiling(expiry_policy_clock(credential), project.credential_max_days)
      )

  defp expiry_ceiling(_started_at, nil), do: nil
  defp expiry_ceiling(started_at, days), do: DateTime.add(started_at, days, :day)

  defp expiry_policy_clock(%Key{} = key), do: key.expiry_policy_started_at || key.inserted_at
  defp expiry_policy_clock(credential), do: credential.inserted_at

  defp earliest(nil, second), do: second
  defp earliest(first, nil), do: first
  defp earliest(first, second), do: if(DateTime.before?(first, second), do: first, else: second)
  defp smaller(nil, second), do: second
  defp smaller(first, nil), do: first

  defp smaller(first, second),
    do:
      if(Decimal.compare(Decimal.new(to_string(first)), Decimal.new(to_string(second))) == :gt,
        do: second,
        else: first
      )

  defp narrower_intents(nil, second), do: second
  defp narrower_intents(first, nil), do: first
  defp narrower_intents(first, second), do: Enum.filter(first, &(&1 in second))

  @doc "Reloads one key off the request path, retrying a stale read and invalidating a missing key."
  @spec refresh_key(id :: String.t()) :: KeyCache.projection_result()
  def refresh_key(id), do: refresh_key(id, 3)

  defp refresh_key(id, retries) do
    ticket = KeyCache.snapshot_ticket()
    {rows, started} = load_projection([id])

    case rows do
      [{key, allowed}] ->
        case KeyCache.put_projection(ticket, key, allowed, started) do
          {:error, :stale_projection} when retries > 0 -> refresh_key(id, retries - 1)
          result -> result
        end

      [] ->
        KeyCache.invalidate_key(id)
    end
  end

  @doc false
  @spec cache_put(key :: Key.t()) :: KeyCache.projection_result()
  def cache_put(
        %Key{
          inserted_at: nil,
          custody_kind: kind,
          owner_user_id: nil,
          service_custodian_user_id: nil
        } = key
      )
      when kind in ["legacy", "system"], do: KeyCache.put_ephemeral(key)

  def cache_put(%Key{} = key), do: refresh_key(key.id)

  @doc "Computes the binary digest used to look up a presented token."
  @spec hash_token(token :: binary()) :: binary()
  def hash_token(token), do: :crypto.hash(:sha256, token)

  defp broadcast(message),
    do: Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {__MODULE__, node(), message})

  defp normalize(attrs) do
    Enum.reduce(
      [
        :name,
        :project_id,
        :owner_user_id,
        :service_custodian_user_id,
        :application_id,
        :custody_kind,
        :expires_at,
        :issued_by_user_id,
        :budget_usd,
        :budget_window,
        :rpm_limit,
        :tpm_limit,
        :raw_capture,
        :privacy_mode,
        :role,
        :policy_override,
        :intent_mapping_patterns,
        :default_intent,
        :allowed_intents,
        :status
      ],
      %{},
      &put_attribute(attrs, &1, &2)
    )
  end

  defp put_attribute(attrs, key, acc) do
    result =
      case Map.fetch(attrs, key) do
        :error -> Map.fetch(attrs, Atom.to_string(key))
        found -> found
      end

    case result do
      {:ok, value} -> Map.put(acc, key, value)
      :error -> acc
    end
  end
end
