defmodule Ixway.MCP.CredentialEntries do
  @moduledoc """
  Single-use, short-lived credential-entry pages (ADR-0281 decision 6).

  - A harness calls `request_credential_entry`. Ixway creates an entry bound
    to the person and token, with a fresh secret name, and returns a URL
    `/configure/mcp-changes/credential/<random>`. The URL carries no
    credential, and only a hash of its random part is stored.
  - Only the holder, signed in and freshly assured, can open the page and
    store a key, and only while the token that requested it is still active. Storing creates a new secret through the checked secrets
    writer with source `"mcp"`, and never overwrites an existing secret.
  - The harness learns only whether the secret is now set, then names it in
    a `provider.add` operation.

  ## The random part

  32 random bytes, base64url without padding (43 characters). The row keeps
  its SHA-256 in `entry_hash`. A path that is malformed, unknown or another
  person's reads as `:not_found`, so a guess learns nothing.

  ## Secret names

  `<purpose>.mcp.<10 hex digits>`, such as `provider.mcp.3f9a0c41d2`. It
  matches `Ixway.Operator.Secret`'s name format. `purpose` is any purpose the
  secret schema accepts.
  """

  import Ecto.Query

  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.MCP.{Context, CredentialEntry, Grant, Token}
  alias Ixway.Operator.{Secret, Secrets}

  @ttl_minutes 15
  @max_label 120
  @max_open 10
  @path_prefix "/configure/mcp-changes/credential/"
  @raw_pattern ~r/\A[A-Za-z0-9_-]{43}\z/

  @doc "Minutes an entry page stays open."
  @spec ttl_minutes() :: pos_integer()
  def ttl_minutes, do: @ttl_minutes

  @doc "Whether `raw` has the shape of an entry page's random part."
  @spec raw?(raw :: term()) :: boolean()
  def raw?(raw), do: is_binary(raw) and Regex.match?(@raw_pattern, raw)

  @doc "The page path for an entry's random part."
  @spec path(raw :: String.t()) :: String.t()
  def path(raw), do: @path_prefix <> raw

  @doc """
  Opens an entry for the token holder. `attrs` has `"label"` (what to paste,
  such as "OpenAI API key") and `"purpose"` (`"provider"`, or another purpose
  `Ixway.Operator.Secret` accepts).

  It returns the entry and the page path, whose random part exists only in
  this return value.
  """
  @spec create(context :: Context.t(), attrs :: map()) ::
          {:ok, CredentialEntry.t(), path :: String.t()} | {:error, String.t()}
  def create(%Context{scope: scope, grant: %Grant{} = grant}, attrs) when is_map(attrs) do
    now = now()

    with :ok <- writable(),
         {:ok, holder} <- holder(scope, grant),
         {:ok, label} <- label(attrs),
         {:ok, purpose} <- purpose(attrs),
         :ok <- below_open(holder.actor_id, now) do
      raw = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

      entry =
        Repo.insert!(%CredentialEntry{
          user_id: holder.actor_id,
          token_id: grant.token_id,
          entry_hash: hash(raw),
          secret_name: secret_name(purpose),
          purpose: purpose,
          label: label,
          expires_at: DateTime.add(now, @ttl_minutes, :minute)
        })

      audit(holder, :mcp_credential_entry_create, entry, :allowed)
      {:ok, entry, path(raw)}
    end
  end

  def create(_context, _attrs), do: {:error, "This token cannot request a credential."}

  @doc "The open entry behind a page path's random part, if the scope holds it."
  @spec fetch_open(scope :: Scope.t(), raw :: String.t()) ::
          {:ok, CredentialEntry.t()} | {:error, :not_found | :expired | :closed}
  def fetch_open(scope, raw) do
    with {:ok, entry} <- fetch_own(scope, raw), do: open(entry, now())
  end

  @doc """
  Stores the pasted value as a new secret and closes the entry. The scope
  must be the holder and freshly assured.

  The value is passed to `Ixway.Operator.Secrets.put_checked/3` and nowhere
  else: it is not logged, audited or returned. A refusal from the secrets
  writer (a blank value, a managed name) comes back as a sentence.
  """
  @spec consume(scope :: Scope.t(), raw :: String.t(), value :: String.t()) ::
          :ok
          | {:error,
             :not_found | :expired | :closed | :forbidden | :not_assured | :exists | String.t()}
  def consume(scope, raw, value) do
    with {:ok, entry} <- fetch_own(scope, raw),
         {:ok, entry} <- open(entry, now()),
         :ok <- assured(scope),
         :ok <- present(value),
         :ok <- writable_atom() do
      store(scope, entry, value)
    end
  end

  @doc "Whether the entry's secret has been stored. The harness sees only this."
  @spec status(context :: Context.t(), entry_id :: Ecto.UUID.t()) ::
          {:ok, :waiting | :stored | :expired} | {:error, :not_found}
  def status(context, entry_id) do
    case lookup(context, entry_id) do
      {:ok, state, _entry} -> {:ok, state}
      error -> error
    end
  end

  @doc """
  The entry's state with its row, for the token that opened it. The row
  names the secret and holds no value.
  """
  @spec lookup(context :: Context.t(), entry_id :: Ecto.UUID.t()) ::
          {:ok, :waiting | :stored | :expired, CredentialEntry.t()} | {:error, :not_found}
  def lookup(%Context{grant: %Grant{user_id: user_id, token_id: token_id}}, entry_id) do
    with {:ok, id} <- Ecto.UUID.cast(entry_id),
         %CredentialEntry{} = entry <-
           Repo.get_by(CredentialEntry, id: id, user_id: user_id, token_id: token_id) do
      {:ok, state(entry, now()), entry}
    else
      _ -> {:error, :not_found}
    end
  end

  def lookup(_context, _entry_id), do: {:error, :not_found}

  # ── Creating ─────────────────────────────────────────────────────────────

  defp writable do
    if Commands.writable?(),
      do: :ok,
      else: {:error, "This installation is read-only; no credential can be stored."}
  end

  defp writable_atom, do: if(Commands.writable?(), do: :ok, else: {:error, :forbidden})

  defp holder(scope, %Grant{user_id: user_id}) do
    case Access.current(scope) do
      %Scope{actor_type: :human, actor_id: ^user_id} = current -> {:ok, current}
      _ -> {:error, "This token's holder can no longer store credentials."}
    end
  end

  defp label(attrs) do
    case attrs |> Map.get("label") |> text() do
      label when byte_size(label) > 0 ->
        if String.length(label) <= @max_label,
          do: {:ok, label},
          else: {:error, "The label must be 1 to #{@max_label} characters."}

      _ ->
        {:error, "The label must be 1 to #{@max_label} characters."}
    end
  end

  defp text(value) when is_binary(value),
    do: value |> String.replace_invalid() |> String.replace(<<0>>, "") |> String.trim()

  defp text(_value), do: ""

  # Any purpose the secret schema accepts, checked by that schema.
  defp purpose(attrs) do
    purpose = Map.get(attrs, "purpose", "provider")

    valid? =
      is_binary(purpose) and
        Secret.reference_changeset(%Secret{}, %{name: secret_name("x"), purpose: purpose}).valid?

    if valid?, do: {:ok, purpose}, else: {:error, "The purpose is not one Ixway stores."}
  end

  defp below_open(user_id, now) do
    open =
      Repo.aggregate(
        from(e in CredentialEntry,
          where:
            e.user_id == ^user_id and is_nil(e.consumed_at) and is_nil(e.revoked_at) and
              e.expires_at > ^now
        ),
        :count
      )

    if open < @max_open,
      do: :ok,
      else:
        {:error,
         "#{@max_open} credential pages are already open. Ask the person to use or let them expire first."}
  end

  defp secret_name(purpose) do
    suffix = 5 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    "#{purpose}.mcp.#{suffix}"
  end

  # ── Reading ──────────────────────────────────────────────────────────────

  defp fetch_own(scope, raw) do
    with user_id when is_binary(user_id) <- user_id(scope),
         true <- raw?(raw),
         %CredentialEntry{} = entry <-
           Repo.get_by(CredentialEntry, entry_hash: hash(raw), user_id: user_id) do
      {:ok, entry}
    else
      _ -> {:error, :not_found}
    end
  end

  # An entry is only as current as the token that asked for it: revoking or
  # expiring that token (including on suspension) closes its open pages.
  defp open(entry, now) do
    case state(entry, now) do
      :waiting -> if token_current?(entry, now), do: {:ok, entry}, else: {:error, :closed}
      :expired when is_nil(entry.revoked_at) -> {:error, :expired}
      _closed -> {:error, :closed}
    end
  end

  # FOR SHARE: a revocation locks the token FOR UPDATE, so a store and a
  # revocation of the same token cannot interleave.
  defp token_current?(%CredentialEntry{token_id: token_id}, now) do
    Repo.exists?(
      from t in Token,
        where: t.id == ^token_id and t.status == "active" and t.expires_at > ^now,
        lock: "FOR SHARE"
    )
  end

  defp state(%CredentialEntry{consumed_at: %DateTime{}}, _now), do: :stored
  defp state(%CredentialEntry{revoked_at: %DateTime{}}, _now), do: :expired

  defp state(%CredentialEntry{expires_at: expires_at}, now),
    do: if(DateTime.after?(expires_at, now), do: :waiting, else: :expired)

  defp user_id(%Scope{user: %{id: id}}) when is_binary(id), do: id
  defp user_id(_scope), do: nil

  # ── Storing ──────────────────────────────────────────────────────────────

  defp assured(scope) do
    if Access.assured?(Access.current(scope)), do: :ok, else: {:error, :not_assured}
  end

  defp present(value) when is_binary(value) and value != "", do: :ok
  defp present(_value), do: {:error, "Paste the credential before saving."}

  defp store(scope, entry, value) do
    Commands.run(
      scope,
      &(holder?(&1, entry) and Access.assured?(&1)),
      fn -> store_locked(scope, entry.id, value) end,
      fn -> {:error, :forbidden} end,
      %{action: :mcp_credential_entry_store, resource: entry.id, correlation_id: entry.id}
    )
  end

  defp holder?(%Scope{actor_type: :human, actor_id: id}, %CredentialEntry{user_id: id}), do: true
  defp holder?(_current, _entry), do: false

  defp store_locked(scope, id, value) do
    now = now()
    locked = Repo.one!(from e in CredentialEntry, where: e.id == ^id, lock: "FOR UPDATE")

    with {:ok, locked} <- open(locked, now),
         :ok <- new_name(locked.secret_name),
         {:ok, _secret} <- put(scope, locked, value) do
      locked
      |> Ecto.Changeset.change(consumed_at: now)
      |> Repo.update!()

      audit(scope, :mcp_credential_entry_store, locked, :stored)
      :ok
    end
  end

  # The secrets writer takes the same lock per name, so no other writer can
  # create this name between the check and the write.
  defp new_name(name) do
    Repo.query!("SELECT pg_advisory_xact_lock(19102026, hashtext($1))", [name])

    if Repo.exists?(from s in Secret, where: s.name == ^name),
      do: {:error, :exists},
      else: :ok
  end

  defp put(scope, entry, value) do
    case Secrets.put_checked(
           scope,
           %{name: entry.secret_name, purpose: entry.purpose, value: value},
           "mcp"
         ) do
      {:ok, secret} -> {:ok, secret}
      {:error, :forbidden} -> {:error, :forbidden}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, refusal(changeset)}
      {:error, _reason} -> {:error, "The credential could not be stored."}
    end
  end

  # Only the changeset's messages, never its changes: the value is in them.
  defp refusal(%Ecto.Changeset{errors: errors}) do
    case errors do
      [{field, {message, _opts}} | _] -> "The #{field} #{message}."
      _ -> "The credential could not be stored."
    end
  end

  # ── Shared ───────────────────────────────────────────────────────────────

  defp hash(raw), do: :crypto.hash(:sha256, raw)

  defp audit(scope, action, entry, outcome) do
    {:ok, _} =
      Access.audit(scope, action, entry.id, outcome, %{
        correlation_id: entry.id,
        token_id: entry.token_id
      })

    :ok
  end

  defp now, do: DateTime.utc_now(:second)
end
