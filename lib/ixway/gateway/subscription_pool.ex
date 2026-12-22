defmodule Ixway.Gateway.SubscriptionPool do
  @moduledoc """
  A named subscription pool is an ordinary routing profile with explicit pool
  metadata. Its targets are reviewed memberships, so one connection can belong
  to several pools without copying credentials, quota or capacity. Scope records
  who the pool belongs to. A person-scoped pool is exclusive to that person's
  authenticated personal keys, subject to existing project and key restrictions.
  Team and organization scopes retain their explicit profile grants. Targets
  shared through another authorized profile remain shared; otherwise direct
  model and alias routes preserve personal ownership (`ProfileAccess`).

  A pool exposes only model IDs available on every member. Automatic pools
  follow new shared discoveries; selected pools additionally require each
  model to be reviewed on every member. Managed accounts additionally need a current policy and a
  successful model observation from the last fifteen minutes in their finite
  local snapshot. Quota, cooldowns, key grants and capacity may reduce dispatchable
  members, but never widen this intersection. Plan labels and the provider
  catalogue do not establish an account's model entitlement.

  Ownership belongs to the connection. A reserve refuses non-owner work at or
  below a measured remaining threshold, including work through other profiles
  and direct model routes. It is not an exact quota reservation: in-flight work
  and traffic outside Ixway may cross it. Only an authenticated personal key's
  owner qualifies; caller-supplied attribution and service custody do not.
  """
  alias Ixway.Gateway.{Backend, CodexAccounts, KeyCache, Registry, Subscription}

  @model_observation_seconds 15 * 60

  @doc "Returns the subscription family used to check whether connections can share a pool."
  @spec type(backend :: map()) :: String.t() | nil
  def type(%{codex_account_id: id}) when is_binary(id), do: "openai:codex"

  def type(%{subscription: config} = backend) when is_map(config),
    do: "#{Backend.logical_provider(backend)}:#{config["subscription_type"]}"

  def type(_backend), do: nil

  @doc "Validates the pool's type, ownership scope and model selection, allowing an absent pool."
  @spec metadata!(value :: term()) :: map() | nil
  def metadata!(nil), do: nil

  def metadata!(%{"type" => type, "scope" => scope, "scope_id" => id} = value) do
    valid =
      Map.keys(value) -- ~w(type scope scope_id model_selection) == [] and
        Map.get(value, "model_selection", "selected") in ~w(all selected) and
        Subscription.text?(type, 128) and
        scope in ~w(organization team user) and
        ((scope == "organization" and is_nil(id)) or
           (scope != "organization" and match?({:ok, _}, Ecto.UUID.cast(id))))

    if valid, do: value, else: raise(ArgumentError, "Choose a subscription type and pool scope")
  end

  def metadata!(_value), do: raise(ArgumentError, "Invalid subscription pool metadata")

  @doc "Checks that the routing profile is compatible with its declared subscription pool."
  @spec validate_profile!(intent :: map()) :: map()
  def validate_profile!(%{subscription_pool: nil} = intent), do: intent

  def validate_profile!(intent) do
    metadata!(intent.subscription_pool)

    unless elem(intent.strategy, 0) == Ixway.Gateway.Routing.Pool and
             intent.fallbacks == %{} do
      raise ArgumentError,
            "Subscription pools use the Pool strategy without conditional fallbacks"
    end

    intent
  end

  @doc "Checks declared pool membership against the configured connections."
  @spec validate_members!(intents :: [map()], backends :: [map()]) :: :ok
  def validate_members!(intents, backends) do
    by_id = Map.new(backends, &{&1.id, &1})

    for %{subscription_pool: %{"type" => expected}} = intent <- intents,
        target <- intent.targets do
      unless type(by_id[target.backend]) == expected,
        do: raise(ArgumentError, "#{intent.name}: pool members must all be #{expected}")
    end

    :ok
  end

  @doc "Expands an automatic pool from its reviewed connection membership, preserving empty members."
  @spec expand(intent :: map(), backends :: [map()]) :: map()
  def expand(%{subscription_pool: %{"model_selection" => "all"}} = intent, backends) do
    by_id = Map.new(backends, &{&1.id, &1})

    targets =
      intent.targets
      |> Enum.group_by(& &1.backend)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {id, anchors} ->
        models = if by_id[id], do: Backend.served_models(by_id[id]), else: []
        if models == [], do: anchors, else: Enum.map(models, &%{backend: id, model: &1})
      end)

    %{intent | targets: targets}
  end

  def expand(intent, _backends), do: intent

  @doc "Explicit connection models, narrowed by a managed account's current policy and model observation."
  @spec available_models(backend :: map()) :: [String.t()]
  def available_models(%{codex_account_id: id} = backend) when is_binary(id) do
    case CodexAccounts.get(id) do
      %{
        deadline: deadline,
        policy: %{"models" => models},
        available_models: available,
        models_checked_at: checked
      }
      when is_list(models) and is_list(available) and is_integer(checked) ->
        now = System.system_time(:second)

        # The managed lifecycle polls models every fifteen minutes. An expired
        # or absent observation cannot establish a pool-wide model entitlement.
        if deadline > System.monotonic_time(:millisecond) and checked <= now and
             checked > now - @model_observation_seconds,
           do: Enum.filter(Backend.served_models(backend), &(&1 in models and &1 in available)),
           else: []

      _ ->
        []
    end
  end

  def available_models(backend), do: Backend.served_models(backend)

  @doc "The model IDs currently available on every selected connection."
  @spec common_models(backends :: [map()]) :: [String.t()]
  def common_models(backends),
    do: backends |> Enum.map(&MapSet.new(available_models(&1))) |> intersect() |> Enum.sort()

  @doc "Reviewed pool targets shared by all configured members, before request-specific filtering."
  @spec shared_targets(intent :: map()) :: [map()]
  def shared_targets(%{subscription_pool: nil, targets: targets}), do: targets
  def shared_targets(intent), do: shared_targets(intent, Registry.backends())

  @doc "Intersects the profile's targets with models shared by the supplied connection set."
  @spec shared_targets(intent :: map(), backends :: [map()]) :: [map()]
  def shared_targets(%{subscription_pool: nil, targets: targets}, _backends), do: targets

  def shared_targets(intent, backends) do
    %{targets: targets} = expand(intent, backends)
    by_id = Map.new(backends, &{&1.id, &1})

    common =
      targets
      |> Enum.group_by(& &1.backend)
      |> Enum.map(fn {id, approved} ->
        available = if by_id[id], do: MapSet.new(available_models(by_id[id])), else: MapSet.new()
        MapSet.intersection(MapSet.new(approved, & &1.model), available)
      end)
      |> intersect()
      |> MapSet.new()

    Enum.filter(targets, &MapSet.member?(common, &1.model))
  end

  defp intersect([]), do: []

  defp intersect([first | rest]),
    do: rest |> Enum.reduce(first, &MapSet.intersection/2) |> MapSet.to_list()

  @doc "Rechecks the entire current pool's model intersection before dispatch, including after waits."
  @spec authorize_model(profile :: String.t() | nil, target :: map()) ::
          :ok | {:error, :subscription_unavailable}
  def authorize_model(nil, _target), do: :ok

  def authorize_model(name, target) do
    case Registry.intent(name) do
      {:ok, %{subscription_pool: %{}} = intent} ->
        if target in shared_targets(intent), do: :ok, else: {:error, :subscription_unavailable}

      {:ok, _ordinary} ->
        :ok

      :error ->
        {:error, :subscription_unavailable}
    end
  end

  @doc "Validates the optional owner's identity, reserved percentage and quota window."
  @spec owner_policy!(value :: term()) :: map() | nil
  def owner_policy!(nil), do: nil

  def owner_policy!(%{"user_id" => id, "reserve_percent" => reserve, "window" => window} = value) do
    if Map.keys(value) -- ~w(user_id reserve_percent window) == [] and
         match?({:ok, _}, Ecto.UUID.cast(id)) and is_number(reserve) and reserve >= 0 and
         reserve <= 100 and Subscription.text?(window, 128),
       do: value,
       else: raise(ArgumentError, "Choose an owner, a quota window and a reserve from 0 to 100")
  end

  def owner_policy!(_value), do: raise(ArgumentError, "Invalid subscription ownership policy")

  @doc false
  @spec owners!(value :: term()) :: map()
  def owners!(owners) when is_map(owners) do
    Map.new(owners, fn {id, policy} ->
      unless Subscription.text?(id, 128),
        do: raise(ArgumentError, "Invalid subscription connection ID")

      {id,
       owner_policy!(policy) || raise(ArgumentError, "Remove an empty subscription owner policy")}
    end)
  end

  def owners!(_value), do: raise(ArgumentError, "subscription_owners must be an object")

  @doc false
  @spec validate_owners!(owners :: map(), backends :: [map()]) :: :ok
  def validate_owners!(owners, backends) do
    types = Map.new(backends, &{&1.id, type(&1)})

    for {id, _policy} <- owners,
        is_nil(types[id]),
        do: raise(ArgumentError, "#{id}: ownership requires a subscription connection")

    :ok
  end

  @doc "Sanitized, fresh allowance facts, shared by pool inspection and reserve admission."
  @spec allowance(backend :: map()) :: map()
  def allowance(%{codex_account_id: id}) when is_binary(id) do
    account = CodexAccounts.get(id)
    now = System.system_time(:second)

    if account && account.deadline > System.monotonic_time(:millisecond) &&
         is_integer(account.checked_at) && account.checked_at <= now &&
         account.checked_at > now - 120 do
      windows =
        account.quota
        |> Map.get("windows", [])
        |> Enum.with_index(fn window, index -> Map.put_new(window, "name", "codex_#{index}") end)

      %{remaining: limiting(windows, now), windows: windows, observed_at: account.checked_at}
    else
      %{remaining: nil, windows: [], observed_at: nil}
    end
  end

  def allowance(%{subscription: config} = backend) when is_map(config) do
    fact = Subscription.fact(backend)

    %{
      remaining: fact["remaining_percent"],
      windows: fact["windows"],
      observed_at: fact["observed_at"]
    }
  end

  def allowance(_backend), do: %{remaining: nil, windows: [], observed_at: nil}

  defp limiting([], _now), do: nil

  defp limiting(windows, now) do
    if Enum.all?(
         windows,
         &(is_number(&1["used_percent"]) and (is_nil(&1["reset_at"]) or &1["reset_at"] > now))
       ),
       do: 100 - Enum.max(Enum.map(windows, & &1["used_percent"]))
  end

  @doc "Checks the current connection's owner reserve against finite local key authority."
  @spec authorize(backend :: map(), key_id :: String.t() | nil) :: :ok | {:error, atom()}
  def authorize(backend, key_id),
    do: authorize_policy(Registry.subscription_owner(backend.id), backend, key_id)

  defp authorize_policy(nil, _backend, _key_id), do: :ok

  defp authorize_policy(policy, backend, key_id) do
    if policy["reserve_percent"] == 0 or owner?(policy, key_id) or
         above_reserve?(policy, allowance(backend), System.system_time(:second)),
       do: :ok,
       else: {:error, :subscription_unavailable}
  end

  @doc "Rechecks the published owner policy after a capacity wait, including newly set reserves."
  @spec authorize_current(backend :: map(), key_id :: String.t() | nil) :: :ok | {:error, atom()}
  def authorize_current(backend, key_id) do
    case Registry.dispatch_backend(backend.id) do
      {:ok, current} -> authorize(current, key_id)
      :error -> {:error, :subscription_unavailable}
    end
  end

  defp owner?(policy, key_id) do
    case KeyCache.authenticate_id(key_id) do
      {:ok, %{custody_kind: "personal", owner_user_id: id}} -> id == policy["user_id"]
      _ -> false
    end
  end

  @doc false
  @spec above_reserve?(map() | nil, map(), integer()) :: boolean()
  def above_reserve?(nil, _fact, _now), do: true
  def above_reserve?(%{"reserve_percent" => reserve}, _fact, _now) when reserve == 0, do: true

  def above_reserve?(policy, fact, now) do
    remaining =
      case policy["window"] do
        "limiting" ->
          fact.remaining

        name ->
          window = Enum.find(fact.windows, &(&1["name"] == name))
          if window, do: limiting([window], now)
      end

    is_number(remaining) and remaining > policy["reserve_percent"]
  end

  @doc "Checks the selected backend's reserve against the requesting key."
  @spec authorize_target(target :: map(), key_id :: String.t() | nil) :: :ok | {:error, atom()}
  def authorize_target(target, key_id) do
    case Registry.dispatch_backend(target.backend) do
      {:ok, backend} -> authorize(backend, key_id)
      :error -> {:error, :subscription_unavailable}
    end
  end
end
