defmodule Ixway.MCP.Tokens do
  @moduledoc """
  Personal MCP tokens (`ixm_`): issued by a person for themselves, stored only
  as a hash, expiring, revocable, and narrowed to grant scopes and projects.

  Issuing a token is credential issuance, so it needs the holder's current
  human scope with fresh assurance (ADR-0251), as personal inference and
  platform keys do. Listing and revoking need only the current account:
  revoking removes authority, and a person who notices a leaked token should
  not have to sign in again first. A person sees and manages only their own
  tokens.

  A token never widens its holder. `scope_for/1` returns the holder's current
  sessionless human scope, which `Ixway.Access` re-derives on every check; the
  token's scopes and projects only narrow it, in the MCP registry and toolsets.
  Only hashes are persisted; `create/2` returns the plaintext once.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, MCP, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations
  alias Ixway.MCP.{Grant, Token}
  alias Ixway.Operator.Settings

  @prefix "ixm_"
  @oauth_prefix "ixo_"
  # 32 random bytes, URL-safe Base64 without padding.
  @suffix_length 43
  @default_days 30
  @max_days 90
  @expiry_choices [7, 30, 60, 90]
  @max_active 20
  @oauth_access_seconds 3_600
  @touch_seconds 60
  @fields ~w(name scopes all_projects project_ids expires_at expires_in_days)a

  @doc "PubSub topic for one person's token changes."
  @spec topic(user_id :: Ecto.UUID.t()) :: String.t()
  def topic(user_id), do: "ixway:mcp_tokens:" <> user_id

  @doc "Lifetimes offered at issuance, in days. The default is #{@default_days}; the maximum #{@max_days}."
  @spec expiry_choices() :: [pos_integer()]
  def expiry_choices, do: @expiry_choices

  @doc "Default lifetime in days when none is chosen."
  @spec default_days() :: pos_integer()
  def default_days, do: @default_days

  @doc "Whether the caller may issue a token now: a current human account with fresh assurance."
  @spec can_issue?(scope :: Scope.t() | nil) :: boolean()
  def can_issue?(scope), do: issuer?(Access.current(scope))

  @doc """
  Whether the caller may grant `admin:read`: they currently hold
  `operator_read` or open a Configure area. Each admin tool still checks its
  own action on every call.
  """
  @spec admin_read_eligible?(scope :: Scope.t() | nil) :: boolean()
  def admin_read_eligible?(scope) do
    case Access.current(scope) do
      %Scope{actor_type: :human} = current -> admin_reader?(current)
      _ -> false
    end
  end

  @doc """
  Whether the caller may grant `admin:plan`: their role holds at least one
  action some plan operation could need (`Ixway.Admin.Operations.planning_actions/0`:
  any Configure action except privacy and sign-in, `operator_manage`,
  `credential_issue` or `project_configure`), globally or in a project. Each
  operation still checks its own permission when it is planned, and the
  person approves every plan in Ixway.
  """
  @spec admin_plan_eligible?(scope :: Scope.t() | nil) :: boolean()
  def admin_plan_eligible?(scope), do: Operations.planner?(scope)

  @doc """
  The grant scopes the caller may not grant now, each with why, for the
  issuance form.
  """
  @spec ineligible_scopes(scope :: Scope.t() | nil) :: %{MCP.grant_scope() => String.t()}
  def ineligible_scopes(scope) do
    %{}
    |> then(
      &if(admin_read_eligible?(scope),
        do: &1,
        else: Map.put(&1, :admin_read, "Needs access to Settings or instance settings.")
      )
    )
    |> then(
      &if(admin_plan_eligible?(scope),
        do: &1,
        else: Map.put(&1, :admin_plan, "Needs a role that can change configuration.")
      )
    )
  end

  @doc "Authenticates a bearer token. Never raises; unknown, revoked or expired tokens are `:error`."
  @spec authenticate(token :: term()) :: {:ok, Grant.t()} | :error
  def authenticate(@prefix <> suffix = token) when byte_size(suffix) == @suffix_length do
    now = now()

    with true <- Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, suffix),
         %Token{} = row <- Repo.get_by(Token, token_hash: hash(token)),
         true <- current?(row, now),
         %Scope{} <- Access.scope(%{id: row.user_id}) do
      touch(row, now)
      {:ok, grant(row)}
    else
      _ -> :error
    end
  end

  def authenticate(_token), do: :error

  @doc "Authenticates a short-lived OAuth access token for the canonical control MCP resource."
  @spec authenticate_oauth(token :: term(), resource :: term()) :: {:ok, Grant.t()} | :error
  def authenticate_oauth(@oauth_prefix <> suffix = token, resource)
      when byte_size(suffix) == @suffix_length and is_binary(resource) do
    now = now()

    with true <- Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, suffix),
         %Token{oauth_resource: ^resource, oauth_access_expires_at: expiry} = row <-
           Repo.get_by(Token, oauth_access_hash: hash(token)),
         true <- current?(row, now) and DateTime.after?(expiry, now),
         %Scope{} <- Access.scope(%{id: row.user_id}) do
      touch(row, now)
      {:ok, grant(row)}
    else
      _ -> :error
    end
  end

  def authenticate_oauth(_token, _resource), do: :error

  @doc "The holder's current sessionless scope, or nil when the token or account is no longer current."
  @spec scope_for(grant :: Grant.t()) :: Ixway.Accounts.Scope.t() | nil
  def scope_for(%Grant{token_id: id, user_id: user_id, revision: revision}) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Token{user_id: ^user_id, revision: ^revision} = row <- Repo.get(Token, id),
         true <- current?(row, now()) do
      Access.scope(%{id: user_id})
    else
      _ -> nil
    end
  end

  def scope_for(_grant), do: nil

  @doc "The caller's own tokens as safe metadata, newest first. Never includes a hash or plaintext."
  @spec list(scope :: Scope.t() | nil) :: [map()]
  def list(scope) do
    case Access.current(scope) do
      %Scope{actor_type: :human, actor_id: id} when is_binary(id) ->
        Repo.all(
          from t in Token,
            where: t.user_id == ^id,
            order_by: [desc: t.inserted_at, asc: t.id]
        )
        |> Enum.map(&metadata/1)

      _ ->
        []
    end
  end

  @doc """
  Issue a token to the caller. Returns the plaintext exactly once.

  Attributes: `name`, `scopes` (wire names or atoms, at least one),
  `all_projects`, `project_ids` (each one the caller may read), and either
  `expires_in_days` or `expires_at` (default #{@default_days} days, at most
  #{@max_days}). Holder, hash, status and revision cannot be supplied.
  """
  @spec create(scope :: Scope.t() | nil, attrs :: map()) ::
          {:ok, map(), String.t()} | {:error, term()}
  def create(scope, attrs) when is_map(attrs) do
    Commands.run(
      scope,
      &issuer?/1,
      fn -> issue(Access.current(scope), attrs) end,
      fn -> {:error, :forbidden} end,
      %{action: :mcp_token_issue, resource: nil}
    )
  end

  def create(_scope, _attrs), do: {:error, :invalid_input}

  @doc "Redeems a verified OAuth authorization once under the consenting browser session."
  @spec create_oauth(Scope.t() | nil, map(), map()) :: {:ok, map()} | {:error, term()}
  def create_oauth(scope, attrs, %{policy_revision: policy_revision} = authorization) do
    Commands.run(
      scope,
      &issuer?/1,
      fn ->
        if Settings.control_mcp_oauth_enabled?() and
             policy_revision == Settings.control_mcp_oauth_revision() do
          issue_oauth(Access.current(scope), attrs, authorization)
        else
          {:error, :invalid_grant}
        end
      end,
      fn -> {:error, :invalid_grant} end,
      %{action: :mcp_token_issue, resource: nil}
    )
  end

  def create_oauth(_scope, _attrs, _authorization), do: {:error, :invalid_grant}

  defp issue_oauth(holder, attrs, %{id: id, client_id: client_id, resource: resource}) do
    now = now()
    code_hash = hash(id)
    access = new_token(@oauth_prefix)

    row = %Token{
      user_id: holder.actor_id,
      token_hash: code_hash,
      oauth_client_id: client_id,
      oauth_resource: resource,
      oauth_access_hash: hash(access),
      oauth_access_expires_at: DateTime.add(now, @oauth_access_seconds),
      oauth_generation: 1
    }

    with false <- Repo.exists?(from t in Token, where: t.token_hash == ^code_hash),
         :ok <- below_limit(holder.actor_id, now),
         {:ok, row} <- Repo.insert(changeset(row, attrs, holder, now)) do
      finish(holder, :mcp_token_issue, row)
      {:ok, oauth_credentials(row, access, now)}
    else
      _ -> {:error, :invalid_grant}
    end
  end

  @doc "Rotates a verified OAuth refresh generation without replacing its MCP plan grant."
  @spec refresh_oauth(map(), String.t(), String.t()) :: {:ok, map()} | {:error, :invalid_grant}
  def refresh_oauth(%{id: id, user_id: user_id, generation: generation}, client_id, resource) do
    scope = Access.scope(%{id: user_id})

    Commands.run(
      scope,
      &holder?/1,
      fn -> rotate_oauth(scope, id, generation, client_id, resource) end,
      fn -> {:error, :invalid_grant} end,
      %{action: :mcp_token_refresh, resource: id}
    )
  end

  defp rotate_oauth(holder, id, generation, client_id, resource) do
    now = now()

    with %Token{oauth_client_id: ^client_id, oauth_resource: ^resource} = row <-
           own_token(holder.actor_id, id),
         true <- current?(row, now) do
      cond do
        generation == row.oauth_generation ->
          renew_oauth(row, now)

        generation < row.oauth_generation ->
          revoke_row(holder, row)
          {:error, :invalid_grant}

        true ->
          {:error, :invalid_grant}
      end
    else
      _ -> {:error, :invalid_grant}
    end
  end

  defp renew_oauth(row, now) do
    access = new_token(@oauth_prefix)
    expiry = Enum.min([row.expires_at, DateTime.add(now, @oauth_access_seconds)], DateTime)

    row =
      row
      |> Ecto.Changeset.change(
        oauth_access_hash: hash(access),
        oauth_access_expires_at: expiry,
        oauth_generation: row.oauth_generation + 1
      )
      |> Repo.update!()

    {:ok, oauth_credentials(row, access, now)}
  end

  defp oauth_credentials(row, access, now) do
    %{
      access_token: access,
      scopes: Enum.join(row.scopes, " "),
      expires_in: DateTime.diff(row.oauth_access_expires_at, now),
      refresh: %{id: row.id, user_id: row.user_id, generation: row.oauth_generation}
    }
  end

  @doc "Revoke one of the caller's own tokens. It stops authenticating on the next call."
  @spec revoke(scope :: Scope.t() | nil, id :: term()) ::
          {:ok, map()} | {:error, :forbidden | :not_found | :revoked}
  def revoke(scope, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Commands.run(
          scope,
          &holder?/1,
          fn -> revoke_own(Access.current(scope), id) end,
          fn -> {:error, :forbidden} end,
          %{action: :mcp_token_revoke, resource: id}
        )

      :error ->
        {:error, :not_found}
    end
  end

  @doc """
  Revoke every active token a person holds. Called inside the account
  commands that end sessions: a password or authenticator change, owner or
  authenticator recovery, and suspension or closure. Returns the count.
  """
  @spec revoke_for_account(user_id :: Ecto.UUID.t()) :: non_neg_integer()
  def revoke_for_account(user_id) do
    now = now()

    {count, _} =
      Repo.update_all(
        from(t in Token, where: t.user_id == ^user_id and t.status == "active"),
        set: [status: "revoked", revoked_at: now, updated_at: now],
        inc: [revision: 1]
      )

    count
  end

  @doc false
  # Called inside the same authority transaction that disables the OAuth policy.
  @spec revoke_oauth_grants() :: :ok
  def revoke_oauth_grants do
    now = now()

    Repo.update_all(
      from(t in Token, where: not is_nil(t.oauth_client_id) and t.status == "active"),
      set: [status: "revoked", revoked_at: now, updated_at: now],
      inc: [revision: 1]
    )

    :ok
  end

  defp issue(%Scope{actor_type: :human, actor_id: user_id} = holder, attrs) do
    now = now()
    token = new_token(@prefix)

    changeset =
      %Token{user_id: user_id, token_hash: hash(token)}
      |> changeset(attrs, holder, now)

    with :ok <- below_limit(user_id, now),
         {:ok, row} <- Repo.insert(changeset) do
      finish(holder, :mcp_token_issue, row)
      {:ok, metadata(row), token}
    end
  end

  defp issue(_holder, _attrs), do: {:error, :forbidden}

  defp revoke_own(%Scope{actor_type: :human, actor_id: user_id} = holder, id) do
    case own_token(user_id, id) do
      nil ->
        {:error, :not_found}

      %Token{status: "revoked"} ->
        {:error, :revoked}

      row ->
        revoke_row(holder, row)
    end
  end

  defp revoke_own(_holder, _id), do: {:error, :forbidden}

  defp own_token(user_id, id) do
    Repo.one(from t in Token, where: t.id == ^id and t.user_id == ^user_id, lock: "FOR UPDATE")
  end

  defp revoke_row(holder, row) do
    updated =
      row
      |> Ecto.Changeset.change(status: "revoked", revoked_at: now(), revision: row.revision + 1)
      |> Repo.update!()

    finish(holder, :mcp_token_revoke, updated)
    {:ok, metadata(updated)}
  end

  defp below_limit(user_id, now) do
    active =
      Repo.aggregate(
        from(t in Token,
          where: t.user_id == ^user_id and t.status == "active" and t.expires_at > ^now
        ),
        :count
      )

    if active < @max_active, do: :ok, else: {:error, :too_many_tokens}
  end

  defp changeset(token, attrs, holder, now) do
    token
    |> Ecto.Changeset.cast(normalize(attrs, now), [
      :name,
      :scopes,
      :all_projects,
      :project_ids,
      :expires_at
    ])
    |> Ecto.Changeset.validate_required([:name, :expires_at])
    |> Ecto.Changeset.update_change(:name, &String.trim/1)
    |> Ecto.Changeset.validate_length(:name, min: 1, max: 120, count: :codepoints)
    |> validate_scopes(holder)
    |> validate_projects(holder)
    |> validate_expiry(now)
    |> Ecto.Changeset.unique_constraint(:token_hash)
    |> Ecto.Changeset.foreign_key_constraint(:user_id)
  end

  defp normalize(attrs, now) do
    attrs =
      for field <- @fields,
          Map.has_key?(attrs, field) or Map.has_key?(attrs, to_string(field)),
          into: %{},
          do: {field, Map.get(attrs, to_string(field), Map.get(attrs, field))}

    attrs
    |> Map.update(:scopes, [], &scope_names/1)
    |> put_expiry(now)
  end

  defp scope_names(scopes) when is_list(scopes) do
    Enum.map(scopes, fn
      scope when is_atom(scope) -> if scope in MCP.grant_scopes(), do: MCP.scope_name(scope)
      scope -> scope
    end)
  end

  defp scope_names(scopes), do: scopes

  defp put_expiry(%{expires_in_days: days} = attrs, now) do
    attrs = Map.delete(attrs, :expires_in_days)

    case days(days) do
      {:ok, days} -> Map.put(attrs, :expires_at, DateTime.add(now, days, :day))
      :error -> Map.put(attrs, :expires_at, :invalid)
    end
  end

  defp put_expiry(%{expires_at: %DateTime{} = expiry} = attrs, _now),
    do: %{attrs | expires_at: DateTime.truncate(expiry, :second)}

  defp put_expiry(%{expires_at: _} = attrs, _now), do: attrs

  defp put_expiry(attrs, now),
    do: Map.put(attrs, :expires_at, DateTime.add(now, @default_days, :day))

  defp days(days) when is_integer(days), do: {:ok, days}

  defp days(days) when is_binary(days) do
    case Integer.parse(days) do
      {days, ""} -> {:ok, days}
      _ -> :error
    end
  end

  defp days(_days), do: :error

  defp validate_scopes(changeset, holder) do
    names = Ecto.Changeset.get_field(changeset, :scopes) || []
    parsed = Enum.map(names, &MCP.parse_scope/1)

    cond do
      names == [] ->
        Ecto.Changeset.add_error(changeset, :scopes, "select at least one")

      Enum.any?(parsed, &(&1 == :error)) ->
        Ecto.Changeset.add_error(changeset, :scopes, "include an unknown scope")

      refusal = ineligible(parsed, holder) ->
        Ecto.Changeset.add_error(changeset, :scopes, refusal)

      true ->
        chosen = for {:ok, scope} <- parsed, into: MapSet.new(), do: scope

        Ecto.Changeset.put_change(
          changeset,
          :scopes,
          for(scope <- MCP.grant_scopes(), scope in chosen, do: MCP.scope_name(scope))
        )
    end
  end

  # Why the holder may not grant one of the chosen scopes now, or nil.
  defp ineligible(parsed, holder) do
    cond do
      {:ok, :admin_read} in parsed and not admin_reader?(holder) ->
        "admin:read needs current access to Settings or instance settings"

      {:ok, :admin_plan} in parsed and not Operations.planner?(holder) ->
        "admin:plan needs a role that can change configuration"

      true ->
        nil
    end
  end

  defp validate_projects(changeset, holder) do
    if Ecto.Changeset.get_field(changeset, :all_projects) do
      Ecto.Changeset.put_change(changeset, :project_ids, [])
    else
      ids =
        (Ecto.Changeset.get_field(changeset, :project_ids) || []) |> Enum.uniq() |> Enum.sort()

      readable = Access.projects(holder, :query_read) ++ Access.projects(holder, :self_read)

      cond do
        changeset.errors[:project_ids] ->
          changeset

        ids == [] ->
          Ecto.Changeset.add_error(changeset, :project_ids, "choose all projects or at least one")

        ids -- readable != [] ->
          Ecto.Changeset.add_error(changeset, :project_ids, "include a project you cannot read")

        true ->
          Ecto.Changeset.put_change(changeset, :project_ids, ids)
      end
    end
  end

  defp validate_expiry(changeset, now) do
    case Ecto.Changeset.get_field(changeset, :expires_at) do
      %DateTime{} = expiry ->
        if DateTime.after?(expiry, now) and DateTime.diff(expiry, now) <= @max_days * 86_400,
          do: changeset,
          else:
            Ecto.Changeset.add_error(
              changeset,
              :expires_at,
              "must be in the future and within #{@max_days} days"
            )

      _ ->
        changeset
    end
  end

  defp issuer?(%Scope{actor_type: :human, actor_id: id} = current) when is_binary(id),
    do: Access.assured?(current)

  defp issuer?(_scope), do: false

  defp holder?(%Scope{actor_type: :human, actor_id: id}) when is_binary(id), do: true
  defp holder?(_scope), do: false

  defp admin_reader?(holder) do
    Access.permitted_for?(holder, :operator_read, nil) or
      Enum.any?(Access.configure_actions(), &Access.permitted_for?(holder, &1, nil))
  end

  defp finish(holder, action, row) do
    {:ok, _} = Access.audit(holder, action, row.id, :allowed, %{version: row.revision})

    Commands.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ixway.PubSub, topic(row.user_id), {:mcp_tokens_changed, row.id})
    end)

    :ok
  end

  defp grant(row) do
    %Grant{
      token_id: row.id,
      user_id: row.user_id,
      name: row.name,
      scopes:
        for(
          {:ok, scope} <- Enum.map(row.scopes, &MCP.parse_scope/1),
          into: MapSet.new(),
          do: scope
        ),
      project_ids: if(row.all_projects, do: :all, else: row.project_ids),
      revision: row.revision,
      expires_at: row.expires_at
    }
  end

  defp metadata(row) do
    row
    |> Map.take([
      :id,
      :name,
      :scopes,
      :all_projects,
      :project_ids,
      :status,
      :expires_at,
      :last_used_at,
      :revoked_at,
      :revision,
      :inserted_at,
      :oauth_client_id
    ])
    |> Map.put(:effective_status, effective_status(row))
  end

  defp effective_status(%Token{status: "revoked"}), do: "revoked"

  defp effective_status(row),
    do: if(DateTime.after?(row.expires_at, now()), do: "active", else: "expired")

  defp current?(%Token{status: "active", expires_at: %DateTime{} = expiry} = row, now),
    do:
      DateTime.after?(expiry, now) and
        (is_nil(row.oauth_client_id) or Settings.control_mcp_oauth_enabled?())

  defp current?(_row, _now), do: false

  # At most one write a minute per token, so calls do not write on every request.
  defp touch(%Token{id: id}, now) do
    if Commands.writable?() do
      cutoff = DateTime.add(now, -@touch_seconds, :second)

      Repo.update_all(
        from(t in Token,
          where: t.id == ^id and t.status == "active",
          where: is_nil(t.last_used_at) or t.last_used_at <= ^cutoff
        ),
        set: [last_used_at: now]
      )
    end

    :ok
  end

  defp new_token(prefix),
    do: prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp now, do: DateTime.utc_now(:second)
  defp hash(token), do: :crypto.hash(:sha256, token)
end
