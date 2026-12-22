defmodule Ixway.Management.Directory do
  @moduledoc """
  Signed, revisioned directory bindings for one installation. The first binding
  can create its owner only while the user table is empty. Every later binding
  starts as a member; platform roles never confer installation authority.

  Revocation is a security denial, including for the last owner. It permanently
  suspends the account and expires sessions; it is not an ownership transfer.
  The management receipt is committed atomically with the binding and user.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Management, Repo}
  alias Ixway.Accounts.{ExternalIdentity, OIDC, User, UserToken}
  alias Ixway.Codex.Accounts, as: CodexAccounts

  @doc "Applies a signed directory binding under the current installation revision."
  @spec bind(token :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def bind(token, payload) do
    command(token, "directory.bind", payload, fn -> bind_locked(payload) end)
  end

  @doc "Revokes a directory identity and notifies peers after the change commits."
  @spec revoke(token :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def revoke(token, payload) do
    result = command(token, "directory.revoke", payload, fn -> revoke_locked(payload) end)

    case result do
      {:ok, %{"user_id" => id}} ->
        Commands.after_commit(fn -> notify_revocation(id) end)

      _ ->
        :ok
    end

    result
  end

  defp notify_revocation(id) do
    CodexAccounts.refresh_contributions(id)
    Ixway.ManagedAuthority.revoke(id)

    if not Repo.exists?(from u in User, where: u.role == "owner" and u.status == "active"),
      do: Ixway.ManagedAuthority.suspend()
  end

  defp command(token, kind, payload, fun) do
    result =
      Management.command(token, "directory:write", kind, payload, fn _, _ ->
        Access.lock!()
        fun.()
      end)

    if match?({:ok, _}, result), do: Commands.after_commit(&Access.notify_all/0)
    result
  end

  defp bind_locked(
         %{
           "operation_id" => _,
           "directory_id" => directory_id,
           "issuer" => issuer,
           "subject" => subject,
           "client_id" => client_id,
           "email" => email,
           "initial_owner" => owner,
           "expected_revision" => 0
         } = payload
       )
       when map_size(payload) == 8 and is_boolean(owner) do
    with true <- OIDC.enabled?(),
         true <- valid_text?(directory_id, 255) and valid_text?(subject, 255),
         true <- issuer == OIDC.config()[:issuer] and client_id == OIDC.config()[:client_id],
         true <- is_binary(email) and byte_size(email) in 3..160,
         true <- owner != Repo.exists?(User),
         false <-
           Repo.exists?(
             from i in ExternalIdentity,
               where:
                 i.directory_id == ^directory_id or
                   (i.issuer == ^issuer and i.subject == ^subject and i.client_id == ^client_id)
           ),
         {:ok, user} <- create_user(email, owner) do
      binding =
        Repo.insert!(%ExternalIdentity{
          directory_id: directory_id,
          issuer: issuer,
          subject: subject,
          client_id: client_id,
          user_id: user.id
        })

      {:ok, receipt(payload, binding)}
    else
      {:error, %Ecto.Changeset{}} -> {:error, :identity_reconciliation_required}
      _ -> {:error, :identity_reconciliation_required}
    end
  end

  defp bind_locked(_), do: {:error, :invalid_input}

  defp create_user(email, owner) do
    %User{}
    |> User.external_changeset(email, if(owner, do: "owner", else: "member"))
    |> Repo.insert()
  end

  defp revoke_locked(
         %{"operation_id" => _, "directory_id" => id, "expected_revision" => revision} = payload
       )
       when map_size(payload) == 3 and is_binary(id) and is_integer(revision) and revision > 0 do
    case Repo.get_by(ExternalIdentity, directory_id: id) do
      %ExternalIdentity{revision: ^revision, status: "active"} = binding ->
        binding =
          binding
          |> Ecto.Changeset.change(status: "revoked", revision: revision + 1)
          |> Repo.update!()

        user = Repo.get!(User, binding.user_id)

        user
        |> Ecto.Changeset.change(status: "suspended", access_version: user.access_version + 1)
        |> Repo.update!()

        Repo.delete_all(from t in UserToken, where: t.user_id == ^user.id)
        Management.Authority.offboard(user.id)
        {:ok, receipt(payload, binding)}

      _ ->
        {:error, :revision_conflict}
    end
  end

  defp revoke_locked(_), do: {:error, :invalid_input}

  defp receipt(payload, binding),
    do: %{
      "operation_id" => payload["operation_id"],
      "status" => "committed",
      "directory_id" => binding.directory_id,
      "user_id" => binding.user_id,
      "revision" => binding.revision,
      "identity_status" => binding.status
    }

  defp valid_text?(value, max), do: is_binary(value) and byte_size(value) in 1..max
end
