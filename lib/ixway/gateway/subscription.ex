defmodule Ixway.Gateway.Subscription do
  @moduledoc """
  Provider-neutral subscription configuration and ETS-only admission. Each
  connection names one allowance owner and one credential; multiple keys for
  the same subscription do not create independent quota. Existing model,
  capability, key scope, capacity and transport contracts remain authoritative.
  """
  alias Ixway.Gateway.{Backend, SubscriptionQuota}

  @planning_cost_fields ~w(marginal_usd_per_request scarcity_usd_per_request)

  @doc "Applies defaults and rejects unsupported quota adapters, paths and planning costs."
  @spec validate!(term()) :: map() | nil
  def validate!(nil), do: nil

  def validate!(value) when is_map(value) do
    defaults = %{
      "quota" => "required",
      "adapter" => "push",
      "quota_path" => nil,
      "foreground_reserve_percent" => 20,
      "paused" => false,
      "owner_id" => nil,
      "pool_id" => "default",
      "subscription_type" => "subscription",
      "plan" => "unknown",
      "label" => nil,
      "model_selection" => "selected"
    }

    config = Map.merge(defaults, value)

    if Map.keys(value) -- (Map.keys(defaults) ++ @planning_cost_fields) == [] and
         Enum.all?(@planning_cost_fields, &valid_cost?(config[&1])) and valid_config?(config) do
      config
    else
      raise ArgumentError,
            "invalid subscription policy: choose required/optional quota, push/json/zai adapter and a relative JSON quota path"
    end
  end

  def validate!(_), do: raise(ArgumentError, "subscription must be an object")

  defp valid_config?(config) do
    config["quota"] in ~w(required optional) and config["adapter"] in ~w(push json zai) and
      config["model_selection"] in ~w(all selected) and
      is_boolean(config["paused"]) and valid_reserve?(config["foreground_reserve_percent"]) and
      valid_usage_config?(config) and
      (config["adapter"] != "json" or valid_path?(config["quota_path"]))
  end

  defp valid_usage_config?(config) do
    Enum.all?(~w(pool_id subscription_type plan), &text?(config[&1], 128)) and
      (is_nil(config["owner_id"]) or text?(config["owner_id"], 128)) and
      (is_nil(config["label"]) or text?(config["label"], 80))
  end

  @doc false
  @spec text?(value :: term(), max_bytes :: pos_integer()) :: boolean()
  def text?(value, max) when is_binary(value),
    do:
      byte_size(value) in 1..max and String.valid?(value) and
        not String.match?(value, ~r/[\x00-\x1f\x7f]/u)

  def text?(_, _), do: false

  # Keep absent planning fields out of legacy policies: the normalized connection
  # participates in the identity of existing quota observations.
  defp valid_cost?(nil), do: true
  defp valid_cost?(value), do: is_number(value) and value >= 0 and value <= 100_000

  defp valid_reserve?(value), do: is_number(value) and value >= 0 and value < 100

  defp valid_path?(path) when is_binary(path) do
    byte_size(path) in 1..1024 and String.starts_with?(path, "/") and
      not String.starts_with?(path, "//") and
      not String.contains?(path, ["?", "#", "\\", "\r", "\n"])
  end

  defp valid_path?(_), do: false

  @doc "Binds observations and failures to connection settings and the current resolved credential."
  @spec identity(map()) :: String.t()
  def identity(backend), do: identity(backend, Backend.resolve_auth(backend))

  @doc false
  @spec identity(
          backend :: map(),
          auth :: {:headers, [{String.t(), String.t()}]} | :client | :provider | {:error, term()}
        ) :: String.t()
  def identity(backend, auth) do
    {quota_backend(backend), auth}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # A planning price edit must preserve an observation or failure recorded
  # against this credential. Legacy connections retain the original hash input.
  defp quota_backend(%{subscription: config} = backend)
       when is_map_key(config, "marginal_usd_per_request") or
              is_map_key(config, "scarcity_usd_per_request"),
       do: %{backend | subscription: Map.drop(config, @planning_cost_fields)}

  defp quota_backend(backend), do: backend

  @doc "Checks availability for this priority and returns the billing facts to carry into dispatch."
  @spec authorize(map(), atom()) :: {:ok, map()} | {:error, atom()}
  def authorize(%{subscription: nil}, _), do: {:ok, %{}}

  def authorize(backend, priority) do
    fact = fact(backend, priority)

    if fact["available"],
      do:
        {:ok,
         %{
           subscription_cost_basis: :subscription,
           subscription_backend: backend.id,
           subscription_quota_observed_at: fact["observed_at"],
           subscription_quota_source: fact["source"]
         }},
      else: {:error, :subscription_unavailable}
  end

  @doc "Builds the local availability and quota evidence for the requested priority."
  @spec fact(map(), atom()) :: map()
  def fact(backend, priority \\ :interactive) do
    config = backend.subscription
    now = System.system_time(:second)
    identity = identity(backend)
    snapshot = SubscriptionQuota.lookup(backend.id, identity)
    quota = if fresh?(snapshot, now), do: snapshot
    blocked = config["paused"] or SubscriptionQuota.blocked?(backend.id, identity)
    quota_fact(quota, config, priority, now, blocked)
  end

  @doc false
  @spec quota_fact(map() | nil, map(), atom(), integer(), boolean()) :: map()
  def quota_fact(snapshot, config, priority, now, blocked) do
    windows = if snapshot, do: snapshot["windows"], else: []
    used = used(windows, now)
    quota_available = quota_available?(snapshot, used, config, priority, now)

    %{
      "available" => not blocked and quota_available,
      "remaining_percent" => if(is_number(used), do: 100 - used),
      "observed_at" => if(snapshot, do: snapshot["observed_at"]),
      "source" => if(snapshot, do: snapshot["source"], else: "unknown"),
      "windows" => windows
    }
  end

  @doc false
  @spec fresh?(map() | nil, integer()) :: boolean()
  def fresh?(nil, _), do: false

  def fresh?(snapshot, now),
    do: snapshot["observed_at"] > now - 120 and snapshot["observed_at"] <= now

  defp used([], _), do: nil

  defp used(windows, now) do
    if Enum.all?(windows, &(is_nil(&1["reset_at"]) or &1["reset_at"] > now)),
      do: Enum.max(Enum.map(windows, & &1["used_percent"]))
  end

  defp quota_available?(nil, _, config, _, _), do: config["quota"] == "optional"

  defp quota_available?(%{"allowed" => false}, _, _, _, _), do: false

  defp quota_available?(snapshot, used, config, priority, now) do
    ceiling = if priority == :batch, do: 100 - config["foreground_reserve_percent"], else: 100

    if is_number(used) do
      used < ceiling
    else
      config["quota"] == "optional" and
        snapshot["windows"]
        |> Enum.filter(&(is_nil(&1["reset_at"]) or &1["reset_at"] > now))
        |> Enum.all?(&(&1["used_percent"] < ceiling))
    end
  end
end
