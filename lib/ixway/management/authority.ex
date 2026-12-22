defmodule Ixway.Management.Authority do
  @moduledoc """
  Full, ordered external eligibility snapshots. The durable watermark and
  offboarding effects commit before this node can activate its volatile lease.
  A receipt proves the durable write; it never restores a lost boot challenge.
  """
  import Ecto.Query
  alias Ixway.{Access, ManagedAuthority, Management, Repo}
  alias Ixway.Accounts.ExternalIdentity
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Gateway.Keys
  alias Ixway.Management.{Assertion, AuthorityManifest, Canonical, Ownership}
  alias Ixway.MCP.Tokens, as: MCPTokens

  @fields ~w(operation_id installation_id authority_epoch placement_generation node_instance challenge revision issued_at_ms expires_at_ms security_eligible inference_allowed principals)
  @principal_fields ~w(directory_id binding_revision membership_generation session_epoch eligible)

  @doc "Issues an authorized renewal challenge bound to this node, installation and placement."
  @spec challenge(token :: String.t()) :: {:ok, map()} | {:error, atom()}
  def challenge(token) do
    with {:ok, installation} <- Management.identity(),
         {:ok, _} <- Assertion.verify(token, installation, "authority:write"),
         {:ok, challenge} <- ManagedAuthority.challenge() do
      {:ok,
       Map.merge(challenge, %{
         "installation_id" => installation.id,
         "authority_epoch" => installation.authority_epoch,
         "placement_generation" => installation.placement_generation
       })}
    end
  end

  @doc "Commits a complete eligibility snapshot before activating its time-limited local projection."
  @spec publish(token :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def publish(token, payload) do
    # Volatile authority must not be exposed by a caller that later rolls back
    # an enclosing transaction. The HTTP management boundary owns this commit.
    if Repo.in_transaction?() do
      {:error, :nested_transaction}
    else
      publish_committed(token, payload)
    end
  end

  @doc "Adopt a complete immutable directory manifest through this boot's fresh challenge."
  @spec publish_manifest(token :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def publish_manifest(token, payload) do
    if Repo.in_transaction?() do
      {:error, :nested_transaction}
    else
      publish_committed(token, payload, "authority.manifest.publish")
    end
  end

  defp publish_committed(token, payload, kind \\ "authority.publish") do
    with :ok <- validate_publication(payload, kind),
         {:ok, result} <-
           Management.command(token, "authority:write", kind, payload, fn i, _ ->
             apply_projection_locked(i, payload)
           end),
         _ <- Ownership.notify_committed(result),
         _ <- CodexAccounts.refresh_paused_contributions(),
         :ok <- activate_current(payload) do
      {:ok, result}
    end
  end

  defp apply_projection_locked(i, payload) do
    with {:ok, projection} <- projection(i, payload), do: apply_locked(i, projection)
  end

  # Another node can commit between command/5 returning and local activation.
  # Serialize this read against writers and reject superseded durable state.
  # This transaction writes nothing: authority refers only to a prior commit.
  defp activate_current(p) do
    Repo.transaction(fn -> activate_locked(p) end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp activate_locked(p) do
    Ixway.Installation.lock!()
    Access.lock!()
    expected_revision = p["revision"]

    rows =
      Repo.query!(
        "SELECT revision FROM managed_authority_snapshots WHERE installation_id=$1::text::uuid",
        [p["installation_id"]]
      ).rows

    with [[^expected_revision]] <- rows,
         {:ok, i} <- Management.identity(),
         {:ok, projection} <- projection(i, p),
         true <- still_bound?(projection["principals"]),
         :ok <- ManagedAuthority.activate(p["operation_id"]) do
      :ok
    else
      {:error, reason} -> Repo.rollback(reason)
      _ -> Repo.rollback(:fresh_challenge_required)
    end
  end

  defp still_bound?(principals) do
    ids = Enum.map(principals, & &1["directory_id"])

    bindings =
      Repo.all(from b in ExternalIdentity, where: b.directory_id in ^ids)
      |> Map.new(&{&1.directory_id, &1})

    Enum.all?(principals, fn p ->
      case bindings[p["directory_id"]] do
        %{revision: revision, status: status} ->
          not p["eligible"] or (revision == p["binding_revision"] and status == "active")

        _ ->
          not p["eligible"]
      end
    end)
  end

  defp validate_publication(p, "authority.publish"), do: validate(p)
  defp validate_publication(p, "authority.manifest.publish"), do: validate_manifest_lease(p)

  defp validate_manifest_lease(p) when is_map(p) do
    fields = (@fields -- ["principals"]) ++ ["manifest_sha256"]

    if Enum.sort(Map.keys(Map.delete(p, "ownership"))) == Enum.sort(fields) and
         AuthorityManifest.hash?(p["manifest_sha256"]),
       do: validate(p |> Map.delete("manifest_sha256") |> Map.put("principals", [])),
       else: {:error, :invalid_input}
  end

  defp validate_manifest_lease(_), do: {:error, :invalid_input}

  defp projection(i, %{"manifest_sha256" => _} = p) do
    with {:ok, principals} <- AuthorityManifest.load_locked(i, p),
         do: {:ok, p |> Map.delete("manifest_sha256") |> Map.put("principals", principals)}
  end

  defp projection(_i, p), do: {:ok, p}

  defp validate(p) when is_map(p) do
    if valid_shape?(p) and
         valid_counter?(p["revision"]) and
         valid_challenge?(p) and valid_times?(p) and
         is_boolean(p["security_eligible"]) and is_boolean(p["inference_allowed"]) and
         valid_principals?(p["principals"], 128) do
      :ok
    else
      {:error, :invalid_input}
    end
  end

  defp validate(_), do: {:error, :invalid_input}

  defp valid_shape?(p) do
    Enum.sort(Map.keys(Map.delete(p, "ownership"))) == Enum.sort(@fields) and
      (not Map.has_key?(p, "ownership") or Ownership.valid?(p["ownership"]))
  end

  defp valid_challenge?(p),
    do:
      match?({:ok, _}, Ecto.UUID.cast(p["node_instance"])) and
        is_binary(p["challenge"]) and Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, p["challenge"])

  defp valid_times?(p) do
    now = System.system_time(:millisecond)

    is_integer(p["issued_at_ms"]) and p["issued_at_ms"] <= now + 5_000 and
      is_integer(p["expires_at_ms"]) and p["expires_at_ms"] > now + 5_000 and
      p["expires_at_ms"] <= p["issued_at_ms"] + ManagedAuthority.lease_ms() and
      p["expires_at_ms"] > p["issued_at_ms"]
  end

  @doc false
  @spec valid_principals?(principals :: term(), limit :: pos_integer()) :: boolean()
  def valid_principals?(principals, limit),
    do:
      is_list(principals) and length(principals) <= limit and
        Enum.all?(principals, &valid_principal?/1) and
        length(Enum.uniq_by(principals, & &1["directory_id"])) == length(principals)

  defp valid_principal?(p) when is_map(p) do
    Enum.sort(Map.keys(p)) == Enum.sort(@principal_fields) and
      is_binary(p["directory_id"]) and byte_size(p["directory_id"]) in 1..255 and
      Enum.all?(~w(binding_revision membership_generation session_epoch), fn key ->
        valid_counter?(p[key])
      end) and is_boolean(p["eligible"])
  end

  defp valid_principal?(_), do: false

  defp valid_counter?(value),
    do: is_integer(value) and value > 0 and value <= 9_223_372_036_854_775_807

  defp apply_locked(i, p) do
    Access.lock!()
    # High-frequency lease observations are not permanent business operations.
    # Old payload expiry plus the retained watermark prevent their replay even
    # after the receipt is pruned. All other management receipts remain durable.
    Repo.query!(
      "DELETE FROM management_receipts WHERE kind IN ('authority.publish','authority.manifest.publish') AND inserted_at < clock_timestamp()-interval '24 hours'"
    )

    hash =
      Canonical.digest(Map.take(p, ~w(security_eligible inference_allowed principals ownership)))

    with true <-
           p["installation_id"] == i.id and p["authority_epoch"] === i.authority_epoch and
             p["placement_generation"] === i.placement_generation,
         :ok <- watermark(i, p, hash),
         {:ok, members} <- principals(p["principals"]),
         {:ok, ownership} <- Ownership.apply_locked(i, p["ownership"], members),
         eligible = p["security_eligible"] and owner_eligible?(members),
         :ok <-
           ManagedAuthority.prepare(p["operation_id"], p["challenge"], %{
             installation_id: i.id,
             node_instance: p["node_instance"],
             revision: p["revision"],
             expires_at_ms: p["expires_at_ms"],
             security_eligible: eligible,
             inference_allowed: p["inference_allowed"],
             members: members
           }) do
      result = %{
        "operation_id" => p["operation_id"],
        "status" => "committed",
        "installation_id" => i.id,
        "revision" => p["revision"],
        "expires_at_ms" => p["expires_at_ms"],
        "node_instance" => p["node_instance"]
      }

      {:ok, if(ownership, do: Map.put(result, "ownership", ownership), else: result)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_input}
    end
  end

  defp owner_eligible?(members) do
    ids = for {id, %{"eligible" => true}} <- members, do: id

    Repo.exists?(
      from u in Ixway.Accounts.User,
        where:
          u.id in ^ids and u.role == "owner" and u.status == "active" and
            u.identity_source == "external"
    )
  end

  defp watermark(i, p, hash) do
    previous =
      Repo.query!(
        "SELECT epoch,generation,revision,projection_hash,issued_at_ms FROM managed_authority_snapshots WHERE installation_id=$1::text::uuid",
        [i.id]
      ).rows

    valid =
      case previous do
        [] ->
          true

        [[epoch, generation, revision, previous_hash, issued]] ->
          epoch == i.authority_epoch and generation == i.placement_generation and
            p["issued_at_ms"] >= issued and
            (p["revision"] > revision or (p["revision"] == revision and hash == previous_hash))
      end

    if valid do
      Repo.query!(
        """
        INSERT INTO managed_authority_snapshots
          (installation_id,epoch,generation,revision,projection_hash,issued_at_ms,expires_at_ms)
        VALUES ($1::text::uuid,$2,$3,$4,$5,$6,$7)
        ON CONFLICT(installation_id) DO UPDATE SET revision=excluded.revision,
          projection_hash=excluded.projection_hash,issued_at_ms=excluded.issued_at_ms,
          expires_at_ms=excluded.expires_at_ms
        """,
        [
          i.id,
          i.authority_epoch,
          i.placement_generation,
          p["revision"],
          hash,
          p["issued_at_ms"],
          p["expires_at_ms"]
        ]
      )

      :ok
    else
      {:error, :revision_conflict}
    end
  end

  defp principals(entries) do
    with {:ok, pairs} <- bound_principals(entries),
         :ok <- offboard_missing(pairs) do
      Enum.each(pairs, fn {binding, principal, previous} ->
        reconcile_principal(binding, principal, previous)
      end)

      store_principals(pairs)
      {:ok, Map.new(pairs, fn {binding, principal, _} -> {binding.user_id, principal} end)}
    end
  end

  defp bound_principals(entries) do
    ids = Enum.map(entries, & &1["directory_id"])
    bindings = Repo.all(from b in ExternalIdentity, where: b.directory_id in ^ids)
    by_directory = Map.new(bindings, &{&1.directory_id, &1})

    previous =
      Repo.query!(
        "SELECT binding_id::text,membership_generation,session_epoch,eligible FROM managed_authority_principals WHERE binding_id=ANY($1::text[]::uuid[])",
        [Enum.map(bindings, & &1.id)]
      ).rows
      |> Map.new(fn [id, generation, epoch, eligible] -> {id, {generation, epoch, eligible}} end)

    Enum.reduce_while(entries, {:ok, []}, fn p, {:ok, pairs} ->
      binding = by_directory[p["directory_id"]]
      old = binding && previous[binding.id]

      case bound_principal(binding, p, old) do
        {:ok, pair} -> {:cont, {:ok, [pair | pairs]}}
        error -> {:halt, error}
      end
    end)
  end

  defp bound_principal(%ExternalIdentity{} = binding, p, previous) do
    with true <- binding.revision == p["binding_revision"],
         true <- not p["eligible"] or binding.status == "active",
         :ok <- current_generation(p, previous) do
      {:ok, {binding, p, previous}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :identity_reconciliation_required}
    end
  end

  defp bound_principal(_, _, _), do: {:error, :identity_reconciliation_required}

  defp current_generation(_p, nil), do: :ok

  defp current_generation(p, {generation, epoch, _}) do
    if p["membership_generation"] >= generation and p["session_epoch"] >= epoch,
      do: :ok,
      else: {:error, :revision_conflict}
  end

  defp offboard_missing(pairs) do
    members = MapSet.new(pairs, fn {binding, _, _} -> binding.user_id end)

    known =
      Repo.query!(
        "SELECT user_id::text FROM managed_authority_principals WHERE eligible LIMIT 1025"
      ).rows

    if length(known) <= 1_024 do
      for [id] <- known, not MapSet.member?(members, id) do
        offboard(id)

        Repo.query!(
          "UPDATE managed_authority_principals SET eligible=false WHERE user_id=$1::text::uuid",
          [id]
        )
      end

      :ok
    else
      {:error, :identity_reconciliation_required}
    end
  end

  defp reconcile_principal(binding, p, nil) do
    if not p["eligible"], do: offboard(binding.user_id)
  end

  defp reconcile_principal(binding, p, {generation, epoch, eligible}) do
    cond do
      p["membership_generation"] > generation or (eligible and not p["eligible"]) ->
        offboard(binding.user_id)

      p["session_epoch"] > epoch ->
        delete_sessions(binding.user_id)

      true ->
        :ok
    end
  end

  defp store_principals([]), do: :ok

  defp store_principals(pairs) do
    rows =
      Enum.map(pairs, fn {binding, p, _} ->
        Map.take(p, ~w(membership_generation session_epoch eligible))
        |> Map.merge(%{"binding_id" => binding.id, "user_id" => binding.user_id})
      end)

    Repo.query!(
      """
      INSERT INTO managed_authority_principals(binding_id,user_id,membership_generation,session_epoch,eligible)
      SELECT binding_id::uuid,user_id::uuid,membership_generation,session_epoch,eligible
      FROM jsonb_to_recordset($1) AS p(binding_id text,user_id text,membership_generation bigint,session_epoch bigint,eligible boolean)
      ON CONFLICT(binding_id) DO UPDATE SET membership_generation=excluded.membership_generation,
        session_epoch=excluded.session_epoch,eligible=excluded.eligible
      """,
      [rows]
    )

    :ok
  end

  @doc false
  @spec offboard(id :: Ecto.UUID.t()) :: Postgrex.Result.t()
  def offboard(id) do
    CodexAccounts.pause_contributions(id)
    Ownership.revoke_user(id)
    delete_sessions(id)
    Repo.query!("DELETE FROM account_access_grants WHERE user_id=$1::text::uuid", [id])
    Repo.query!("DELETE FROM account_unit_grants WHERE user_id=$1::text::uuid", [id])

    Repo.query!(
      """
      UPDATE users SET role='member',self_content=false,people_read=false,content_read=false,
        export_aggregate=false,export_content=false,unit_scoped=false,access_version=access_version+1
      WHERE id=$1::text::uuid
      """,
      [id]
    )

    Repo.query!(
      "UPDATE virtual_keys SET status='revoked' WHERE owner_user_id=$1::text::uuid AND custody_kind='personal' AND status='active' RETURNING id::text,name,project_id::text",
      [id]
    ).rows
    |> Keys.record_revoked_rows("managed")

    Repo.query!(
      "UPDATE telemetry_credentials SET status='revoked' WHERE owner_user_id=$1::text::uuid AND custody_kind='personal' AND status='active'",
      [id]
    )

    # Service credentials must receive an explicit new custody decision. Merely
    # rejoining cannot reactivate an old custodian's automation or shared key.
    Repo.query!(
      "UPDATE virtual_keys SET status='revoked' WHERE service_custodian_user_id=$1::text::uuid AND status='active' RETURNING id::text,name,project_id::text",
      [id]
    ).rows
    |> Keys.record_revoked_rows("managed")

    Repo.query!(
      "UPDATE telemetry_credentials SET status='revoked' WHERE service_custodian_user_id=$1::text::uuid AND status='active'",
      [id]
    )

    Repo.query!(
      "UPDATE automation_identities SET status='revoked',revision=revision+1 WHERE custodian_user_id=$1::text::uuid AND status='active'",
      [id]
    )
  end

  # Ending a person's sessions also revokes their personal MCP tokens.
  defp delete_sessions(id) do
    Repo.delete_all(from t in Ixway.Accounts.UserToken, where: t.user_id == ^id)
    MCPTokens.revoke_for_account(id)
  end
end
