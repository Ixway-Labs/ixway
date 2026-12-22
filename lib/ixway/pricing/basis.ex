defmodule Ixway.Pricing.Basis do
  @moduledoc """
  How a request is priced: the one choice `Ixway.Observe.Settlement` makes
  before it computes a cost, and that Settings › Model Pricing's Route inspector
  reads to say how a route prices. Both call `choose/1`, so the inspector
  cannot describe a basis settlement would not use.

  The choice, first match wins:

  1. **Recorded resource evidence** (`local_resource_usage`) on a backend that
     declares hardware, now or in the attempt: the fenced hardware allocation.
  2. **A judge** (`egress_path: :system_one`): captured economics with a
     billing agreement price by route tariff; otherwise the judge's declared
     rates.
  3. **A subscription** (a pooled subscription, a ChatGPT account, or a
     client-passthrough request on its sender's own plan): no per-request
     cost.
  4. **Captured economics** (`Ixway.Economics.Tariffs.capture/3`, which a
     routed request carries once any of its candidates has a tariff): a
     backend that declares hardware prices from it, an Ollama engine from the
     price table, anything else from the captured route tariff for the
     backend and model that served it, which may be missing (ADR-0124).
  5. **A native batch**: the price table times the declared multiplier.
  6. **Declared hardware** on the backend: amortized at observed utilization.
  7. **The price table** (`Ixway.Pricing.Table`).

  This module only chooses. What each basis costs stays in Settlement, which
  is the only writer of a settled price (ADR-0017).
  """

  alias Ixway.Billing.Authority
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.SharedRuntime.Context

  @typedoc "What `choose/1` reads: a settlement envelope, or any map with these fields."
  @type facts :: %{
          required(:backend_id) => String.t() | nil,
          required(:egress_path) => atom() | nil,
          required(:routing_decision) => map() | nil,
          optional(atom()) => term()
        }

  @type t ::
          {:resource_evidence, evidence :: map(), backend :: map() | nil}
          | {:route_tariff, economics :: map()}
          | {:judgment, basis :: map()}
          | :subscription
          | :codex_purchased_credits
          | {:hardware, cost_model :: map()}
          | {:native_batch, basis :: map()}
          | :price_table

  @doc "Whether the standalone token-price policy applies to this serving deployment."
  @spec local_tokens?(backend :: String.t() | map() | nil) :: boolean()
  def local_tokens?(id) when is_binary(id) do
    case Registry.dispatch_backend(id) do
      {:ok, backend} -> local_tokens?(backend)
      :error -> false
    end
  end

  def local_tokens?(nil), do: false

  def local_tokens?(%{} = backend) do
    Backend.local?(backend) and is_nil(Map.get(backend, :cost_model)) and
      is_nil(Map.get(backend, :subscription)) and
      is_nil(Map.get(backend, :codex_account_id)) and not Authority.hosted?() and
      not Context.bound?() and not shared_hardware?(backend)
  end

  defp shared_hardware?(%{resource_group: group} = backend) when is_binary(group) and group != "",
    do: is_map(Registry.resource_cost_model(Backend.capacity_key(backend)))

  defp shared_hardware?(_backend), do: false

  @doc "The basis a request with these facts is priced on."
  @spec choose(facts()) :: t()
  def choose(facts) do
    features = value(facts.routing_decision, :feature_values)

    with {:ok, evidence} <- fetch(features, :local_resource_usage),
         backend = backend(facts.backend_id),
         true <- hardware_evidence?(backend, evidence, facts.backend_id) do
      {:resource_evidence, evidence, backend}
    else
      _no_evidence -> recorded(facts)
    end
  end

  @doc "The basis's name, without its terms."
  @spec tag(t()) :: atom()
  def tag({tag, _evidence, _backend}), do: tag
  def tag({tag, _terms}), do: tag
  def tag(tag) when is_atom(tag), do: tag

  defp recorded(%{
         egress_path: :system_one,
         routing_decision: %{feature_values: %{economics: economics, billing: _}}
       }),
       do: {:route_tariff, economics}

  defp recorded(%{
         egress_path: :system_one,
         routing_decision: %{feature_values: %{system_one: basis}}
       }),
       do: {:judgment, basis}

  defp recorded(%{
         routing_decision: %{feature_values: %{subscription_cost_basis: :subscription}}
       }),
       do: :subscription

  # A client-passthrough request on its sender's own plan
  # (`Ixway.Gateway.PassthroughBasis`): no per-request cost, no quota.
  defp recorded(%{
         routing_decision: %{feature_values: %{passthrough_cost_basis: :subscription}}
       }),
       do: :subscription

  defp recorded(%{
         routing_decision: %{feature_values: %{codex_cost_basis: :codex_purchased_credits}}
       }),
       do: :codex_purchased_credits

  defp recorded(%{routing_decision: %{feature_values: %{codex_cost_basis: :subscription}}}),
    do: :subscription

  defp recorded(%{routing_decision: %{feature_values: %{economics: economics}}} = facts) do
    case Registry.dispatch_backend(facts.backend_id) do
      {:ok, %{cost_model: model}} when is_map(model) -> {:hardware, model}
      {:ok, %{engine: :ollama}} -> :price_table
      _ -> {:route_tariff, economics}
    end
  end

  defp recorded(%{
         egress_path: :native_batch,
         routing_decision: %{feature_values: %{native_batch: basis}}
       }),
       do: {:native_batch, basis}

  defp recorded(%{backend_id: backend_id}) when is_binary(backend_id) do
    case Registry.dispatch_backend(backend_id) do
      {:ok, %{cost_model: model}} when is_map(model) -> {:hardware, model}
      _no_cost_model -> :price_table
    end
  end

  defp recorded(_facts), do: :price_table

  # Hardware recorded on the attempt still fences a backend whose facts were
  # removed since; a backend with neither keeps its token authority.
  defp hardware_evidence?(backend, evidence, backend_id),
    do:
      (is_map(backend) and is_map(backend.cost_model)) or
        final_hardware_attempt?(value(evidence, :intervals), backend_id)

  defp backend(backend_id) when is_binary(backend_id) do
    case Registry.dispatch_backend(backend_id) do
      {:ok, backend} -> backend
      :error -> nil
    end
  end

  defp backend(_backend_id), do: nil

  defp final_hardware_attempt?(intervals, backend_id) when is_list(intervals),
    do:
      Enum.any?(intervals, fn interval ->
        value(interval, :backend_id) == backend_id and is_map(value(interval, :cost_model))
      end)

  defp final_hardware_attempt?(_intervals, _backend_id), do: false

  # Recorded decisions arrive with atom keys in process and string keys once
  # serialized, so the evidence is read either way.
  defp fetch(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      :error -> Map.fetch(map, Atom.to_string(key))
      result -> result
    end
  end

  defp fetch(_map, _key), do: :error

  defp value(map, key) do
    case fetch(map, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end
end
