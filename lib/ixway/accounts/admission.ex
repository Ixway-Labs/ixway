defmodule Ixway.Accounts.Admission do
  alias Ixway.Access.AuditEvents
  @moduledoc "Closed bootstrap, verified invitation admission, and deployment-owner recovery."
  import Ecto.Query
  alias Ixway.Access

  alias Ixway.Accounts.{
    AccessAudit,
    AccessGrant,
    AuthAttempts,
    IdentityPolicy,
    Invitation,
    User,
    UserNotifier,
    UserToken
  }

  alias Ixway.MCP.Tokens, as: MCPTokens
  alias Ixway.Repo
  @disclosures ~w(people_read content_read export_aggregate export_content)a

  @doc "Checks delegation before issuing a single-use invitation and returning its private token."
  @spec invite(scope :: Ixway.Accounts.Scope.t(), attrs :: map()) ::
          {:ok, {Invitation.t(), String.t()}} | {:error, atom() | Ecto.Changeset.t()}
  def invite(scope, attrs) do
    project_id = value(attrs, :project_id)
    Access.change(scope, fn -> invite_locked(scope, attrs, project_id) end)
  end

  defp invite_locked(scope, attrs, project_id) do
    attrs = bounded_invitation(scope, attrs, project_id)

    with :ok <- Ixway.ManagedPolicy.local_admission(),
         :ok <- local_invitations_open(),
         :ok <- Access.authorize(scope, :access_manage, project_id),
         :ok <- Access.delegation(scope, attrs, project_id),
         do: create_invitation(scope, attrs)
  end

  defp create_invitation(scope, attrs) do
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    changeset =
      Invitation.changeset(
        %Invitation{},
        Map.merge(Map.take(attrs, ["email", "project_id", "role"]), %{
          "token_hash" => hash(token),
          "inviter_id" => Access.current(scope).actor_id,
          "grants" => invitation_grants(attrs),
          "expires_at" => DateTime.add(now(), 7, :day)
        })
      )

    with {:ok, invitation} <- Repo.insert(changeset) do
      {:ok, _} = Access.audit(scope, :invitation_create, invitation.id, :allowed)
      {:ok, {invitation, token}}
    end
  end

  defp invitation_grants(attrs) do
    grants =
      Map.new(@disclosures, fn field ->
        {to_string(field), disclosure_enabled?(value(attrs, field))}
      end)

    if Map.has_key?(attrs, "expires_at"),
      do: Map.put(grants, "expires_at", attrs["expires_at"]),
      else: grants
  end

  defp disclosure_enabled?(value), do: Ecto.Type.cast(:boolean, value) == {:ok, true}

  @doc "Creates a pending account without consuming the invitation before email verification."
  @spec register(attrs :: map()) :: {:ok, User.t()} | {:error, atom() | Ecto.Changeset.t()}
  def register(attrs) when is_map(attrs) do
    if Ixway.Commands.writable?() do
      with :ok <- Ixway.ManagedPolicy.local_admission(), do: register_local(attrs)
    else
      {:error, :forbidden}
    end
  end

  def register(_), do: {:error, :invitation_required}

  defp register_local(attrs) do
    email = value(attrs, :email)
    token = value(attrs, :invitation_token)
    # Existing pending recipients need to be able to accept a replacement
    # invitation. Uniqueness is decided under the admission lock, after the
    # recipient-bound invitation and its current inviter have been verified.
    changeset = User.email_changeset(%User{}, attrs, validate_unique: false)

    if changeset.valid? and AuthAttempts.allow?(:invitation, email) do
      Repo.transact(fn ->
        Access.lock!()

        register_locked(email, token, changeset)
      end)
    else
      if changeset.valid?, do: {:error, :invitation_required}, else: {:error, changeset}
    end
  end

  defp local_invitations_open do
    if is_nil(IdentityPolicy.recovery_owner_id()), do: :ok, else: {:error, :invitation_required}
  end

  defp register_locked(email, token, changeset) do
    with :ok <- local_invitations_open(),
         %Invitation{} = invitation <- find_invitation(token),
         true <- String.downcase(email) == String.downcase(invitation.email),
         :ok <- inviter_authority(invitation) do
      bind_pending_recipient(email, invitation, changeset)
    else
      _ -> {:error, :invitation_required}
    end
  end

  defp bind_pending_recipient(email, invitation, changeset) do
    case Repo.get_by(User, email: email) do
      nil ->
        changeset
        |> Ecto.Changeset.unique_constraint(:email)
        |> Ecto.Changeset.put_change(:invitation_id, invitation.id)
        |> Repo.insert()

      %User{status: "pending", invitation_id: id} = user when id == invitation.id ->
        {:ok, user}

      %User{status: "pending"} = user ->
        # Every admission still requires a newly delivered email link. A link
        # issued for the withdrawn invitation must not admit the replacement's
        # authority, including a migrated recipient with no invitation binding.
        Repo.delete_all(from t in UserToken, where: t.user_id == ^user.id)

        Repo.update(
          Ecto.Changeset.change(user,
            invitation_id: invitation.id,
            access_version: user.access_version + 1
          )
        )

      %User{} ->
        {:error, :invitation_required}
    end
  end

  @doc "Returns the proposed access only to the confirmed recipient of the live invitation."
  @spec preview_invitation(scope :: Ixway.Accounts.Scope.t(), token :: String.t()) ::
          {:ok, map()} | {:error, atom()}
  def preview_invitation(scope, token) do
    Repo.transact(fn ->
      Access.lock!()

      with {:ok, {_user, invitation}} <- recipient_invitation(scope, token),
           do: {:ok, review(invitation)}
    end)
  end

  @doc "Accepts only for a verified account; the invitation is consumed with its access grant."
  @spec accept_invitation(scope :: Ixway.Accounts.Scope.t(), token :: String.t()) ::
          {:ok, User.t()} | {:error, atom() | Ecto.Changeset.t()}
  def accept_invitation(scope, token) do
    Access.change(scope, fn ->
      with {:ok, {user, invitation}} <- recipient_invitation(scope, token),
           do: activate(user, invitation)
    end)
  end

  @doc "Closes an invitation at the recipient's request without granting access."
  @spec decline_invitation(scope :: Ixway.Accounts.Scope.t(), token :: String.t()) ::
          {:ok, :declined} | {:error, atom() | Ecto.Changeset.t()}
  def decline_invitation(scope, token) do
    Access.change(scope, fn ->
      with {:ok, {user, invitation}} <- recipient_invitation(scope, token),
           do: decline(user, invitation)
    end)
  end

  defp recipient_invitation(scope, token) do
    with :ok <- Ixway.ManagedPolicy.local_admission(),
         :ok <- local_invitations_open(),
         %{user: %User{confirmed_at: %DateTime{}} = user} <- Access.current(scope),
         %Invitation{} = invitation <- find_invitation(token),
         true <- String.downcase(user.email) == String.downcase(invitation.email),
         :ok <- inviter_authority(invitation) do
      {:ok, {user, invitation}}
    else
      {:error, :externally_managed} = error -> error
      _ -> {:error, :invalid_invitation}
    end
  end

  @doc false
  @spec review(invitation :: Invitation.t()) :: map()
  def review(invitation) do
    project =
      if invitation.project_id, do: Repo.get!(Ixway.Execution.Project, invitation.project_id).name

    %{
      project: project,
      role: invitation.role,
      expires_at: invitation.expires_at,
      grant_expires_at: invitation.grants["expires_at"],
      disclosures: Enum.filter(@disclosures, &(invitation.grants[to_string(&1)] == true))
    }
  end

  @doc "Attempts provider delivery for a current invitation while the sender still holds its one-time link."
  @spec deliver_invitation(
          scope :: Ixway.Accounts.Scope.t(),
          token :: String.t(),
          url_fun :: (String.t() -> String.t())
        ) :: :accepted | :manual | :failed | :unavailable
  def deliver_invitation(scope, token, url_fun) do
    with true <- Ixway.Commands.writable?() and not Repo.in_transaction?(),
         true <- UserNotifier.invitation_delivery?(),
         {:ok, address} <- invitation_address(scope, token),
         true <- AuthAttempts.allow_mail?(scope.actor_id, address) do
      UserNotifier.deliver_invitation(address, url_fun.(token))
    else
      _ -> :unavailable
    end
  end

  defp invitation_address(scope, token) do
    Repo.transact(fn ->
      Access.lock!()

      with :ok <- Ixway.ManagedPolicy.local_admission(),
           :ok <- local_invitations_open(),
           %Invitation{} = invitation <- find_invitation(token),
           :ok <- Access.authorize(scope, :access_manage, invitation.project_id),
           :ok <- inviter_authority(invitation),
           true <- Access.current(scope).actor_id == invitation.inviter_id do
        {:ok, invitation.email}
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  @doc "Reissues the reviewed access with a fresh token; the prior link stops working atomically."
  @spec replace_invitation(scope :: Ixway.Accounts.Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, {Invitation.t(), String.t()}} | {:error, atom() | Ecto.Changeset.t()}
  def replace_invitation(scope, id) do
    Access.change(scope, fn ->
      with {:ok, id} <- Ecto.UUID.cast(id),
           %Invitation{accepted_at: nil, revoked_at: nil} = previous <- Repo.get(Invitation, id),
           attrs =
             Map.merge(previous.grants, %{
               "email" => previous.email,
               "role" => previous.role,
               "project_id" => previous.project_id
             }),
           {:ok, replacement} <- invite_locked(scope, attrs, previous.project_id),
           {:ok, _} <- withdraw(previous),
           {:ok, _} <- Access.audit(scope, :invitation_revoke, id, :allowed) do
        {:ok, replacement}
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_invitation}
      end
    end)
  end

  defp withdraw(invitation), do: Repo.update(Ecto.Changeset.change(invitation, revoked_at: now()))

  defp decline(user, invitation) do
    with {:ok, _} <- withdraw(invitation) do
      Repo.insert!(%AccessAudit{
        actor_type: "human",
        actor_id: user.id,
        action: "invitation_decline",
        resource_id: invitation.id,
        resource_type: "invitation",
        outcome: "allowed",
        access_version: user.access_version
      })

      {:ok, :declined}
    end
  end

  @doc "Revokes an unaccepted invitation under the same lock as its acceptance."
  @spec revoke_invitation(scope :: Ixway.Accounts.Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, Invitation.t()} | {:error, atom() | Ecto.Changeset.t()}
  def revoke_invitation(scope, id) do
    Access.change(scope, fn ->
      with {:ok, id} <- Ecto.UUID.cast(id),
           %Invitation{accepted_at: nil, revoked_at: nil} = invitation <- Repo.get(Invitation, id),
           :ok <- Access.authorize(scope, :access_manage, invitation.project_id),
           {:ok, revoked} <- withdraw(invitation) do
        {:ok, _} = Access.audit(scope, :invitation_revoke, id, :allowed)
        {:ok, revoked}
      else
        _ -> {:error, :invalid_invitation}
      end
    end)
  end

  @doc false
  @spec validate_pending(user :: User.t()) :: {:ok, Invitation.t()} | {:error, atom()}
  def validate_pending(%User{status: "pending", invitation_id: id} = user) when is_binary(id) do
    with :ok <- Ixway.ManagedPolicy.local_admission(),
         :ok <- local_invitations_open(),
         %Invitation{} = invitation <- Repo.get(Invitation, id),
         true <- usable?(invitation),
         true <- String.downcase(user.email) == String.downcase(invitation.email),
         :ok <- inviter_authority(invitation) do
      {:ok, invitation}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_invitation}
    end
  end

  def validate_pending(_), do: {:error, :invitation_required}

  @doc false
  @spec decline_pending(user :: User.t()) ::
          {:ok, :declined} | {:error, atom() | Ecto.Changeset.t()}
  def decline_pending(user) do
    with true <- Ixway.Commands.writable?(),
         {:ok, invitation} <- validate_pending(user),
         {:ok, :declined} <- decline(user, invitation) do
      Repo.delete_all(from t in UserToken, where: t.user_id == ^user.id and t.context == "login")
      {:ok, :declined}
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  @doc false
  @spec activate_pending(user :: User.t()) ::
          {:ok, User.t()} | {:error, atom() | Ecto.Changeset.t()}
  def activate_pending(user) do
    if Ixway.Commands.writable?() do
      with {:ok, invitation} <- validate_pending(user), do: activate(user, invitation)
    else
      {:error, :forbidden}
    end
  end

  @doc """
  Deployment-only bootstrap with explicit people, content and export grants for
  the initial owner. Never called from a public enrollment endpoint. Recovery
  and later owner admission preserve their separately assigned disclosure.
  """
  @spec bootstrap_owner(email :: String.t(), opts :: keyword()) ::
          {:ok, User.t()} | {:error, atom() | Ecto.Changeset.t()}
  def bootstrap_owner(email, _opts \\ []) do
    with :ok <- Ixway.ManagedPolicy.local_admission(), do: bootstrap_local_owner(email)
  end

  defp bootstrap_local_owner(email) do
    Access.change(nil, fn ->
      already =
        Repo.exists?(
          from a in AccessAudit, where: a.action == "owner.bootstrap" and a.outcome == "allowed"
        )

      owners = Repo.exists?(from u in User, where: u.role == "owner" and u.status == "active")

      if already or owners do
        {:error, :bootstrap_closed}
      else
        provision_owner(email, "owner.bootstrap", "initial deployment owner")
      end
    end)
  end

  @doc "Deployment-only recovery requires a recorded reason and increments access revision."
  @spec recover_owner(email :: String.t(), reason :: String.t()) ::
          {:ok, User.t()} | {:error, atom() | Ecto.Changeset.t()}
  def recover_owner(email, reason) when is_binary(reason) do
    with :ok <- Ixway.ManagedPolicy.local_admission(),
         true <- String.length(String.trim(reason)) >= 8 do
      Access.change(nil, fn -> recover_permitted_owner(email, reason) end)
    else
      false -> {:error, :reason_required}
      error -> error
    end
  end

  def recover_owner(_, _), do: {:error, :reason_required}

  defp recover_permitted_owner(email, reason) do
    with :ok <- permitted_recovery_owner(email),
         do: provision_owner(email, "owner.recover", reason)
  end

  defp permitted_recovery_owner(email) do
    case IdentityPolicy.recovery_owner_id() do
      nil ->
        :ok

      id ->
        if Repo.exists?(from u in User, where: u.id == ^id and u.email == ^email),
          do: :ok,
          else: {:error, :protected_recovery_owner}
    end
  end

  @doc "Trusted deployment shell recovery for a lost factor. Existing sessions and assurance proofs are revoked."
  @spec reset_mfa(email :: String.t(), reason :: String.t(), mode :: :operator | :enrolled_member) ::
          {:ok, User.t()} | {:error, atom()}
  def reset_mfa(email, reason, mode \\ :operator)

  def reset_mfa(email, reason, mode)
      when is_binary(email) and is_binary(reason) and mode in [:operator, :enrolled_member] do
    with :ok <- Ixway.ManagedPolicy.local_admission(),
         true <- String.length(String.trim(reason)) >= 8 do
      Access.change(nil, fn -> reset_mfa_locked(email, reason, mode) end)
    else
      false -> {:error, :reason_required}
      error -> error
    end
  end

  def reset_mfa(_, _, _), do: {:error, :reason_required}

  defp reset_mfa_locked(email, reason, mode) do
    case Repo.get_by(User, email: email) do
      %User{status: "active", identity_source: "local"} = user ->
        case {IdentityPolicy.recovery_owner_id(), mode} do
          {id, _} when id == user.id -> {:error, :protected_recovery_owner}
          {id, :enrolled_member} when not is_nil(id) -> {:error, :company_signin_required}
          {_, :enrolled_member} when is_nil(user.totp_secret) -> {:error, :not_enrolled}
          _ -> clear_factor(user, reason)
        end

      _ ->
        {:error, :not_found}
    end
  end

  defp clear_factor(user, reason) do
    Repo.delete_all(from t in UserToken, where: t.user_id == ^user.id)
    MCPTokens.revoke_for_account(user.id)

    updated =
      Repo.update!(
        Ecto.Changeset.change(user,
          totp_secret: nil,
          totp_last_step: nil,
          access_version: user.access_version + 1
        )
      )

    Repo.insert!(%AccessAudit{
      actor_type: "deployment_operator",
      action: "mfa.recover",
      resource_id: user.id,
      outcome: "allowed",
      access_version: updated.access_version,
      metadata: %{"reason" => AuditEvents.reason(reason)}
    })

    {:ok, updated}
  end

  defp provision_owner(email, action, reason) do
    user = Repo.get_by(User, email: email) || %User{}

    changeset =
      if user.id,
        do: Ecto.Changeset.change(user),
        else: User.email_changeset(user, %{email: email})

    changeset =
      changeset
      |> Ecto.Changeset.change(
        role: "owner",
        status: "active",
        access_version: user.access_version + 1
      )
      |> initial_owner_disclosures(action)

    with {:ok, owner} <- Repo.insert_or_update(changeset) do
      # Activation/recovery must not revive a pending email capability or a
      # suspended account's old session and assurance. Require fresh sign-in
      # while preserving its password and enrolled factor.
      Repo.delete_all(from t in UserToken, where: t.user_id == ^owner.id)
      MCPTokens.revoke_for_account(owner.id)

      Repo.insert!(%AccessAudit{
        actor_type: "deployment_operator",
        action: action,
        resource_id: owner.id,
        outcome: "allowed",
        access_version: owner.access_version,
        metadata: %{"reason" => AuditEvents.reason(reason)}
      })

      {:ok, owner}
    end
  end

  defp initial_owner_disclosures(changeset, "owner.bootstrap"),
    do: Ecto.Changeset.change(changeset, Map.new(@disclosures, &{&1, true}))

  defp initial_owner_disclosures(changeset, _action), do: changeset

  defp activate(user, invitation) do
    with :ok <- inviter_authority(invitation),
         true <- user.status == "pending" or not is_nil(invitation.project_id) do
      role = if invitation.project_id, do: "member", else: invitation.role

      attrs =
        if user.status == "active",
          do: %{access_version: user.access_version + 1},
          else: %{
            role: role,
            status: "active",
            confirmed_at: user.confirmed_at || now(),
            invitation_id: nil,
            access_version: user.access_version + 1
          }

      attrs =
        if invitation.project_id,
          do: attrs,
          else:
            Map.merge(
              attrs,
              Map.new(@disclosures, &{&1, invitation.grants[to_string(&1)] == true})
            )

      with {:ok, updated} <- Repo.update(Ecto.Changeset.change(user, attrs)),
           :ok <- install_grant(updated, invitation),
           {:ok, _} <- Repo.update(Ecto.Changeset.change(invitation, accepted_at: now())) do
        Repo.insert!(%AccessAudit{
          actor_type: "human",
          actor_id: user.id,
          action: "invitation_accept",
          resource_id: invitation.id,
          outcome: "allowed",
          access_version: updated.access_version
        })

        {:ok, updated}
      end
    else
      false -> {:error, :already_admitted}
      error -> error
    end
  end

  defp install_grant(_user, %Invitation{project_id: nil}), do: :ok

  defp install_grant(user, invitation) do
    existing = Repo.get_by(AccessGrant, user_id: user.id, project_id: invitation.project_id)

    if existing do
      {:error, :grant_exists}
    else
      attrs =
        Map.merge(invitation.grants, %{
          "user_id" => user.id,
          "project_id" => invitation.project_id,
          "role" => invitation.role
        })

      case Repo.insert(AccessGrant.changeset(%AccessGrant{}, attrs)) do
        {:ok, _} -> :ok
        error -> error
      end
    end
  end

  defp inviter_authority(invitation) do
    inviter = Access.scope(%{id: invitation.inviter_id})
    attrs = Map.merge(invitation.grants, %{"role" => invitation.role})

    cond do
      not usable?(invitation) -> {:error, :invalid_invitation}
      not Access.delegation_allowed?(inviter, invitation.project_id) -> {:error, :forbidden}
      true -> Access.delegation(inviter, attrs, invitation.project_id)
    end
  end

  defp find_invitation(token) when is_binary(token) and byte_size(token) == 43 do
    Repo.one(
      from i in Invitation,
        where: i.token_hash == ^hash(token),
        where: is_nil(i.accepted_at) and is_nil(i.revoked_at) and i.expires_at > ^now(),
        lock: "FOR UPDATE"
    )
  end

  defp find_invitation(_), do: nil

  defp usable?(i),
    do:
      is_nil(i.accepted_at) and is_nil(i.revoked_at) and
        DateTime.compare(i.expires_at, now()) == :gt

  defp hash(token), do: :crypto.hash(:sha256, token)
  defp now, do: DateTime.utc_now(:second)
  defp value(attrs, key), do: Map.get(attrs, key, Map.get(attrs, to_string(key)))

  defp bounded_invitation(scope, attrs, project_id) do
    case Access.refresh(scope) do
      %{role: role, project_grants: grants} when role != "owner" ->
        case Enum.find(grants, &(&1.project_id == project_id)) do
          %{expires_at: %DateTime{} = expiry} ->
            Map.put_new(attrs, "expires_at", DateTime.to_iso8601(expiry))

          _ ->
            attrs
        end

      _ ->
        attrs
    end
  end
end
