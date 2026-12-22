defmodule Ixway.Codex.Accounts do
  alias Ixway.Batches.Cipher
  alias Ixway.Codex.{Client, Worker}

  @moduledoc """
  Operator-managed Codex accounts with explicit contributor custody.
  Imports transfer refresh ownership to Ixway;
  no login file is read implicitly. Plaintext exists only at import, in encrypted
  storage, in the background exchange, and in a protected request-path cache.
  A committed claim fences refresh across nodes. An abandoned/ambiguous refresh
  requires reimport rather than replaying a potentially rotated refresh token.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.{Scope, User}
  alias Ixway.Codex.{Account, Contract, Event, ResetCredits}
  alias Ixway.Gateway.{Backend, Keys, ProfileAccess, Registry, SubscriptionPool}
  alias Ixway.Gateway.CodexAccounts, as: Cache
  alias Ixway.Operator.{Connections, Settings}
  @topic "ixway:codex:accounts"
  @model_poll_seconds 15 * 60

  @doc "Returns the PubSub topic for committed account changes."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Lists account summaries in label order, excluding credentials."
  @spec list() :: [map()]
  def list, do: Repo.all(from a in Account, order_by: a.label) |> Enum.map(&public/1)

  @doc "Selects the identity, policy, synchronization and quota fields for account management."
  @spec public(account :: Account.t()) :: map()
  def public(a),
    do:
      Map.take(a, [
        :id,
        :label,
        :contributor_user_id,
        :withdrawn_at,
        :provider_account_id,
        :state,
        :revision,
        :policy,
        :quota,
        :checked_at,
        :available_models,
        :models_checked_at,
        :token_expires_at,
        :last_sync_error
      ])

  @doc "The current person's own contributions with a limited allowance and banked reset summary."
  @spec contributions(scope :: Scope.t() | nil) :: [map()]
  def contributions(scope) do
    case Access.current(scope) do
      %Scope{actor_type: :human, actor_id: id} when is_binary(id) ->
        Repo.all(
          from a in Account,
            where: a.contributor_user_id == ^id,
            order_by: [asc: a.label, asc: a.id],
            select: %{
              id: a.id,
              label: a.label,
              state: a.state,
              revision: a.revision,
              withdrawn_at: a.withdrawn_at,
              checked_at: a.checked_at,
              reset_policy: a.reset_policy,
              resets: fragment("?->'banked_resets'", a.quota),
              windows: fragment("?->'windows'", a.quota)
            }
        )
        |> Enum.map(&ResetCredits.contribution(&1, System.system_time(:second)))

      _ ->
        []
    end
  end

  @doc """
  Permanently withdraw one's own contribution using its displayed revision.

  Removing authority needs no operator role or renewed authentication. The
  checked transaction serializes with offboarding; the account revision fences
  refresh. This erases live ciphertext, not provider sessions, backups or
  already-dispatched requests. Operators cannot reconnect a withdrawn account.
  """
  @spec withdraw(scope :: Scope.t() | nil, id :: term(), revision :: term()) ::
          {:ok, map()} | {:error, atom()}
  def withdraw(scope, id, revision) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Commands.run(
          scope,
          &human?/1,
          fn -> withdraw_locked(id, revision, Access.current(scope)) end,
          fn -> {:error, :forbidden} end
        )

      _ ->
        {:error, :not_found}
    end
  end

  defp withdraw_locked(id, revision, current) do
    Repo.transaction(fn ->
      a = locked(id)
      if a.contributor_user_id != current.actor_id, do: Repo.rollback(:not_found)
      if a.revision != revision, do: Repo.rollback(:stale_revision)

      update_locked(a, current.actor_id, "withdrawn", %{
        state: "revoked",
        credentials: nil,
        quota: %{},
        checked_at: nil,
        reset_policy: %{},
        withdrawn_at: DateTime.utc_now()
      })
    end)
    |> finish()
  end

  @doc "Save or revoke consent using the contributor's displayed policy."
  @spec update_reset_policy(Scope.t() | nil, term(), map(), map()) ::
          {:ok, map()} | {:error, atom()}
  def update_reset_policy(scope, id, before, params) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, policy} <- ResetCredits.policy(params) do
      Commands.run(
        scope,
        &human?/1,
        fn -> save_reset_policy(id, Access.current(scope), before, policy) end,
        fn -> {:error, :forbidden} end
      )
    else
      :error -> {:error, :not_found}
      error -> error
    end
  end

  defp save_reset_policy(id, %Scope{actor_id: actor}, before, policy) do
    mutate(id, actor, "banked_reset_policy_changed", fn account ->
      if account.contributor_user_id != actor or not is_nil(account.withdrawn_at),
        do: Repo.rollback(:not_found)

      if account.reset_policy != before, do: Repo.rollback(:stale_revision)
      %{reset_policy: policy}
    end)
  end

  @doc "Pause contributions inside the enclosing access-change transaction. Never auto-resume."
  @spec pause_contributions(user_id :: Ecto.UUID.t()) :: :ok
  def pause_contributions(user_id) do
    Repo.all(
      from a in Account,
        where: a.contributor_user_id == ^user_id and a.state not in ["paused", "revoked"],
        order_by: a.id,
        lock: "FOR UPDATE"
    )
    |> Enum.each(fn a ->
      updated =
        update_locked(a, nil, "contributor_inactive", %{
          state: "paused",
          checked_at: nil,
          reset_policy: %{}
        })

      finish({:ok, updated})
    end)

    :ok
  end

  defp human?(%Scope{actor_type: :human, actor_id: id}), do: is_binary(id)
  defp human?(_), do: false

  # An operator may explicitly record the person contributing the credentials.
  # Human imports default to that operator; legacy/deployment imports stay nil.
  # Reimport/reconnect never change custody, even if an arbitrary field is sent.
  defp contributor!(attrs, actor) do
    default = if actor && Repo.get(User, actor), do: actor

    case Map.get(attrs, "contributor_user_id") || default do
      nil ->
        nil

      id ->
        with {:ok, id} <- Ecto.UUID.cast(id),
             %User{status: "active"} <- Repo.get(User, id),
             %Scope{} <- Access.scope(%{id: id}) do
          id
        else
          _ -> Repo.rollback(:invalid_contributor)
        end
    end
  end

  defp assert_contribution_active!(%Account{withdrawn_at: at}) when not is_nil(at),
    do: Repo.rollback(:contribution_withdrawn)

  defp assert_contribution_active!(%Account{contributor_user_id: nil}), do: :ok

  defp assert_contribution_active!(%Account{contributor_user_id: id}) do
    unless match?(%Scope{}, Access.scope(%{id: id})), do: Repo.rollback(:contributor_inactive)
  end

  @doc "Takes custody of a confirmed Codex import and schedules the account’s first synchronization."
  @spec import(map(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def import(attrs, actor \\ nil) do
    with {:ok, fields, tokens} <- Contract.import(attrs) do
      id = Ecto.UUID.generate()
      changes = Map.merge(fields, %{id: id, credentials: seal(tokens, id), state: "pending"})

      result =
        Repo.transaction(fn ->
          Access.lock!()
          check_import_capacity!()
          changes = Map.put(changes, :contributor_user_id, contributor!(attrs, actor))
          a = %Account{} |> Ecto.Changeset.change(changes) |> Repo.insert!()
          event(a, "imported", actor)
          a
        end)

      finish(result)
    end
  rescue
    Ecto.ConstraintError -> {:error, :account_already_imported}
  end

  @doc "Replaces the stored credentials for an existing account after checking the import identity."
  @spec reimport(String.t(), map(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def reimport(id, attrs, actor \\ nil) do
    with {:ok, fields, tokens} <- Contract.import(attrs) do
      mutate(id, actor, "reimported", &replacement(&1, fields, tokens))
    end
  end

  defp replacement(account, fields, tokens) do
    assert_contribution_active!(account)
    assert_identity!(account.provider_account_id, fields.provider_account_id)

    if refresh_quarantined?(account),
      do: assert_fresh_login!(account, tokens, fields.token_expires_at, database_now())

    Map.merge(fields, %{
      credentials: seal(tokens, account.id),
      state: if(account.state == "paused", do: "paused", else: "pending"),
      quota: %{},
      checked_at: nil,
      models_checked_at: nil
    })
  end

  @doc """
  Replace only an existing account's login, preserving its identity and policy.

  Requires explicit refresh ownership and the `expected_revision` shown to the
  operator. A live refresh claim refuses the change; an expired claim can be
  replaced with a fresh login. A reconnect never replays the stored refresh
  token, changes allowed models or keys, or changes routing. Paused accounts
  remain paused. Every other account must pass background verification before
  becoming available again.

  Token claims identify the replacement; they do not prove provider entitlement.
  """
  @spec reconnect(String.t(), map(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def reconnect(id, attrs, actor \\ nil)

  def reconnect(id, attrs, actor) when is_map(attrs) do
    mutate(id, actor, "reconnected", fn a ->
      assert_contribution_active!(a)
      now = database_now()
      assert_reconnect_revision!(a, attrs["expected_revision"])

      if is_integer(a.claim_until) and a.claim_until > now,
        do: Repo.rollback(:busy)

      replacement = %{
        "credentials" => attrs["credentials"],
        "ownership_confirmed" => attrs["ownership_confirmed"],
        "label" => a.label,
        "policy" => a.policy
      }

      case Contract.import(replacement) do
        {:ok, fields, tokens} ->
          assert_identity!(a.provider_account_id, fields.provider_account_id)
          assert_fresh_login!(a, tokens, fields.token_expires_at, now)

          %{
            credentials: seal(tokens, id),
            token_expires_at: fields.token_expires_at,
            state: if(a.state == "paused", do: "paused", else: "pending"),
            quota: %{},
            checked_at: nil,
            models_checked_at: nil
          }

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  def reconnect(_, _, _), do: {:error, :invalid_codex_import}

  @doc "Pauses, resumes or revokes an account subject to its current state and refresh ownership."
  @spec transition(String.t(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def transition(id, action, actor \\ nil)

  def transition(id, action, actor) when action in ["pause", "resume", "revoke"],
    do: mutate(id, actor, action, &transition_changes(&1, action))

  def transition(_, _, _), do: {:error, :invalid_action}

  defp transition_changes(%{state: state}, "pause")
       when state not in ["revoked", "reauth_required"],
       do: %{state: "paused"}

  defp transition_changes(account, "resume") do
    assert_contribution_active!(account)

    if account.state != "paused" or refresh_quarantined?(account),
      do: Repo.rollback(:reimport_required)

    %{state: "pending", checked_at: nil}
  end

  defp transition_changes(_, "revoke"),
    do: %{state: "revoked", credentials: nil, quota: %{}, checked_at: nil}

  defp transition_changes(_, _), do: Repo.rollback(:reimport_required)

  @doc """
  Save policy and synchronize models on an already attached backend atomically.
  Re-saving also repairs a backend left stale by an older policy save. Neither
  backend attachment nor quality declarations are inferred from account policy.
  """
  @spec update_policy(String.t(), map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def update_policy(id, policy, actor \\ nil) do
    with {:ok, normalized} <- Contract.policy(policy) do
      result =
        Repo.transaction(fn ->
          Access.lock!()
          a = locked(id)

          normalized = preserve_usage_pool(normalized, policy, a.policy)

          normalized = current_models(normalized, a)

          a =
            update_locked(a, actor, "policy_changed", %{
              policy: normalized,
              checked_at: nil,
              state: policy_state(a.state)
            })

          {a, persist_backend_models!(id, normalized["models"], actor)}
        end)

      finish_policy(result)
    end
  end

  defp current_models(%{"model_selection" => "all"} = policy, account),
    do: Map.put(policy, "models", account.available_models)

  defp current_models(policy, _account), do: policy

  defp sync_model_changes(current, updated) do
    if updated.policy != current.policy,
      do:
        event(updated, "models_discovered", nil, %{
          "model_count" => length(updated.policy["models"])
        })

    if updated.policy["models"] != current.policy["models"],
      do: persist_backend_models!(updated.id, updated.policy["models"], nil)
  end

  defp preserve_usage_pool(normalized, submitted, current) do
    if Map.has_key?(submitted, "pool_id"),
      do: normalized,
      else: Map.put(normalized, "pool_id", Map.get(current, "pool_id", "default"))
  end

  defp persist_backend_models!(id, models, actor) do
    case Connections.persist_codex_models(id, models, actor) do
      {:ok, setting} -> setting
      {:error, reason} -> Repo.rollback({:backend_sync_failed, reason})
    end
  end

  defp finish_policy({:ok, {a, setting}}) do
    result = finish({:ok, a})
    if setting, do: Settings.publish(setting)
    result
  end

  defp finish_policy(error), do: error

  defp mutate(id, actor, action, changes) do
    Repo.transaction(fn ->
      Access.lock!()
      a = locked(id)

      update_locked(a, actor, action, changes.(a))
    end)
    |> finish()
  end

  defp update_locked(a, actor, action, changes) do
    changes = preserve_refresh_fence(a, changes)

    a =
      a
      |> Ecto.Changeset.change(
        Map.merge(changes, %{
          revision: a.revision + 1,
          claim: nil,
          claim_until: nil,
          claim_stage: nil,
          last_sync_error: Map.get(changes, :last_sync_error, %{})
        })
      )
      |> Repo.update!()

    event(a, action, actor, Map.get(changes, :last_sync_error, %{}))
    a
  end

  # Invalidating a claim fences its late reply. If it may already have sent a
  # rotating credential, only a replacement login can make this account usable.
  defp preserve_refresh_fence(_account, %{credentials: _} = changes), do: changes

  defp preserve_refresh_fence(account, changes) do
    if refresh_quarantined?(account) do
      state =
        if Map.get(changes, :state, account.state) == "paused",
          do: "paused",
          else: "reauth_required"

      error =
        cond do
          changes[:last_sync_error] ->
            changes.last_sync_error

          account.last_sync_error["recovery"] in ~w(ambiguous reauth_required) ->
            account.last_sync_error

          true ->
            abandoned_refresh()
        end

      Map.merge(changes, %{state: state, checked_at: nil, last_sync_error: error})
    else
      changes
    end
  end

  defp refresh_quarantined?(account) do
    (not is_nil(account.claim) and account.claim_stage != "checking") or
      account.state == "reauth_required" or
      account.last_sync_error["recovery"] in ~w(ambiguous reauth_required)
  end

  defp abandoned_refresh do
    %{
      "operation" => "refresh",
      "code" => "abandoned_refresh",
      "recovery" => "ambiguous",
      "failed_at" => database_now()
    }
  end

  @doc "Persist a coalesced upstream failure off-path, without stealing a refresh claim."
  @spec report_failure(
          id :: String.t(),
          revision :: integer(),
          status :: 401 | 403 | 429 | 500 | 502 | 503 | 504
        ) :: {:ok, map()} | {:error, atom()}
  def report_failure(id, revision, status) when status in [401, 403, 429, 500, 502, 503, 504] do
    Repo.transaction(fn ->
      a = locked(id)

      if a.revision != revision or a.state in ["paused", "revoked", "reauth_required"] or
           a.quota["failure_status"] == status,
         do: Repo.rollback(:superseded)

      quota =
        Map.merge(a.quota, %{"failure_status" => status, "failure_id" => Ecto.UUID.generate()})

      updated =
        a
        |> Ecto.Changeset.change(state: "pending", checked_at: nil, quota: quota)
        |> Repo.update!()

      event(updated, "upstream_unavailable", nil)
      updated
    end)
    |> finish()
  end

  @doc """
  Redeem on recent, authorized demand. The account row is unique per provider
  identity. Commit the attempt before sending anything and retain its fence
  for the full weekly window, including after crashes and ambiguous replies.
  A bounded provider call holds only the account row lock so a consent change
  and the irreversible dispatch have a defined order.
  """
  @spec redeem_reset(String.t(), map(), module()) :: :ok
  def redeem_reset(id, demand, client \\ Client) do
    now = database_now()

    with %Account{} = account <- Repo.get(Account, id),
         true <- eligible_demand?(account, demand, now),
         true <- reset_route_authorized?(account, demand),
         {:ok, tokens} <- open(account),
         {:ok, %{"account_id" => provider} = body} <-
           client.usage(tokens, account.provider_account_id),
         true <- provider == account.provider_account_id,
         {:ok, quota} <- Contract.account_quota(body, now, provider),
         true <-
           ResetCredits.due_at(quota, account.reset_policy, now) == demand["weekly_reset_at"],
         {:ok, details} <- client.reset_credits(tokens, provider),
         true <- details["account_id"] in [nil, provider],
         {:ok, attempt} <- arm_reset(id, demand, quota, details),
         {:ok, outcome} <- consume_reset(id, demand, attempt, quota, details, tokens, client),
         true <- outcome in ["reset", "already_redeemed"] do
      sync(id, client)
    end

    :ok
  end

  defp eligible_demand?(account, demand, now) do
    reset_candidate?(account, demand, now) and
      (account.reset_attempt["weekly_reset_at"] != demand["weekly_reset_at"] or
         account.reset_attempt["outcome"] == "superseded")
  end

  defp reset_candidate?(account, demand, now) do
    current_reset_account?(account, demand["revision"], now) and
      demand["observed_at"] in (now - 45)..now and
      is_integer(demand["weekly_reset_at"]) and
      ResetCredits.due_at(account.quota, account.reset_policy, now) == demand["weekly_reset_at"]
  end

  defp current_reset_account?(account, revision, now) do
    account.state == "active" and is_binary(account.contributor_user_id) and
      is_nil(account.withdrawn_at) and is_nil(account.claim) and account.revision == revision and
      is_integer(account.checked_at) and account.checked_at + 120 > now and
      account.token_expires_at > now + 30
  end

  defp reset_route_authorized?(account, demand) do
    %{"key_id" => key_id, "model" => model, "backend" => backend_id, "intent" => intent} = demand
    target = %{backend: backend_id, model: model}

    with true <- key_id in account.policy["key_ids"] and model in account.policy["models"],
         %{"key_version" => version} <- demand,
         {[{%{credential_version: ^version, status: "active"} = key, true}], _} <-
           Keys.load_projection([key_id], lock: false),
         true <- not key.observe_only,
         true <-
           is_nil(key.allowed_models) or MapSet.member?(key.allowed_models, {backend_id, model}),
         {:ok, backend} <- Registry.backend(backend_id),
         true <- backend.codex_account_id == account.id and Backend.serves?(backend, model),
         :ok <- reset_profile_authorized(intent, target, key),
         :ok <- ProfileAccess.authorize_target(target, key) do
      SubscriptionPool.authorize(backend, key_id) == :ok
    else
      _ -> false
    end
  end

  defp reset_profile_authorized(nil, _target, key), do: ProfileAccess.authorize(key, %{})

  defp reset_profile_authorized(name, target, key) do
    with {:ok, intent} <- Registry.intent(name),
         true <- target in intent.targets,
         :ok <- ProfileAccess.authorize(key, %{intent: intent}) do
      SubscriptionPool.authorize_model(name, target)
    end
  end

  defp arm_reset(id, demand, quota, details) do
    Repo.transaction(fn ->
      Access.lock!()
      account = locked(id)
      now = database_now()

      with true <- eligible_demand?(account, demand, now),
           %Scope{} <- Access.scope(%{id: account.contributor_user_id}),
           true <- reset_route_authorized?(account, demand),
           credit when is_binary(credit) <- selected_reset(account, demand, quota, details, now) do
        attempt = %{
          "request_id" => Ecto.UUID.generate(),
          "outcome" => "unconfirmed",
          "weekly_reset_at" => demand["weekly_reset_at"]
        }

        account |> Ecto.Changeset.change(reset_attempt: attempt) |> Repo.update!()
        event(account, "banked_reset_started", nil, reset_reason(demand))
        {attempt, credit}
      else
        _ -> Repo.rollback(:reset_ineligible)
      end
    end)
  end

  defp selected_reset(account, demand, quota, details, now) do
    if ResetCredits.due_at(quota, account.reset_policy, now) == demand["weekly_reset_at"],
      do: ResetCredits.select(details, account.reset_policy["reserve"], now)
  end

  defp consume_reset(id, demand, {attempt, credit}, quota, details, tokens, client) do
    Repo.transaction(fn ->
      account = locked(id)
      now = database_now()
      if account.reset_attempt != attempt, do: Repo.rollback(:superseded)

      outcome =
        if reset_candidate?(account, demand, now) and
             reset_route_authorized?(account, demand) and
             selected_reset(account, demand, quota, details, now) == credit do
          client.consume_reset(tokens, account.provider_account_id, credit, attempt["request_id"])
          |> reset_outcome()
        else
          "superseded"
        end

      account
      |> Ecto.Changeset.change(reset_attempt: Map.put(attempt, "outcome", outcome))
      |> Repo.update!()

      event(
        account,
        "banked_reset_finished",
        nil,
        Map.put(reset_reason(demand), "outcome", outcome)
      )

      outcome
    end)
  end

  defp reset_outcome({:ok, %{"code" => "reset", "windows_reset" => count}}) when count in 1..2,
    do: "reset"

  defp reset_outcome({:ok, %{"code" => code}})
       when code in ~w(nothing_to_reset no_credit already_redeemed),
       do: code

  defp reset_outcome(_), do: "unconfirmed"

  defp reset_reason(demand),
    do: %{
      "reason" => "weekly_allowance_exhausted",
      "weekly_reset_at" => demand["weekly_reset_at"]
    }

  @doc "One bounded background synchronization; never called by inference."
  @spec sync(String.t(), module()) :: term()
  def sync(id, client \\ Client) do
    now = database_now()
    claim = Ecto.UUID.generate()

    acquired = Repo.transaction(fn -> claim_account(locked(id), claim, now) end)

    case acquired do
      {:ok, a} -> synchronize(a, claim, client, now)
      {:error, :abandoned_claim} -> transition_abandoned(id)
      error -> error
    end
  end

  defp claim_account(a, claim, now) do
    cond do
      a.state in ["paused", "revoked", "reauth_required"] ->
        Repo.rollback(:inactive)

      is_integer(a.claim_until) and a.claim_until > now ->
        Repo.rollback(:busy)

      not is_nil(a.claim) and a.claim_stage != "checking" ->
        Repo.rollback(:abandoned_claim)

      true ->
        a
        |> Ecto.Changeset.change(claim: claim, claim_until: now + 60, claim_stage: "checking")
        |> Repo.update!()
    end
  end

  defp maybe_fetch_resets(quota, body, client, tokens, account) do
    with %{contributor_user_id: id, provider_account_id: provider_id} when is_binary(id) <-
           account,
         %{"account_id" => ^provider_id, "rate_limit_reset_credits" => raw} <- body,
         %{} = summary <- ResetCredits.summary(raw) do
      Map.put(quota, "banked_resets", fetch_reset_details(summary, client, tokens, account))
    else
      _ -> quota
    end
  end

  defp fetch_reset_details(%{"available_count" => 0} = summary, _client, _tokens, _account),
    do: summary

  defp fetch_reset_details(summary, client, tokens, account) do
    # The optional read cannot consume the remaining time in a quota sync claim.
    with true <- function_exported?(client, :reset_credits, 2),
         true <- account.claim_until > database_now() + 6,
         {:ok, details} <- client.reset_credits(tokens, account.provider_account_id) do
      ResetCredits.with_details(summary, details)
    else
      _ -> summary
    end
  end

  defp synchronize(a, claim, client, now) do
    result =
      with {:ok, tokens} <- checked("credentials", fn -> open(a) end),
           {:ok, tokens, expires} <- refresh(a, tokens, client, now),
           {:ok, body} <- checked("usage", fn -> client.usage(tokens, a.provider_account_id) end),
           {:ok, quota} <-
             checked("usage", fn -> Contract.account_quota(body, now, a.provider_account_id) end) do
        models = maybe_fetch_models(client, tokens, a, now)
        quota = maybe_fetch_resets(quota, body, client, tokens, a)

        {:ok, tokens, expires, quota, models}
      end

    Repo.transaction(fn ->
      Access.lock!()
      current = locked(a.id)

      if current.claim != claim or current.revision != a.revision or
           current.claim_until <= database_now(),
         do: Repo.rollback(:superseded)

      changes =
        case result do
          {:ok, tokens, expires, quota, models} ->
            %{
              credentials: seal(tokens, a.id),
              token_expires_at: expires,
              quota: quota,
              checked_at: now,
              state: "active",
              last_sync_error: %{}
            }
            |> maybe_store_models(models, now)
            |> follow_models(current, models)

          {:error, failure} ->
            sync_failure(current, failure, now)
        end

      changes = preserve_concurrent_failure(changes, current, a)

      updated =
        current
        |> Ecto.Changeset.change(
          Map.merge(
            changes,
            %{claim: nil, claim_until: nil, claim_stage: nil, revision: current.revision + 1}
          )
        )
        |> Repo.update!()

      if updated.state != current.state or
           Map.drop(updated.last_sync_error, ["failed_at"]) !=
             Map.drop(current.last_sync_error, ["failed_at"]),
         do: event(updated, updated.state, nil, updated.last_sync_error)

      setting = sync_model_changes(current, updated)

      {updated, setting}
    end)
    |> finish_policy()
  end

  defp checked(operation, call) do
    case call.() do
      {:error, error} -> {:error, normalize_failure(error, operation)}
      result -> result
    end
  end

  defp normalize_failure(%{} = failure, operation),
    do: failure |> Map.take(~w(operation code status recovery)) |> Map.put("operation", operation)

  defp normalize_failure(error, operation) do
    code =
      if error in ~w(upstream_unavailable invalid_response response_too_large invalid_quota reauth_required)a,
        do: Atom.to_string(error),
        else: "unreadable_credentials"

    recovery =
      cond do
        operation == "refresh" -> "ambiguous"
        operation == "credentials" -> "reauth_required"
        true -> "retryable"
      end

    %{"operation" => operation, "code" => code, "recovery" => recovery}
  end

  defp sync_failure(current, failure, now) do
    terminal? = failure["recovery"] in ~w(reauth_required ambiguous)

    quota =
      Map.merge(current.quota, %{
        "sync_error" => failure["code"],
        "sync_failed_at" => now
      })

    quota =
      if failure["operation"] == "usage" and failure["status"] in [401, 403] and
           failure["recovery"] != "configuration",
         do: Map.put(quota, "failure_status", failure["status"]),
         else: quota

    %{
      state: if(terminal?, do: "reauth_required", else: "pending"),
      checked_at: nil,
      quota: quota,
      last_sync_error: Map.put(failure, "failed_at", now)
    }
  end

  @typedoc """
  Why an account that is not active last failed, for display:

    * `{:provider_status, status}` — a request on the account came back
      with this HTTP status (`report_failure/3`);
    * `{:check_failed, reason, at}` — the background quota check failed,
      with a reason string and the Unix second it ran.
  """
  @type last_failure ::
          {:provider_status, pos_integer()} | {:check_failed, String.t(), integer() | nil}

  @doc """
  The most recent recorded failure of an account that is not active, or
  `nil`. Reads only the stored quota map `list/0` already returns.

  A provider status wins over a failed check: it is the more specific of the
  two, and a check that fails after a 401 is usually failing because of it.
  """
  @spec last_failure(map()) :: last_failure() | nil
  def last_failure(%{state: "active"}), do: nil

  def last_failure(%{quota: %{"failure_status" => status}}) when is_integer(status),
    do: {:provider_status, status}

  def last_failure(%{quota: %{"sync_error" => reason} = quota}) when is_binary(reason),
    do: {:check_failed, reason, quota["sync_failed_at"]}

  def last_failure(_account), do: nil

  defp refresh(a, tokens, client, now) do
    if refresh_needed?(a, now),
      do: exchange_refresh(a, tokens, client, now),
      else: {:ok, tokens, a.token_expires_at}
  end

  defp exchange_refresh(a, tokens, client, now) do
    # Only a claim durably marked here may have consumed a rotating token.
    # Quota/model checks and a saved replacement are recoverable after a crash.
    with :ok <- begin_refresh(a),
         {:ok, reply} <- checked("refresh", fn -> client.refresh(tokens) end),
         access when is_binary(access) <- reply["access_token"],
         refresh when is_binary(refresh) <- reply["refresh_token"],
         {:ok, claims} <- Contract.claims(access),
         true <-
           get_in(claims, ["https://api.openai.com/auth", "chatgpt_account_id"]) ==
             a.provider_account_id,
         expires when is_integer(expires) and expires > now + 30 <- claims["exp"] do
      updated = %{"access_token" => access, "refresh_token" => refresh}
      # Persist rotated credentials BEFORE the independent usage fetch.
      {count, _} =
        Repo.update_all(
          from(row in Account,
            where: row.id == ^a.id and row.claim == ^a.claim and row.revision == ^a.revision
          ),
          set: [
            credentials: seal(updated, a.id),
            token_expires_at: expires,
            claim_stage: "checking"
          ]
        )

      refreshed_result(count, updated, expires)
    else
      {:error, failure} -> {:error, failure}
      _ -> {:error, normalize_failure(:invalid_response, "refresh")}
    end
  end

  defp begin_refresh(a) do
    now = database_now()

    {count, _} =
      Repo.update_all(
        from(row in Account,
          where:
            row.id == ^a.id and row.claim == ^a.claim and row.revision == ^a.revision and
              row.claim_until > ^now
        ),
        set: [claim_stage: "refreshing"]
      )

    if count == 1,
      do: :ok,
      else:
        {:error, %{"operation" => "refresh", "code" => "superseded", "recovery" => "retryable"}}
  end

  defp maybe_store_models(changes, {:ok, models}, now) when is_list(models),
    do: Map.merge(changes, %{available_models: models, models_checked_at: now})

  defp maybe_store_models(changes, _error, _now), do: changes

  defp follow_models(changes, %{policy: %{"model_selection" => "all"} = policy}, {:ok, models}),
    do: Map.put(changes, :policy, Map.put(policy, "models", models))

  defp follow_models(changes, _account, _models), do: changes

  defp maybe_fetch_models(client, tokens, account, now) do
    cond do
      # Refresh one minute sweep before pools' fifteen-minute observation
      # lease expires, so an ordinary successful poll does not flap access.
      is_integer(account.models_checked_at) and
          account.models_checked_at + @model_poll_seconds - 60 > now ->
        :unchanged

      function_exported?(client, :models, 2) ->
        client.models(tokens, account.provider_account_id)

      true ->
        {:error, :model_discovery_unavailable}
    end
  end

  defp transition_abandoned(id) do
    mutate(id, nil, "abandoned_refresh", fn a ->
      if is_nil(a.claim) or (is_integer(a.claim_until) and a.claim_until > database_now()) or
           a.claim_stage == "checking",
         do: Repo.rollback(:superseded)

      %{
        state: "reauth_required",
        checked_at: nil,
        last_sync_error: abandoned_refresh()
      }
    end)
  end

  defp locked(id) do
    if not match?({:ok, _}, Ecto.UUID.cast(id)), do: Repo.rollback(:not_found)

    Repo.one(from a in Account, where: a.id == ^id, lock: "FOR UPDATE") ||
      Repo.rollback(:not_found)
  end

  defp assert_identity!(value, value), do: :ok
  defp assert_identity!(_, _), do: Repo.rollback(:account_identity_changed)

  defp assert_reconnect_revision!(a, value) do
    if reconnect_revision(value) != a.revision, do: Repo.rollback(:stale_revision)
  end

  defp reconnect_revision(value) when is_integer(value) and value > 0, do: value

  defp reconnect_revision(value) when is_binary(value) and byte_size(value) in 1..20 do
    case Integer.parse(value) do
      {revision, ""} when revision > 0 ->
        if Integer.to_string(revision) == value, do: revision

      _ ->
        nil
    end
  end

  defp reconnect_revision(_value), do: nil

  defp assert_fresh_login!(a, tokens, expires, now) do
    if expires <= now + 120, do: Repo.rollback(:fresh_login_required)

    case open(a) do
      {:ok, existing} ->
        if existing["refresh_token"] == tokens["refresh_token"],
          do: Repo.rollback(:fresh_login_required)

      _ ->
        :ok
    end
  end

  defp refreshed_result(1, tokens, expires), do: {:ok, tokens, expires}

  defp refreshed_result(_, _, _),
    do: {:error, normalize_failure(:invalid_response, "refresh")}

  defp policy_state(state) when state in ["paused", "revoked", "reauth_required"], do: state
  defp policy_state(_), do: "pending"

  defp check_import_capacity! do
    Repo.query!("SELECT pg_advisory_xact_lock(93721095)")
    if Repo.aggregate(Account, :count) >= 128, do: Repo.rollback(:account_limit)
  end

  defp refresh_needed?(a, now) do
    a.token_expires_at <= now + 120 or Cache.failure(a.id, a.revision) in [401, 403] or
      a.quota["failure_status"] in [401, 403]
  end

  defp preserve_concurrent_failure(changes, current, original) do
    if current.quota["failure_id"] != original.quota["failure_id"] and
         changes.state != "reauth_required" do
      Map.merge(changes, %{state: "pending", checked_at: nil, quota: current.quota})
    else
      changes
    end
  end

  defp database_now do
    %{rows: [[now]]} = Repo.query!("SELECT floor(extract(epoch from clock_timestamp()))::bigint")
    now
  end

  defp event(a, action, actor, details \\ %{}),
    do:
      Repo.insert!(%Event{
        account_id: a.id,
        revision: a.revision,
        action: action,
        actor_id: actor,
        details: details
      })

  defp finish({:ok, a}) do
    Ixway.Commands.after_commit(fn ->
      publish(a)
      Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:codex_accounts_changed, a.id})
    end)

    if a.state == "pending", do: Oban.insert(Worker.new(%{"account_id" => a.id}))
    {:ok, public(a)}
  end

  defp finish(error), do: error

  @doc false
  @spec refresh_contributions(user_id :: String.t()) :: :ok
  def refresh_contributions(user_id) do
    Repo.all(from a in Account, where: a.contributor_user_id == ^user_id)
    |> Enum.each(&publish/1)

    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:codex_accounts_changed, :all})
    :ok
  end

  # Management commands own their transaction rather than Commands' callback
  # queue. Reconcile committed pauses at that boundary; repeated authority lease
  # renewals do not republish an unchanged account revision.
  @doc false
  @spec refresh_paused_contributions() :: :ok
  def refresh_paused_contributions do
    Repo.all(from a in Account, where: not is_nil(a.contributor_user_id) and a.state == "paused")
    |> Enum.each(fn a ->
      case Cache.get(a.id) do
        %{revision: revision} when revision >= a.revision ->
          :ok

        _ ->
          publish(a)
          Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:codex_accounts_changed, a.id})
      end
    end)

    :ok
  end

  @doc "Rebuilds the protected account cache from persisted accounts."
  @spec warm() :: :ok
  def warm do
    Enum.each(Repo.all(Account), &publish/1)
    :ok
  end

  defp publish(a) do
    token =
      case open(a) do
        {:ok, tokens} -> tokens["access_token"]
        _ -> nil
      end

    Cache.put(
      a.id,
      a
      |> Map.from_struct()
      |> Map.drop([:credentials, :__meta__])
      |> Map.put(:access_token, token)
    )
  end

  defp seal(tokens, id), do: Cipher.seal(tokens, "ixway/codex/account/" <> id)
  defp open(a), do: Cipher.open(a.credentials, "ixway/codex/account/" <> a.id)

  @doc "Secret-free topology fragment. One account is one backend and one capacity domain."
  @spec backend(
          account :: %{
            required(:id) => String.t(),
            required(:policy) => map(),
            optional(atom()) => term()
          }
        ) :: %{String.t() => term()}
  def backend(account) do
    %{
      "id" => "codex-" <> account.id,
      "codex_account_id" => account.id,
      "provider" => "openai_codex",
      "models" => account.policy["models"],
      "auth" => "none"
    }
  end
end
