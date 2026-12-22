defmodule Ixway.Observe.Extract.DecisionConfig do
  @moduledoc """
  Where categories come from (`extract.decisions`, ADR-0180): the labeling
  model's own, or a System One connection's typed answers. Prose stays on the
  labeling backend either way.

  The policy is `enabled` (System One on), `scope` (`"all"` client keys or
  only `"keys"`), `profile` (the connection), `key_ids` (read only under
  `"keys"`, kept under `"all"` so narrowing again restores the list) and
  `epoch` (the classification round, which `retry/1` moves).

  A policy stored before `scope` existed has none. It means what it meant:
  only its listed keys (`scope/1`), and it keeps the generation it was
  classified under (`generation/1`), so neither reading it nor deploying this
  widens it or re-classifies anything.
  """

  @defaults %{
    "enabled" => false,
    "scope" => "all",
    "profile" => nil,
    "key_ids" => [],
    "epoch" => "1"
  }
  @scopes ~w(all keys)

  @doc "Starts with classification disabled, no connection and an empty key list."
  @spec defaults() :: map()
  def defaults, do: @defaults

  @doc """
  `"all"` or `"keys"`. A policy without the field predates it: a listed key
  means only those keys, as it did then.
  """
  @spec scope(policy :: map()) :: String.t()
  def scope(%{"scope" => scope}), do: scope
  def scope(%{"key_ids" => [_ | _]}), do: "keys"
  def scope(_policy), do: "all"

  @doc "Whether the policy's scope takes client key `key_id`. Eligibility is the planner's."
  @spec covers?(policy :: map(), key_id :: String.t() | nil) :: boolean()
  def covers?(_policy, nil), do: false

  def covers?(policy, key_id) do
    case scope(policy) do
      "all" -> true
      "keys" -> key_id in Map.get(policy, "key_ids", [])
    end
  end

  @doc """
  What makes a classification round: the connection and the epoch. Scope and
  keys only choose which sessions take part, so changing them neither
  discards earlier answers nor pays for them again. A stored policy without
  `scope` is its own generation, whole, because that is the identity its
  stored answers carry; its first save in this shape starts a new round.
  """
  @spec generation(policy :: map()) :: map()
  def generation(%{"scope" => _} = policy), do: Map.take(policy, ~w(profile epoch))
  def generation(legacy), do: legacy

  @doc "The policy with its epoch moved to the next round: `1` → `2`, `live-9` → `live-10`."
  @spec retry(policy :: map()) :: map()
  def retry(policy) do
    epoch = Map.get(policy, "epoch", "1")

    next =
      case Regex.run(~r/\A(.*?)(\d+)\z/, epoch) do
        [_, prefix, digits] -> prefix <> Integer.to_string(String.to_integer(digits) + 1)
        nil -> epoch <> "-2"
      end

    Map.put(policy, "epoch", next)
  end

  @doc "Normalizes the decision policy and checks that enabled scopes have a profile and any required keys."
  @spec validate(value :: term()) :: {:ok, map()} | {:error, String.t()}
  def validate(value) when is_map(value) do
    p = @defaults |> Map.merge(value) |> Map.put("scope", scope(value))

    cond do
      Map.keys(value) -- Map.keys(@defaults) != [] or not well_formed?(p) ->
        {:error,
         "Categories take enabled, scope (all or keys), a connection name, up to 32 client keys and an epoch."}

      p["enabled"] and is_nil(p["profile"]) ->
        {:error, "Choose a System One connection before taking categories from it."}

      p["enabled"] and p["scope"] == "keys" and p["key_ids"] == [] ->
        {:error, "Choose at least one client key, or apply System One to all keys."}

      true ->
        {:ok, %{p | "key_ids" => Enum.sort(Enum.uniq(p["key_ids"]))}}
    end
  end

  def validate(_), do: {:error, "Categories must be a policy object."}

  defp well_formed?(p),
    do:
      is_boolean(p["enabled"]) and p["scope"] in @scopes and valid_profile?(p["profile"]) and
        valid_keys?(p["key_ids"]) and valid_epoch?(p["epoch"])

  defp valid_keys?(keys) when is_list(keys),
    do: length(keys) <= 32 and Enum.all?(keys, &match?({:ok, _}, Ecto.UUID.cast(&1)))

  defp valid_keys?(_), do: false

  defp valid_epoch?(epoch) when is_binary(epoch),
    do: byte_size(epoch) in 1..128 and String.trim(epoch) != ""

  defp valid_epoch?(_), do: false
  defp valid_profile?(nil), do: true

  defp valid_profile?(name) when is_binary(name),
    do: Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, name)

  defp valid_profile?(_), do: false
end
