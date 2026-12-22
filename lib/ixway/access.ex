defmodule Ixway.Access do
  @moduledoc """
  Account authorization for one deployment organization.

  Roles and disclosure grants are loaded from the database on every context
  boundary; the checks of one decision share that load through `pass/1`.
  Reporting principals, client filters and fields on a supplied scope never
  grant authority. Access mutations serialize with the same advisory lock;
  commands can call `lock!/0` before authorizing to coordinate their commit with
  suspension and grant changes.

  An active human cannot deactivate their own account, even when another owner
  remains. Another authorized owner or trusted deployment authority performs
  offboarding. This check uses the reloaded account identity under the same lock
  as the mutation; supplied actor fields and hidden browser controls grant nothing.
  """
  import Ecto.Query
  alias Ixway.Access.{AuditEvents, Units}

  alias Ixway.Accounts.{
    AccessAudit,
    AccessGrant,
    Assurance,
    IdentityPolicy,
    Scope,
    UnitGrant,
    User,
    UserToken
  }

  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Execution.Project
  alias Ixway.MCP.Tokens, as: MCPTokens
  alias Ixway.Repo

  # Authentication policy is fixed in the compiled artifact. A runtime flag
  # cannot turn a production release into a development authorization mode.
  @build_environment Mix.env()

  @roles ~w(owner operator project_admin analyst member finance leader security_admin)
  @statuses ~w(pending active suspended closed)
  @disclosures ~w(people_read content_read export_aggregate export_content)a
  # ADR-0214: `operator_manage` stays the union held by owners and operators;
  # each Configure area admits on its own action. All are sensitive.
  # `configure_signin` is the sign-in policy on Access › Security (ADR-0260).
  @configure ~w(configure_gateway configure_pricing configure_organization configure_privacy configure_intelligence configure_signin operate_instance)a
  @sensitive ~w(credential_issue project_configure access_manage secret_manage maintenance_run operator_manage export_content)a ++
               @configure
  # Operator powers. Exactly owner and operator, as before ADR-0214.
  @global ~w(owner operator)
  # Roles that read aggregates across every project. They hold no operator
  # powers; what they may do beyond reading is listed per action below.
  @org_readers ~w(finance leader security_admin)
  # Roles a unit grant can scope (ADR-0215). A unit grant never confers Configure.
  @unit_roles ~w(analyst finance leader)
  @operator_configure ~w(configure_gateway configure_pricing configure_organization configure_intelligence configure_signin operate_instance)a
  @actions ~w(aggregate_read people_read content_read export_aggregate export_content credential_issue project_configure access_manage secret_manage maintenance_run operator_read operator_manage query_read self_read)a ++
             @configure

  @doc "Returns the notification topic for access changes."
  @spec topic() :: String.t()
  def topic, do: "ixway:access"

  @doc "Lists the organization roles recognized by the access policy."
  @spec roles() :: [String.t()]
  def roles, do: @roles

  @doc "Lists the lifecycle states accepted for user accounts."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "Lists the actions evaluated by the access policy, including area-specific configuration rights."
  @spec actions() :: [atom()]
  def actions, do: @actions

  @doc "Lists the sensitive permissions used to open individual configuration areas."
  @spec configure_actions() :: [atom()]
  def configure_actions, do: @configure

  @doc "Roles that read aggregates across every project (finance, leader, security_admin)."
  @spec org_reader_roles() :: [String.t()]
  def org_reader_roles, do: @org_readers

  @doc "Roles a unit grant can scope."
  @spec unit_roles() :: [String.t()]
  def unit_roles, do: @unit_roles

  @doc "Trusted deployment recovery authority, assigned only after verifying the deployment bearer."
  @spec deployment_operator() :: Scope.t()
  def deployment_operator,
    do: %Scope{
      actor_type: :system,
      role: "deployment_operator",
      permissions: MapSet.new(@actions)
    }

  defdelegate invite(scope, attrs), to: Ixway.Accounts.Admission
  defdelegate accept_invitation(scope, token), to: Ixway.Accounts.Admission
  defdelegate bootstrap_owner(email, opts \\ []), to: Ixway.Accounts.Admission
  defdelegate recover_owner(email, reason), to: Ixway.Accounts.Admission

  @doc "Resolves an actor against current account, session and grant state, returning nil when ineligible."
  @spec scope(map() | nil) :: Scope.t() | nil
  def scope(%Scope{actor_type: :service, actor_id: id, access_version: revision}),
    do: Ixway.Automation.current_scope(id, revision)

  def scope(%Scope{actor_type: :system, role: "deployment_operator"}), do: deployment_operator()

  def scope(%{id: id} = supplied) when is_binary(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %User{status: "active"} = user <- Repo.get(User, id),
         true <- Ixway.ManagedAuthority.user?(id),
         supplied_session_id = Map.get(supplied, :auth_session_id),
         session = session(user.id, supplied_session_id),
         true <- current_session?(id, supplied_session_id, session) do
      user = %{
        user
        | authenticated_at: session && session.authenticated_at,
          authenticated_method: session && session.authenticated_method,
          mfa_verified_at: session && session.mfa_verified_at,
          auth_evidence: session && session.identity_evidence,
          auth_session_id: session && session.id
      }

      grants =
        Repo.all(
          from g in AccessGrant,
            join: p in Project,
            on: p.id == g.project_id,
            where: g.user_id == ^id and p.status == "active",
            where: is_nil(g.expires_at) or g.expires_at > ^now()
        )

      units = active_unit_grants(id)

      %Scope{
        user: user,
        actor_id: id,
        role: user.role,
        access_version: user.access_version,
        project_grants: grants,
        unit_grants: units,
        self_content: user.self_content,
        authenticated_at: user.authenticated_at,
        authenticated_method: user.authenticated_method,
        mfa_verified_at: user.mfa_verified_at,
        auth_session_id: user.auth_session_id,
        permissions: MapSet.new(Enum.filter(@actions, &permitted?(user, grants, units, &1, nil)))
      }
    else
      _ -> nil
    end
  end

  def scope(_), do: nil

  defp current_session?(_id, nil, nil), do: true
  defp current_session?(_id, _, nil), do: false

  defp current_session?(id, _supplied, session),
    do: Ixway.ManagedAuthority.session?(id, session.identity_evidence)

  @doc "Rebuilds an existing actor scope from its current authority and original session or service revision."
  @spec refresh(scope :: Scope.t() | nil) :: Scope.t() | nil
  def refresh(%Scope{actor_type: :service, actor_id: id, access_version: revision}),
    do: Ixway.Automation.current_scope(id, revision)

  def refresh(%Scope{actor_type: :system, role: "deployment_operator"}), do: deployment_operator()

  def refresh(%Scope{user: %{id: id}, auth_session_id: session_id}),
    do: pass_scope(%{id: id, auth_session_id: session_id})

  def refresh(_), do: nil

  @pass {__MODULE__, :pass}

  @doc """
  Runs `fun` as one authority pass: every check inside it that reloads the
  same account and session shares the first read.

  ADR-0149 has an event re-resolve authority, and every predicate here
  reloads the account so a supplied scope never grants anything. A page's
  admission asks a dozen of them, each reading the account again, so one
  click on an org page read it some thirty times. A pass reads it once for
  the decision and forgets it when `fun` returns or raises; the next pass,
  like the next event, reads afresh. Passes nest, sharing the outermost
  read.

  Wrap a decision only: never a lock, a write, or a callback that might run
  one. A command's read under `lock!/0` must be its own, and a check after a
  write inside the same pass would see the account as it was before it.
  """
  @spec pass(fun :: (-> result)) :: result when result: term()
  def pass(fun) do
    if Process.get(@pass) do
      fun.()
    else
      Process.put(@pass, %{})

      try do
        fun.()
      after
        Process.delete(@pass)
      end
    end
  end

  @doc """
  Computes `fun` once per `key` within the current authority pass, so values
  derived from the pass's account read (such as a read scope's project
  population) are shared like the read itself. Outside a pass it simply runs
  `fun`. The key must identify every input the derivation depends on.
  """
  @spec pass_shared(key :: term(), fun :: (-> result)) :: result when result: term()
  def pass_shared(key, fun) do
    case Process.get(@pass) do
      nil ->
        fun.()

      %{{:shared, ^key} => value} ->
        value

      _reads ->
        value = fun.()
        Process.put(@pass, Map.put(Process.get(@pass), {:shared, key}, value))
        value
    end
  end

  defp pass_scope(%{id: id, auth_session_id: session_id} = key_scope) do
    key = {id, session_id}

    case Process.get(@pass) do
      nil ->
        scope(key_scope)

      %{^key => fresh} ->
        fresh

      reads ->
        fresh = scope(key_scope)
        Process.put(@pass, Map.put(reads, key, fresh))
        fresh
    end
  end

  @doc "Resolves the scope to use for a new access decision."
  @spec current(scope :: Scope.t() | nil) :: Scope.t() | nil
  def current(scope), do: refresh(scope)

  @doc "Lists active projects whose aggregate usage the caller can read."
  @spec aggregate_projects(scope :: Scope.t() | nil) :: [Ecto.UUID.t()]
  def aggregate_projects(scope), do: projects(scope, :aggregate_read)

  @doc "Returns queryable projects outside the caller’s aggregate reporting scope."
  @spec self_projects(scope :: Scope.t() | nil) :: [Ecto.UUID.t()]
  def self_projects(scope), do: projects(scope, :query_read) -- aggregate_projects(scope)

  @doc "Rechecks current authority and any assurance required for an action in the optional project."
  @spec allowed?(scope :: Scope.t() | nil, action :: atom(), project_id :: Ecto.UUID.t() | nil) ::
          boolean()
  def allowed?(scope, action, project_id \\ nil) do
    case refresh(scope) do
      %Scope{actor_type: :service} = fresh ->
        Ixway.Automation.allowed?(fresh, action, project_id)

      %Scope{actor_type: :system} ->
        action in @actions and valid_project?(project_id, action)

      %Scope{} = fresh ->
        valid_project?(project_id, action) and
          permitted_for?(fresh, action, project_id) and
          (action not in @sensitive or assured?(fresh))

      nil ->
        false
    end
  end

  @doc "Current delegation policy without requiring the inviter to maintain a live MFA session for seven days."
  @spec delegation_allowed?(scope :: Scope.t() | nil, project_id :: Ecto.UUID.t() | nil) ::
          boolean()
  def delegation_allowed?(scope, project_id) do
    case refresh(scope) do
      %Scope{actor_type: :human} = fresh ->
        valid_project?(project_id, :access_manage) and
          permitted_for?(fresh, :access_manage, project_id)

      _ ->
        false
    end
  end

  @doc "Returns a forbidden result when the actor cannot perform the action in this scope."
  @spec authorize(scope :: Scope.t() | nil, action :: atom(), project_id :: Ecto.UUID.t() | nil) ::
          :ok | {:error, :forbidden}
  def authorize(scope, action, project_id \\ nil),
    do: if(allowed?(scope, action, project_id), do: :ok, else: {:error, :forbidden})

  @doc "Lists active project IDs for the requested action in stable order."
  @spec projects(scope :: Scope.t() | nil, action :: atom()) :: [Ecto.UUID.t()]
  def projects(scope, action \\ :aggregate_read) do
    # A population is a set. Canonical ordering keeps physical row movement
    # from appearing as a permission change to retained read scopes.
    case refresh(scope) do
      %Scope{actor_type: :service} = fresh ->
        Ixway.Automation.projects(fresh, action)

      %Scope{actor_type: :system} ->
        Repo.all(from p in Project, where: p.status == "active", select: p.id)

      %Scope{} = fresh ->
        Repo.all(from p in Project, where: p.status == "active", select: p.id)
        |> Enum.filter(&permitted_for?(fresh, action, &1))

      nil ->
        []
    end
    |> Enum.sort()
  end

  @doc """
  Whether the current human account administers access organization-wide
  (owner or security administrator). Reads of the access audit and of
  offboarding impact are gated on this, without demanding fresh assurance:
  they change nothing. Commands still require `:access_manage`, which does.
  """
  @spec org_access_manager?(scope :: Scope.t() | nil) :: boolean()
  def org_access_manager?(scope) do
    case refresh(scope) do
      %Scope{actor_type: :human} = fresh -> permitted_for?(fresh, :access_manage, nil)
      _ -> false
    end
  end

  @doc "Checks the owner role on the refreshed scope."
  @spec owner?(scope :: Scope.t() | nil) :: boolean()
  def owner?(scope) do
    case refresh(scope) do
      %Scope{role: "owner"} -> true
      _ -> false
    end
  end

  @doc "Returns the current access version when the actor has a versioned scope."
  @spec revision(scope :: Scope.t() | nil) :: integer() | nil
  def revision(scope) do
    case refresh(scope) do
      %Scope{access_version: version} -> version
      nil -> nil
    end
  end

  @doc "Assurance predicate for a current scope; authorization gates refresh it first."
  @spec assured?(scope :: Scope.t() | nil) :: boolean()
  def assured?(scope), do: Assurance.assured?(scope, @build_environment)

  @doc "Current development-owner eligibility for optional authenticator enrollment."
  @spec development_owner?(scope :: Scope.t() | nil) :: boolean()
  def development_owner?(scope),
    do: Assurance.development_owner?(refresh(scope), @build_environment)

  @lock_refused {__MODULE__, :lock_refused}
  @authority_lock_key [29_092_026, 1]

  @doc """
  Refuses the authority lock for the rest of this process. A long read-only
  pass (an audit check) holds its transaction for minutes, and a
  transaction-scoped lock taken inside it would be held as long, queueing every
  authority read on the gateway behind it. Taking it there raises instead.
  """
  @spec refuse_lock() :: :ok
  def refuse_lock do
    Process.put(@lock_refused, true)
    :ok
  end

  @doc "Acquires the exclusive authority lock for the current transaction, raising when locks are refused."
  @spec lock!() :: :ok
  def lock! do
    ensure_lock_allowed!()
    Repo.query!("SELECT pg_advisory_xact_lock($1::integer, $2::integer)", @authority_lock_key)
    :ok
  end

  @doc "Holds authority stable within a transaction while permitting other shared holders."
  @spec shared_lock!() :: :ok
  def shared_lock! do
    ensure_lock_allowed!()

    Repo.query!(
      "SELECT pg_advisory_xact_lock_shared($1::integer, $2::integer)",
      @authority_lock_key
    )

    :ok
  end

  @doc "Checks that the current transaction's connection still holds the shared authority lock."
  @spec shared_lock_held?() :: boolean()
  def shared_lock_held? do
    Repo.in_transaction?() and
      match?(
        {:ok, %{rows: [[true]]}},
        Repo.query(
          """
          SELECT EXISTS (
            SELECT 1 FROM pg_locks
            WHERE pid = pg_backend_pid() AND locktype = 'advisory'
              AND classid = $1::integer::oid AND objid = $2::integer::oid AND objsubid = 2
              AND mode = 'ShareLock' AND granted
          )
          """,
          @authority_lock_key
        )
      )
  end

  defp ensure_lock_allowed! do
    if Process.get(@lock_refused),
      do: raise("the authority lock is refused in this process (read-only pass)")
  end

  @doc "Acquires the same transaction lock as `lock!/0`."
  @spec lock() :: :ok
  def lock, do: lock!()

  @doc "Runs a write callback under the authority lock after rechecking writability and permission."
  @spec with_authority(
          scope :: Scope.t() | nil,
          action :: atom(),
          project_id :: Ecto.UUID.t() | nil,
          fun :: (-> {:ok, value} | {:error, reason})
        ) :: {:ok, value} | {:error, reason | :forbidden}
        when value: var, reason: var
  def with_authority(scope, action, project_id, fun) do
    Repo.transact(fn ->
      lock!()

      with true <- Ixway.Commands.writable?(),
           :ok <- authorize(scope, action, project_id),
           do: fun.(),
           else: (
             false -> {:error, :forbidden}
             error -> error
           )
    end)
  end

  @doc "Records an access outcome with a bounded selection of metadata and the actor’s current revision."
  @spec audit(
          scope :: Scope.t() | nil,
          action :: atom() | String.t(),
          resource :: String.Chars.t() | nil,
          outcome :: atom() | String.t(),
          metadata :: map()
        ) :: {:ok, AccessAudit.t()} | {:error, Ecto.Changeset.t()}
  def audit(scope, action, resource, outcome, metadata \\ %{}) do
    fresh = refresh(scope)
    actor = fresh || if(match?(%Scope{}, scope), do: scope)

    Repo.insert(%AccessAudit{
      actor_type: if(actor, do: to_string(actor.actor_type), else: "anonymous"),
      actor_id: actor && actor.actor_id,
      action: AuditEvents.action(action),
      resource_id: resource && to_string(resource),
      outcome: to_string(outcome),
      access_version: actor && actor.access_version,
      event_version: 2,
      occurred_at: DateTime.utc_now(),
      correlation_id:
        AuditEvents.uuid(Map.get(metadata, :correlation_id, Ixway.Commands.correlation_id())),
      resource_type: AuditEvents.resource_type(action),
      metadata: AuditEvents.metadata(metadata)
    })
  end

  @doc """
  Updates admission or organization privileges under the access transaction lock.

  A human cannot deactivate their own current account. Independent owner or
  deployment offboarding remains subject to current authority and last-owner checks.
  """
  @spec update_user(
          scope :: Scope.t() | nil,
          id :: Ecto.UUID.t(),
          attrs :: map(),
          expected_version :: integer()
        ) :: {:ok, User.t()} | {:error, atom() | Ecto.Changeset.t()}
  def update_user(scope, id, attrs, expected_version) do
    result = change(scope, fn -> update_user_locked(scope, id, attrs, expected_version) end)

    case result do
      {:ok, %{status: status}} when status != "active" ->
        Ixway.Commands.after_commit(fn -> CodexAccounts.refresh_contributions(id) end)

      _ ->
        :ok
    end

    result
  end

  @doc false
  @spec update_user_locked(
          scope :: Scope.t() | nil,
          id :: Ecto.UUID.t(),
          attrs :: map(),
          expected_version :: integer()
        ) :: {:ok, User.t()} | {:error, atom() | Ecto.Changeset.t()}
  def update_user_locked(scope, id, attrs, expected_version) do
    with :ok <- authorize(scope, :access_manage),
         %User{} = user <- safe_get(User, id),
         :ok <- Ixway.ManagedPolicy.user_change(user, attrs),
         :ok <- restrict_security_admin(scope, user, attrs),
         :ok <- validate_resulting_authority(user, attrs),
         :ok <- check_external_readmission(user, attrs),
         true <- user.access_version == expected_version,
         :ok <- protect_self_deactivation(scope, user, attrs),
         :ok <- protect_last_owner(user, attrs) do
      persist_user_change(scope, user, attrs)
    else
      nil -> {:error, :not_found}
      false -> {:error, :stale_version}
      error -> error
    end
  end

  # Permanent external-subject revocation survives local account administration.
  defp check_external_readmission(
         %User{identity_source: "external", status: status} = user,
         attrs
       )
       when status != "active" do
    if value(attrs, :status) == "active" and
         Repo.exists?(
           from i in Ixway.Accounts.ExternalIdentity,
             where: i.user_id == ^user.id and i.status == "revoked"
         ),
       do: {:error, :forbidden},
       else: :ok
  end

  defp check_external_readmission(_user, _attrs), do: :ok

  defp persist_user_change(scope, user, attrs) do
    changeset =
      user
      |> Ecto.Changeset.cast(attrs, [:status, :role, :self_content, :unit_scoped] ++ @disclosures,
        empty_values: []
      )
      |> Ecto.Changeset.validate_required([:role, :status])
      |> Ecto.Changeset.validate_inclusion(:status, @statuses)
      |> Ecto.Changeset.validate_inclusion(:role, @roles)
      |> Ecto.Changeset.put_change(:access_version, user.access_version + 1)

    with {:ok, updated} <- Repo.update(changeset) do
      expire_inactive_sessions(updated)
      if updated.status != "active", do: CodexAccounts.pause_contributions(updated.id)
      audit!(scope, :access_update, user.id, updated.access_version)
      {:ok, updated}
    end
  end

  defp expire_inactive_sessions(%User{status: "active"}), do: :ok

  # A suspended or closed account's MCP tokens are revoked too, so a later
  # reactivation does not revive them.
  defp expire_inactive_sessions(user) do
    Repo.delete_all(from t in UserToken, where: t.user_id == ^user.id)
    MCPTokens.revoke_for_account(user.id)
  end

  @doc "Creates or revises a project grant after checking delegation and the expected grant version."
  @spec put_grant(
          scope :: Scope.t() | nil,
          user_id :: Ecto.UUID.t(),
          attrs :: map(),
          expected_version :: integer() | nil
        ) :: {:ok, AccessGrant.t()} | {:error, atom() | Ecto.Changeset.t()}
  def put_grant(scope, user_id, attrs, expected_version \\ nil) do
    project_id = value(attrs, :project_id)

    change(scope, fn -> put_grant_locked(scope, user_id, attrs, expected_version, project_id) end)
  end

  defp put_grant_locked(scope, user_id, attrs, expected_version, project_id) do
    with :ok <- authorize(scope, :access_manage, project_id),
         %User{} = user <- safe_get(User, user_id),
         :ok <- restrict_security_admin_grant(scope, user, attrs) do
      grant = Repo.get_by(AccessGrant, user_id: user.id, project_id: project_id)

      if stale_grant?(grant, expected_version),
        do: {:error, :stale_version},
        else: persist_grant(scope, user, grant, attrs)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp stale_grant?(nil, expected), do: not is_nil(expected)
  defp stale_grant?(grant, expected), do: grant.lock_version != expected

  defp persist_grant(scope, user, grant, attrs) do
    changeset =
      AccessGrant.changeset(
        grant || %AccessGrant{},
        stringify(attrs) |> Map.put("user_id", user.id)
      )

    changeset = advance_grant(changeset, grant)

    # Updates retain omitted fields. Delegation must bound the resulting grant,
    # including disclosures previously issued by an owner and its new lifetime.
    effective =
      changeset
      |> Ecto.Changeset.apply_changes()
      |> Map.take([:role, :project_id, :expires_at] ++ @disclosures)

    with :ok <- finance_grant(user, effective),
         :ok <- delegation(scope, effective, effective.project_id),
         {:ok, saved} <- Repo.insert_or_update(changeset) do
      bump!(user)

      audit!(scope, :grant_put, saved.id, saved.lock_version, %{
        user_id: user.id,
        project_id: saved.project_id
      })

      {:ok, saved}
    end
  end

  # A grant cannot give a finance account the prompt content its role excludes.
  defp finance_grant(%User{role: "finance"}, effective),
    do:
      if(effective.content_read or effective.export_content, do: {:error, :forbidden}, else: :ok)

  defp finance_grant(_, _), do: :ok

  defp advance_grant(changeset, nil), do: changeset

  defp advance_grant(changeset, grant),
    do: Ecto.Changeset.put_change(changeset, :lock_version, grant.lock_version + 1)

  @doc """
  The project grants a scope may manage: every grant on an active project
  where it holds `:access_manage`, oldest first. An owner reads every
  project's; a project administrator reads only their own projects'. A read,
  so it needs no recent sign-in; the writes beside it do.
  """
  @spec project_grants(scope :: Scope.t() | nil) :: [AccessGrant.t()]
  def project_grants(scope) do
    case projects(scope, :access_manage) do
      [] ->
        []

      ids ->
        Repo.all(from g in AccessGrant, where: g.project_id in ^ids, order_by: g.inserted_at)
    end
  end

  @doc "Removes the matching grant revision and advances the affected user’s access version."
  @spec revoke_grant(
          scope :: Scope.t() | nil,
          grant_id :: Ecto.UUID.t(),
          expected_version :: integer()
        ) :: {:ok, AccessGrant.t()} | {:error, atom() | Ecto.Changeset.t()}
  def revoke_grant(scope, grant_id, expected_version) do
    change(scope, fn ->
      with %AccessGrant{} = grant <- safe_get(AccessGrant, grant_id),
           :ok <- authorize(scope, :access_manage, grant.project_id),
           :ok <- restrict_security_admin_grant(scope, Repo.get!(User, grant.user_id), %{}),
           true <- grant.lock_version == expected_version,
           {:ok, _} <- Repo.delete(grant) do
        bump!(Repo.get!(User, grant.user_id))

        audit!(scope, :grant_revoke, grant.id, grant.lock_version, %{
          user_id: grant.user_id,
          project_id: grant.project_id
        })

        {:ok, grant}
      else
        nil -> {:error, :not_found}
        false -> {:error, :stale_version}
        error -> error
      end
    end)
  end

  @doc false
  @spec delegation(scope :: Scope.t() | nil, attrs :: map(), project_id :: Ecto.UUID.t() | nil) ::
          :ok | {:error, atom()}
  def delegation(scope, attrs, project_id) do
    case refresh(scope) do
      %Scope{actor_type: :human, role: "owner"} ->
        finance_disclosure(attrs)

      %Scope{actor_type: :human, role: "security_admin"} = fresh ->
        security_delegation(fresh, attrs, project_id)

      %Scope{actor_type: :human} = fresh ->
        project_delegation(fresh, attrs, project_id)

      _ ->
        {:error, :forbidden}
    end
  end

  # A security administrator may place accounts only in roles whose powers are a
  # subset of its own (not owner, operator or security_admin), and may hand on only the
  # disclosure they hold themselves. Enforced here so every command that
  # delegates (invitation, grant) inherits it.
  defp security_delegation(fresh, attrs, project_id) do
    role = value(attrs, :role) || "member"

    with true <- delegation_allowed?(fresh, project_id),
         true <- delegable_role?(role, project_id),
         :ok <- finance_disclosure(Map.put(attrs, :role, role)),
         false <- delegates_unheld_disclosure?(fresh, attrs, project_id) do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  defp delegable_role?(role, project_id),
    do:
      role in security_delegable_roles() and
        (is_nil(project_id) or role in ~w(project_admin analyst member))

  # Roles a security administrator may assign: those holding no operator
  # powers (the @global roles) and not administering authority themselves.
  # Operator capabilities (gateway configuration, maintenance, global
  # credential issuance) are not a subset of a security administrator's.
  @doc false
  @spec security_delegable_roles() :: [String.t()]
  def security_delegable_roles, do: @roles -- (@global ++ ["security_admin"])

  defp finance_disclosure(attrs) do
    if value(attrs, :role) == "finance" and
         (enabled?(value(attrs, :content_read)) or enabled?(value(attrs, :export_content))),
       do: {:error, :forbidden},
       else: :ok
  end

  defp project_delegation(fresh, attrs, project_id) do
    role = value(attrs, :role) || "member"

    cond do
      not delegation_allowed?(fresh, project_id) ->
        {:error, :forbidden}

      is_nil(project_id) or role not in ~w(project_admin analyst member) ->
        {:error, :forbidden}

      delegates_unheld_disclosure?(fresh, attrs, project_id) ->
        {:error, :forbidden}

      exceeds_expiry?(fresh, attrs, project_id) ->
        {:error, :forbidden}

      true ->
        :ok
    end
  end

  defp delegates_unheld_disclosure?(fresh, attrs, project_id) do
    Enum.any?(
      @disclosures,
      &(enabled?(value(attrs, &1)) and not permitted_for?(fresh, &1, project_id))
    )
  end

  @doc false
  @spec change(scope :: Scope.t() | nil, fun :: (-> {:ok, value} | {:error, reason})) ::
          {:ok, value} | {:error, reason | :forbidden}
        when value: var, reason: var
  def change(scope, fun) do
    result =
      Repo.transact(fn ->
        lock!()
        if Ixway.Commands.writable?(), do: fun.(), else: {:error, :forbidden}
      end)

    case result do
      {:ok, _} ->
        Ixway.Commands.after_commit(fn -> notify_all() end)

      {:error, reason} ->
        metadata = %{
          reason: if(is_atom(reason), do: Atom.to_string(reason), else: "change refused")
        }

        metadata =
          if match?(%Scope{}, scope),
            do: Map.put(metadata, :version, scope.access_version),
            else: metadata

        Ixway.Commands.after_response(fn ->
          audit(scope, :access_change, nil, :denied, metadata)
        end)
    end

    result
  end

  @doc false
  @spec bump!(user :: User.t()) :: User.t()
  def bump!(user) do
    Repo.update!(Ecto.Changeset.change(user, access_version: user.access_version + 1))
  end

  @doc false
  @spec notify_all() :: :ok
  def notify_all do
    Phoenix.PubSub.broadcast(Ixway.PubSub, topic(), {:access_changed, :all, nil})
    :ok
  end

  @doc false
  # Authorization against a loaded scope: the account, its project grants and
  # its unit grants. Nothing else on the scope grants authority.
  @spec permitted_for?(
          scope :: Scope.t() | nil,
          action :: atom(),
          project_id :: Ecto.UUID.t() | nil
        ) :: boolean()
  def permitted_for?(%Scope{user: %User{} = user} = scope, action, project_id),
    do: permitted?(user, scope.project_grants, scope.unit_grants, action, project_id)

  def permitted_for?(_, _, _), do: false

  @doc """
  The role reference for an active account, evaluated within its scope by the
  same rules as a live request. A project role models a matching project grant.
  Disclosure permissions are tested both without and with an explicit grant.
  """
  @spec role_permission(role :: String.t(), action :: atom()) :: :allowed | :grant | :unavailable
  def role_permission(role, action) when role in @roles and action in @actions do
    user = %User{role: role}
    project = "example-project"

    grants =
      if role in ~w(project_admin analyst member),
        do: [%AccessGrant{project_id: project, role: role}],
        else: []

    cond do
      permitted?(user, grants, [], action, project) ->
        :allowed

      action in @disclosures and
          permitted?(
            Map.put(user, action, true),
            Enum.map(grants, &Map.put(&1, action, true)),
            [],
            action,
            project
          ) ->
        :grant

      true ->
        :unavailable
    end
  end

  defp permitted?(user, grants, units, action, project_id) when action in @actions do
    grant = Enum.find(grants, &(&1.project_id == project_id))
    global = user.role in @global
    unit_scoped = unit_scoped?(user)
    org_reader = user.role in @org_readers and not unit_scoped

    context = %{
      user: user,
      grants: grants,
      grant: grant,
      global: global,
      # Reads every project: operators, owners, and org-wide finance, leader
      # and security_admin. A unit-scoped account is never org-wide.
      org_wide: global or org_reader,
      # A unit-scoped reader with at least one live unit grant reads those
      # units, not any project. An empty scope reads nothing.
      unit_reach: unit_scoped and units != [],
      membership: global or org_reader or not is_nil(grant),
      role: effective_role(user, grant),
      project_id: project_id
    }

    permitted_action?(context, action) == true
  end

  defp permitted?(_, _, _, _, _), do: false

  defp unit_scoped?(%User{unit_scoped: true, role: role}), do: role in @unit_roles
  defp unit_scoped?(_), do: false

  defp effective_role(%User{role: role}, _) when role in @global, do: role
  defp effective_role(_, %{role: role}), do: role
  defp effective_role(user, nil), do: user.role

  # Finance never holds prompt content, whatever a bit or a grant says.
  defp permitted_action?(%{user: %{role: "finance"}}, action)
       when action in [:content_read, :export_content],
       do: false

  defp permitted_action?(context, action) when action in [:operator_manage, :maintenance_run],
    do: context.global

  defp permitted_action?(context, action) when action in [:operator_read, :secret_manage],
    do: context.global or context.user.role == "security_admin"

  defp permitted_action?(context, action) when action in @configure,
    do: context.org_wide and configure_role?(context.user.role, action)

  defp permitted_action?(context, :access_manage),
    do:
      context.user.role in ~w(owner security_admin) or
        project_access_manager?(context)

  defp permitted_action?(%{project_id: nil} = context, action)
       when action in [:project_configure, :credential_issue],
       do: context.global or Enum.any?(context.grants, &role_allows?(&1.role, action))

  defp permitted_action?(context, action) when action in [:project_configure, :credential_issue],
    do: context.membership and role_allows?(context.role, action)

  defp permitted_action?(%{project_id: nil} = context, :aggregate_read),
    do:
      context.org_wide or context.unit_reach or
        Enum.any?(context.grants, &(&1.role in ~w(project_admin analyst)))

  defp permitted_action?(context, :aggregate_read),
    do:
      context.org_wide or
        (not is_nil(context.grant) and context.grant.role in ~w(project_admin analyst))

  defp permitted_action?(context, action) when action in [:query_read, :self_read],
    do: is_nil(context.project_id) or context.membership

  defp permitted_action?(%{project_id: nil} = context, action) when action in @disclosures,
    do: user_disclosure?(context.user, action) and (context.org_wide or context.unit_reach)

  defp permitted_action?(context, action) when action in @disclosures,
    do:
      context.membership and
        ((context.org_wide and user_disclosure?(context.user, action)) or
           grant_disclosure?(context.grant, action))

  defp configure_role?("owner", _), do: true
  defp configure_role?("operator", action), do: action in @operator_configure

  defp configure_role?("security_admin", action),
    do: action in [:configure_privacy, :configure_signin]

  defp configure_role?("finance", action), do: action == :configure_pricing
  defp configure_role?(_, _), do: false

  # A user-level disclosure bit means something only for roles that read across
  # projects. Everyone else is disclosed to through a project grant.
  defp user_disclosure?(user, action),
    do: (user.role in @global or user.role in @org_readers) and Map.get(user, action) == true

  defp project_access_manager?(context),
    do:
      not is_nil(context.project_id) and
        match?(%AccessGrant{role: "project_admin"}, context.grant)

  defp grant_disclosure?(nil, _), do: false
  defp grant_disclosure?(grant, action), do: Map.get(grant, action)

  defp role_allows?(role, :credential_issue), do: role in ~w(owner operator project_admin member)
  defp role_allows?(role, :project_configure), do: role in ~w(owner operator project_admin)
  defp valid_project?(nil, _action), do: true

  defp valid_project?(id, action) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         status when is_binary(status) <- project_status(id),
         do: status == "active" or action == :project_configure,
         else: (_ -> false)
  end

  # A project's status is part of the pass's decision, read once like the account.
  defp project_status(id),
    do:
      pass_shared({:project_status, id}, fn ->
        Repo.one(from p in Project, where: p.id == ^id, select: p.status)
      end)

  defp session(user_id, id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Repo.one(
          from t in UserToken.valid_sessions_query(),
            where: t.id == ^id and t.user_id == ^user_id
        )

      _ ->
        nil
    end
  end

  defp session(_, _), do: nil

  defp protect_self_deactivation(scope, user, attrs) do
    changes_status? = Map.has_key?(attrs, :status) or Map.has_key?(attrs, "status")

    if not changes_status? or value(attrs, :status) == "active" do
      :ok
    else
      case refresh(scope) do
        %Scope{actor_type: :human, user: %User{id: id}} when id == user.id ->
          {:error, :self_deactivation}

        _ ->
          :ok
      end
    end
  end

  defp protect_last_owner(%User{role: "owner", status: "active", id: id}, attrs) do
    keeps = value(attrs, :role) in [nil, "owner"] and value(attrs, :status) in [nil, "active"]

    count =
      Repo.aggregate(from(u in User, where: u.role == "owner" and u.status == "active"), :count)

    cond do
      keeps -> :ok
      IdentityPolicy.recovery_owner_id() == id -> {:error, :protected_recovery_owner}
      count > 1 -> :ok
      true -> {:error, :last_owner}
    end
  end

  defp protect_last_owner(_, _), do: :ok

  # A security administrator administers accounts but not authority itself.
  # The rules are enforced in the command, under the access lock, from the
  # reloaded actor; nothing about the browser or a supplied scope is trusted.
  defp restrict_security_admin(scope, target, attrs) do
    case refresh(scope) do
      %Scope{actor_type: :human, role: "security_admin"} = actor ->
        role = value(attrs, :role) || target.role

        cond do
          target.id == actor.actor_id -> {:error, :forbidden}
          target.role in ~w(owner security_admin) -> {:error, :forbidden}
          undelegable_move?(role, target) -> {:error, :forbidden}
          grants_unheld_disclosure?(actor, target, attrs, role) -> {:error, :forbidden}
          true -> :ok
        end

      _ ->
        :ok
    end
  end

  defp undelegable_move?(role, target),
    do: role != target.role and role not in security_delegable_roles()

  # A bit the actor lacks cannot be switched on, nor activated by moving an
  # account to a role where a stored bit starts to count.
  defp grants_unheld_disclosure?(actor, target, attrs, role) do
    Enum.any?(@disclosures, fn bit ->
      resulting = result_value(target, attrs, bit)
      newly = resulting and not Map.get(target, bit)

      resulting and (newly or role != target.role) and not permitted_for?(actor, bit, nil)
    end)
  end

  defp restrict_security_admin_grant(scope, target, _attrs) do
    case refresh(scope) do
      %Scope{actor_type: :human, role: "security_admin", actor_id: id} when id == target.id ->
        {:error, :forbidden}

      %Scope{actor_type: :human, role: "security_admin"} ->
        if target.role in ~w(owner security_admin), do: {:error, :forbidden}, else: :ok

      _ ->
        :ok
    end
  end

  # Invariants of the stored account itself, whoever is the actor.
  defp validate_resulting_authority(target, attrs) do
    role = value(attrs, :role) || target.role

    cond do
      role == "finance" and
          (result_value(target, attrs, :content_read) or
             result_value(target, attrs, :export_content)) ->
        {:error, :forbidden}

      result_value(target, attrs, :unit_scoped) and role not in @unit_roles ->
        {:error, :forbidden}

      true ->
        :ok
    end
  end

  defp result_value(target, attrs, key) do
    if Map.has_key?(attrs, key) or Map.has_key?(attrs, to_string(key)),
      do: enabled?(value(attrs, key)),
      else: Map.get(target, key) == true
  end

  defp active_unit_grants(user_id) do
    Repo.all(
      from g in UnitGrant,
        where: g.user_id == ^user_id,
        where: is_nil(g.expires_at) or g.expires_at > ^now(),
        order_by: [asc: g.org_unit_id]
    )
  end

  @doc """
  What a scope may read, resolved from current authority.

    * `:org` - every project and every unit, including unattributed spend.
    * `{:units, unit_ids}` - a unit-scoped reader's granted units and all of
      their descendants as the tree stands now (ADR-0215). `{:units, []}` is a
      unit-scoped account with no live grant: it reads nothing.
    * `{:projects, project_ids}` - the active projects where the scope holds
      `aggregate_read`, by project grant or automation identity.
    * `:self` - only the caller's own requests.

  A unit-scoped account reads its units even if it also holds project grants;
  the project grants are reachable through `projects/2`.
  """
  @spec read_population(scope :: Scope.t() | nil) ::
          :org | {:units, [Ecto.UUID.t()]} | {:projects, [Ecto.UUID.t()]} | :self
  def read_population(scope) do
    case refresh(scope) do
      %Scope{actor_type: :system} ->
        :org

      %Scope{actor_type: :service} = fresh ->
        case Ixway.Automation.projects(fresh, :aggregate_read) do
          [] -> :self
          ids -> {:projects, Enum.sort(ids)}
        end

      %Scope{actor_type: :human, user: user} = fresh ->
        human_population(fresh, user)

      nil ->
        :self
    end
  end

  defp human_population(fresh, user) do
    if user.role in @global or (user.role in @org_readers and not unit_scoped?(user)),
      do: :org,
      else: scoped_population(fresh, user)
  end

  defp scoped_population(fresh, user) do
    projects = projects(fresh, :aggregate_read)

    cond do
      unit_scoped?(user) and fresh.unit_grants != [] ->
        {:units, Units.expand(Enum.map(fresh.unit_grants, & &1.org_unit_id))}

      unit_scoped?(user) and projects == [] ->
        {:units, []}

      projects == [] ->
        :self

      true ->
        {:projects, projects}
    end
  end

  defdelegate put_unit_grant(scope, user_id, org_unit_id, attrs \\ %{}), to: Ixway.Access.Units
  defdelegate revoke_unit_grant(scope, grant_id), to: Ixway.Access.Units
  defdelegate unit_grants(scope, user_id), to: Ixway.Access.Units, as: :list
  defdelegate audit_log(scope, opts \\ []), to: Ixway.Access.AuditLog, as: :page
  defdelegate offboarding_impact(scope, user_id), to: Ixway.Access.Offboarding, as: :impact

  @doc false
  @spec audit!(
          scope :: Scope.t() | nil,
          action :: atom() | String.t(),
          resource :: String.Chars.t() | nil,
          version :: integer() | nil,
          metadata :: map()
        ) :: AccessAudit.t()
  def audit!(scope, action, resource, version, metadata \\ %{}),
    do:
      audit(scope, action, resource, :allowed, Map.put(metadata, :version, version))
      |> then(fn {:ok, row} -> row end)

  defp now, do: DateTime.utc_now(:second)
  defp value(attrs, key), do: Map.get(attrs, key, Map.get(attrs, to_string(key)))
  defp stringify(attrs), do: Map.new(attrs, fn {key, val} -> {to_string(key), val} end)
  defp enabled?(value), do: Ecto.Type.cast(:boolean, value) == {:ok, true}

  defp safe_get(schema, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(schema, id)
      _ -> nil
    end
  end

  defp exceeds_expiry?(scope, attrs, project_id) do
    case Enum.find(scope.project_grants, &(&1.project_id == project_id)) do
      %{expires_at: %DateTime{} = ceiling} ->
        expiry_exceeds?(value(attrs, :expires_at), ceiling)

      _ ->
        false
    end
  end

  defp expiry_exceeds?(%DateTime{} = expiry, ceiling),
    do: DateTime.compare(expiry, ceiling) == :gt

  defp expiry_exceeds?(expiry, ceiling) when is_binary(expiry) do
    case DateTime.from_iso8601(expiry) do
      {:ok, expiry, _} -> DateTime.compare(expiry, ceiling) == :gt
      _ -> true
    end
  end

  defp expiry_exceeds?(_, _), do: true
end
