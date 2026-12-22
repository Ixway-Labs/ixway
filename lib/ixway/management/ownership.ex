defmodule Ixway.Management.Ownership do
  @moduledoc """
  Explicit external owner assignments inside an ordered authority publication.
  Each assignment binds one directory identity and membership incarnation for
  its entire lifetime. Removal or ineligibility burns that grant permanently;
  ordinary eligibility renewal can never restore a previously withdrawn owner.

  Call under the installation and access locks, in the authority transaction.
  This contract changes only the owner role. It supplies neither authentication
  assurance nor independent disclosure grants and never clears local suspension.
  """
  alias Ixway.{Access, Repo}
  alias Ixway.Management.Canonical

  @grant_fields ~w(directory_id grant_id membership_generation)

  @doc "Checks the ownership revision, grant bounds and uniqueness of grant and directory IDs."
  @spec valid?(ownership :: term()) :: boolean()
  def valid?(%{"revision" => revision, "grants" => grants} = ownership) do
    map_size(ownership) == 2 and counter?(revision) and is_list(grants) and
      length(grants) <= 128 and Enum.all?(grants, &valid_grant?/1) and
      length(Enum.uniq_by(grants, & &1["grant_id"])) == length(grants) and
      length(Enum.uniq_by(grants, & &1["directory_id"])) == length(grants)
  end

  def valid?(_), do: false

  defp valid_grant?(g) when is_map(g) do
    Enum.sort(Map.keys(g)) == @grant_fields and
      canonical_uuid?(g["grant_id"]) and
      is_binary(g["directory_id"]) and byte_size(g["directory_id"]) in 1..255 and
      counter?(g["membership_generation"])
  end

  defp valid_grant?(_), do: false
  defp canonical_uuid?(id), do: is_binary(id) and Ecto.UUID.cast(id) == {:ok, id}
  defp counter?(n), do: is_integer(n) and n > 0 and n <= 9_223_372_036_854_775_807

  @doc "Reconciles externally assigned owners with current membership under the installation and access locks."
  @spec apply_locked(installation :: map(), ownership :: map() | nil, members :: map()) ::
          {:ok, map() | nil} | {:error, atom()}
  def apply_locked(installation, nil, _members) do
    case previous(installation.id) do
      [] -> {:ok, nil}
      _ -> {:error, :ownership_contract_required}
    end
  end

  def apply_locked(installation, ownership, members) do
    grants = Enum.sort_by(ownership["grants"], & &1["directory_id"])
    revision = ownership["revision"]

    with :ok <- watermark(installation.id, revision, Canonical.digest(grants)) do
      revoke_missing(grants)

      with {:ok, effective} <- reconcile(grants, revision, members) do
        changed = assign_roles(effective)

        {:ok,
         %{
           "revision" => revision,
           "effective_grants" => Enum.map(effective, &elem(&1, 0)),
           "access_changed" => changed
         }}
      end
    end
  end

  @doc "Broadcasts an access change only when a committed ownership update changed local roles."
  @spec notify_committed(result :: map()) :: :ok
  def notify_committed(%{"ownership" => %{"access_changed" => true}}),
    do: Access.notify_all()

  def notify_committed(_), do: :ok

  @doc "Permanently revokes active owner grants associated with the user’s directory identities."
  @spec revoke_user(id :: Ecto.UUID.t()) :: Postgrex.Result.t()
  def revoke_user(id) do
    Repo.query!(
      """
      UPDATE managed_owner_grants SET revoked=true
      WHERE NOT revoked AND directory_id IN
        (SELECT directory_id FROM external_identities WHERE user_id=$1::text::uuid)
      """,
      [id]
    )
  end

  defp previous(id),
    do:
      Repo.query!(
        "SELECT revision,projection_hash FROM managed_ownership_state WHERE installation_id=$1::text::uuid",
        [id]
      ).rows

  defp watermark(id, revision, hash) do
    valid =
      case previous(id) do
        [] ->
          true

        [[old_revision, old_hash]] ->
          revision > old_revision or (revision == old_revision and hash == old_hash)
      end

    if valid do
      Repo.query!(
        """
        INSERT INTO managed_ownership_state(installation_id,revision,projection_hash)
        VALUES($1::text::uuid,$2,$3) ON CONFLICT(installation_id)
        DO UPDATE SET revision=excluded.revision,projection_hash=excluded.projection_hash
        """,
        [id, revision, hash]
      )

      :ok
    else
      {:error, :ownership_revision_conflict}
    end
  end

  defp revoke_missing(grants) do
    Repo.query!(
      "UPDATE managed_owner_grants SET revoked=true WHERE NOT revoked AND NOT(grant_id=ANY($1::text[]::uuid[]))",
      [Enum.map(grants, & &1["grant_id"])]
    )
  end

  defp reconcile(grants, revision, members) do
    Enum.reduce_while(grants, {:ok, []}, fn grant, {:ok, effective} ->
      case reconcile_grant(grant, revision, members) do
        {:ok, nil} -> {:cont, {:ok, effective}}
        {:ok, user_id} -> {:cont, {:ok, effective ++ [{grant, user_id}]}}
        error -> {:halt, error}
      end
    end)
  end

  defp reconcile_grant(g, revision, members) do
    rows =
      Repo.query!(
        """
        SELECT b.user_id::text,b.status,u.status FROM external_identities b
        JOIN users u ON u.id=b.user_id WHERE b.directory_id=$1
        """,
        [g["directory_id"]]
      ).rows

    case rows do
      [[id, binding_status, user_status]] ->
        p = Map.get(members, id, %{})

        eligible =
          binding_status == "active" and user_status == "active" and p["eligible"] == true and
            p["membership_generation"] == g["membership_generation"]

        with {:ok, revoked} <- store_grant(g, revision, not eligible) do
          {:ok, if(revoked, do: nil, else: id)}
        end

      _ ->
        {:error, :identity_reconciliation_required}
    end
  end

  defp store_grant(g, revision, revoke) do
    Repo.query!(
      """
      INSERT INTO managed_owner_grants(grant_id,directory_id,membership_generation,first_revision,revoked)
      VALUES($1::text::uuid,$2,$3,$4,$5) ON CONFLICT(grant_id) DO NOTHING
      """,
      [g["grant_id"], g["directory_id"], g["membership_generation"], revision, revoke]
    )

    [[directory, generation, revoked]] =
      Repo.query!(
        "SELECT directory_id,membership_generation,revoked FROM managed_owner_grants WHERE grant_id=$1::text::uuid",
        [g["grant_id"]]
      ).rows

    if directory == g["directory_id"] and generation == g["membership_generation"] do
      if revoke and not revoked do
        Repo.query!(
          "UPDATE managed_owner_grants SET revoked=true WHERE grant_id=$1::text::uuid",
          [g["grant_id"]]
        )
      end

      {:ok, revoke or revoked}
    else
      {:error, :ownership_grant_conflict}
    end
  end

  defp assign_roles(effective) do
    ids = Enum.map(effective, &elem(&1, 1))

    demoted =
      Repo.query!(
        """
        UPDATE users SET role='member',access_version=access_version+1
        WHERE identity_source='external' AND role='owner' AND NOT(id=ANY($1::text[]::uuid[]))
        """,
        [ids]
      )

    promoted =
      Repo.query!(
        "UPDATE users SET role='owner',access_version=access_version+1 WHERE role<>'owner' AND id=ANY($1::text[]::uuid[])",
        [ids]
      )

    demoted.num_rows + promoted.num_rows > 0
  end
end
