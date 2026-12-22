defmodule Ixway.Gateway.ProfileAccess do
  @moduledoc """
  Locally resolved credential, project and personal-pool authority.

  A default is a preference, never authority. Personal pools require the
  authenticated person's personal key even when another key names the pool
  in its allowlist. Targets published only through personal pools retain that
  boundary through direct models and aliases. An explicitly shared profile
  can publish the same target to keys authorized for that shared profile.
  """

  alias Ixway.Gateway.{KeyCache, Registry, RoutingPolicy, SubscriptionPool}
  alias Ixway.Operator.Settings

  # A profile a project built is that project's keys' alone (ADR-0250
  # decision 3), whatever a key's allowlist says: a default or an allowlist
  # naming another project's profile is refused rather than honoured.
  @doc "Checks the resolved profile against the key's current project and allowed intents."
  @spec authorize(map(), map()) :: :ok | {:error, :profile_forbidden}
  def authorize(key, %{intent: %{name: name}} = resolution) when is_binary(name) do
    project_id = Map.get(key, :project_id)

    case Registry.intent_owner(name) do
      owner when owner in [nil, project_id] ->
        with :ok <- personal_pool(key, name), do: allowlisted(key, resolution)

      _another_project ->
        {:error, :profile_forbidden}
    end
  end

  def authorize(key, resolution), do: allowlisted(key, resolution)

  defp personal_pool(key, name) do
    case Registry.intent(name) do
      {:ok, %{subscription_pool: %{"scope" => "user", "scope_id" => owner}}} ->
        if personal_owner?(key, owner), do: :ok, else: {:error, :profile_forbidden}

      _ ->
        :ok
    end
  end

  defp personal_owner?(%{custody_kind: "personal", owner_user_id: owner}, owner), do: true
  defp personal_owner?(_key, _owner), do: false

  @doc "Rechecks personal pool scope using the current finite credential snapshot."
  @spec authorize_pool(profile :: String.t() | map() | nil, key_id :: String.t() | nil) ::
          :ok | {:error, :profile_forbidden}
  def authorize_pool(nil, _key_id), do: :ok

  def authorize_pool(%{name: name, subscription_pool: %{"scope" => "user"}}, key_id),
    do: authorize_pool(name, key_id)

  # Router tools can supply an unsaved ordinary profile. A saved personal
  # profile must still exist; an old struct cannot retain a removed grant.
  def authorize_pool(%{name: name}, key_id) do
    case Registry.intent(name) do
      {:ok, _} -> authorize_pool(name, key_id)
      :error -> :ok
    end
  end

  def authorize_pool(name, key_id) do
    case Registry.intent(name) do
      {:ok, %{subscription_pool: %{"scope" => "user"}} = intent} ->
        case KeyCache.authenticate_id(key_id) do
          {:ok, key} -> authorize(key, %{intent: intent})
          _ -> {:error, :profile_forbidden}
        end

      {:ok, _} ->
        :ok

      :error ->
        {:error, :profile_forbidden}
    end
  end

  @doc "Checks a target's personal-pool boundary for an authenticated credential snapshot."
  @spec authorize_target(target :: map(), key :: map()) :: :ok | {:error, :profile_forbidden}
  def authorize_target(target, key) do
    case Registry.pool_target_policy(target) do
      nil -> :ok
      policy -> target_policy(policy, key, target)
    end
  end

  @doc "Checks the current target policy with finite, locally authenticated key authority."
  @spec authorize_target_id(target :: map(), key_id :: String.t() | nil) ::
          :ok | {:error, :profile_forbidden}
  def authorize_target_id(target, key_id) do
    case Registry.pool_target_policy(target) do
      nil ->
        :ok

      policy ->
        case KeyCache.authenticate_id(key_id) do
          {:ok, key} -> target_policy(policy, key, target)
          _ -> {:error, :profile_forbidden}
        end
    end
  end

  defp target_policy(policy, key, target) do
    owner? =
      Map.get(key, :custody_kind) == "personal" and
        Enum.any?(
          Map.get(policy.owners, Map.get(key, :owner_user_id), []),
          &authorized_profile?(&1, key)
        )

    if owner? or Enum.any?(policy.shared_profiles, &shared_target?(&1, key, target)),
      do: :ok,
      else: {:error, :profile_forbidden}
  end

  defp shared_target?(name, key, target) do
    authorized_profile?(name, key) and SubscriptionPool.authorize_model(name, target) == :ok
  end

  defp authorized_profile?(name, key) do
    case Registry.intent(name) do
      {:ok, intent} -> authorize(key, %{intent: intent}) == :ok
      :error -> false
    end
  end

  defp allowlisted(%{allowed_intents: allowed}, %{intent: %{name: name}}) when is_list(allowed) do
    if name in allowed, do: :ok, else: {:error, :profile_forbidden}
  end

  defp allowlisted(%{allowed_intents: allowed}, _) when is_list(allowed),
    do: {:error, :profile_forbidden}

  defp allowlisted(_, _), do: :ok

  @doc "Limits discovery to profiles available to this key and project."
  @spec catalogue([map()], map()) :: [map()]
  def catalogue(entries, %{allowed_intents: allowed} = key) when is_list(allowed),
    do: entries |> Enum.filter(&(&1["id"] in allowed)) |> own_project(key)

  def catalogue(entries, key), do: own_project(entries, key)

  # Another project's built profiles are not in this key's catalogue.
  defp own_project(entries, key) do
    project_id = Map.get(key, :project_id)
    owners = Registry.intent_owners()

    Enum.filter(entries, fn entry ->
      Map.get(owners, entry["id"]) in [nil, project_id] and
        personal_pool(key, entry["id"]) == :ok
    end)
  end

  @doc "Sanitized, authenticated client policy; no provider credentials or organization identities."
  @spec describe(map(), [map()] | nil) :: map()
  def describe(key, entries \\ nil) do
    allowed = Map.get(key, :allowed_intents)

    %{
      "schema_version" => "1.1",
      "access" => if(is_list(allowed), do: "profiles", else: "proxy"),
      "allowed_profiles" => visible_profiles(allowed, key),
      "default_profile" => default_description(key, entries),
      # The key's own per-minute limits (ADR-0018), so a client can size its
      # concurrency before it starts rather than discover the limit as a
      # steady trickle of 429s under load. `null` is no limit.
      "limits" => %{
        "requests_per_minute" => Map.get(key, :rpm_limit),
        "tokens_per_minute" => Map.get(key, :tpm_limit),
        "window" => "utc_minute"
      },
      "batches" => %{
        "enabled" => Settings.value!("routing.batches_enabled"),
        "scheduling_enabled" => Settings.value!("routing.batch_scheduling"),
        "submit_url" => "/v1/ixway/batches",
        "native_execution" => %{
          "configured" => Settings.value!("routing.native_batches") != %{},
          "key_policy_eligible" => native_policy_eligible?(key),
          "restriction" => "operator_enabled_direct_models_only"
        }
      }
    }
  end

  defp visible_profiles(allowed, key) when is_list(allowed),
    do: Enum.filter(allowed, &(authorize(key, %{intent: %{name: &1}}) == :ok))

  defp visible_profiles(_allowed, _key), do: nil

  @doc """
  Native execution cannot bypass a key, organization, mapping or deployment
  routing policy, or the key's project model list (ADR-0269).
  """
  @spec native_policy_eligible?(map()) :: boolean()
  def native_policy_eligible?(key) do
    config = Registry.config()
    holdout = config[:holdout] || %{}

    is_nil(Map.get(key, :allowed_intents)) and is_nil(Map.get(key, :default_intent)) and
      is_nil(Map.get(key, :allowed_models)) and
      Map.get(key, :intent_mapping_patterns) in [nil, []] and
      RoutingPolicy.lookup(key.id) == :none and
      is_nil(config[:default_policy]) and Map.get(holdout, :fraction, 0) == 0
  end

  defp default_description(key, entries) do
    case RoutingPolicy.default_for(key) do
      :none ->
        nil

      {:ok, default} ->
        available =
          case Registry.intent(default.intent) do
            {:ok, intent} ->
              authorize(key, %{intent: intent}) == :ok and
                (is_nil(entries) or Enum.any?(entries, &(&1["id"] == default.intent)))

            :error ->
              false
          end

        %{
          "id" => if(available, do: default.intent),
          "source" => to_string(default.level),
          "status" => if(available, do: "available", else: "unavailable"),
          "applies_to" => "unmapped_non_alias_models"
        }
    end
  end
end
