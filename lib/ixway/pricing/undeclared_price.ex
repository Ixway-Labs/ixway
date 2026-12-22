defmodule Ixway.Pricing.UndeclaredPrice do
  @moduledoc """
  What a request with no declared price costs (ADR-0300): an operator choice,
  per kind of traffic, made in Settings › Model Pricing.

  Two settings, each `unpriced`, `zero` or `api_equivalent`:

    * `pricing.local_tokens`: a self-hosted request whose model has no
      operator token rate (`Ixway.Pricing.Basis.local_tokens?/1`).
    * `pricing.subscription_requests`: a request served under a
      subscription (`Ixway.Pricing.Basis.choose/1` answers `:subscription`).

  The outcomes:

    * `unpriced`: no cost. The basis names why (`local_price_undeclared`,
      `subscription_unallocated`) and the request counts as unpriced.
    * `zero`: $0.00 with provenance and basis `policy_zero`, a recorded
      operator choice rather than a missing price.
    * `api_equivalent`: the served model's API catalogue rate, with
      provenance and basis `estimated_api_equivalent`. A subscription uses
      `Ixway.Pricing.SubscriptionReference` (ADR-0133, ADR-0276); a local
      model uses the price table's catalogue listing for its id
      (`Ixway.Pricing.Table.api_equivalent_rate/3`). With none, the request
      stays unpriced with the reason `no_api_equivalent`, never $0.

  Declared prices always win: an override, a negotiated or amortized row, a
  route price, hardware allocation or a judge's rates is chosen before this
  module is asked. Settlement reads the settings when it prices a request,
  so a change applies to requests settled from then on; a settled row is
  never recomputed (ADR-0017).

  Routing, quotes, System One and `x-ixway-max-cost-*` read
  `Ixway.Pricing.Table.resolve/4` and never see these outcomes.

  Three choices here are each held in one place so a reversal is a small
  change: the settings' defaults (in `Ixway.Operator.Settings`),
  `counts_toward_savings?/1` and `counts_toward_budget?/1`.
  """

  alias Ixway.Operator.Settings
  alias Ixway.Pricing
  alias Ixway.Pricing.{SubscriptionReference, Table}

  @type policy :: :unpriced | :zero | :api_equivalent
  @type traffic :: :local | :subscription

  @keys %{local: "pricing.local_tokens", subscription: "pricing.subscription_requests"}
  @policies %{"unpriced" => :unpriced, "zero" => :zero, "api_equivalent" => :api_equivalent}

  @zero "policy_zero"
  @estimated "estimated_api_equivalent"
  @local_unpriced "local_price_undeclared"
  @subscription_unpriced "subscription_unallocated"

  # The meters the `zero` policy fills: tokens, as the $0 local default did.
  # A per-call fee is never assumed free.
  @token_meters ~w(input output cache_read cache_write cache_write_5m cache_write_1h)

  # A request costed by the policy, not a declared
  # price, gets its own Savings coverage row instead of a saving. A $0 by
  # policy would otherwise count its whole baseline as saved. To merge them
  # into the billable saving instead, empty this list.
  @own_savings_coverage [@zero, @estimated]

  # An estimate counts toward key budgets, so a
  # subscription-heavy team can cap estimated use. To exclude estimates,
  # add @estimated here and to `Ixway.Gateway.Budget`'s ledger fallback.
  @not_budgeted []

  @doc "The setting each kind of traffic reads."
  @spec key(traffic()) :: String.t()
  def key(traffic), do: Map.fetch!(@keys, traffic)

  @doc "The values the settings accept."
  @spec values() :: [String.t()]
  def values, do: ~w(unpriced zero api_equivalent)

  @doc "The policy in force for a kind of traffic."
  @spec policy(traffic()) :: policy()
  def policy(traffic), do: Map.fetch!(@policies, Settings.value!(key(traffic)))

  @doc "The basis and provenance a `zero` outcome records."
  @spec zero_basis() :: String.t()
  def zero_basis, do: @zero

  @doc "The basis and provenance an `api_equivalent` outcome records."
  @spec estimated_basis() :: String.t()
  def estimated_basis, do: @estimated

  @doc "The bases this policy writes, so readers can keep them apart from declared prices."
  @spec policy_bases() :: [String.t()]
  def policy_bases, do: [@zero, @estimated]

  @doc """
  Whether a request settled on `basis` records a saving against its baseline.
  A policy-costed request is counted in its own Savings coverage row instead.
  """
  @spec counts_toward_savings?(basis :: String.t() | nil) :: boolean()
  def counts_toward_savings?(basis), do: basis not in @own_savings_coverage

  @doc "Whether a request settled on `basis` adds its cost to its key's budget window."
  @spec counts_toward_budget?(basis :: String.t() | nil) :: boolean()
  def counts_toward_budget?(basis), do: not Enum.member?(@not_budgeted, basis)

  @doc "A short operator-facing description of a policy for a kind of traffic."
  @spec describe(traffic(), policy()) :: String.t()
  def describe(:local, :unpriced), do: "unpriced until you declare a rate"
  def describe(:local, :zero), do: "$0 by policy"
  def describe(:local, :api_equivalent), do: "estimated at the model's API catalogue rate"
  def describe(:subscription, :unpriced), do: "unpriced, the fee not split per request"
  def describe(:subscription, :zero), do: "$0 by policy"
  def describe(:subscription, :api_equivalent), do: "estimated at the model's API list price"

  ## Local tokens

  @doc """
  A self-hosted token rate: the operator's declared row for the meter, or
  what the local policy fills in when there is none (`policy_zero`, an
  `estimated_api_equivalent` catalogue row), or `:unpriced`.
  """
  @spec local_rate(String.t(), String.t(), DateTime.t(), String.t() | nil, policy()) ::
          {:ok, map()} | :unpriced
  def local_rate(model, meter, at, backend_id, policy) do
    case Table.local_rate(model, meter, at, backend_id) do
      {:ok, _declared} = declared -> declared
      :unpriced -> fill(policy, model, meter, at)
    end
  end

  @doc "`local_rate/5` under the policy in force."
  @spec local_rate(String.t(), String.t(), DateTime.t(), String.t() | nil) ::
          {:ok, map()} | :unpriced
  def local_rate(model, meter, at, backend_id),
    do: local_rate(model, meter, at, backend_id, policy(:local))

  defp fill(:zero, _model, meter, _at) when meter in @token_meters,
    do: {:ok, %{usd_per_million: Decimal.new(0), provenance: @zero, row_id: nil}}

  defp fill(:api_equivalent, model, meter, at) do
    case Table.api_equivalent_rate(model, meter, at) do
      {:ok, rate} -> {:ok, %{rate | provenance: @estimated}}
      :unpriced -> :unpriced
    end
  end

  defp fill(_policy, _model, _meter, _at), do: :unpriced

  @doc """
  Prices a self-hosted request: declared rates first, the local policy for
  any meter without one. A total any meter of which the policy estimated is
  `estimated_api_equivalent`; one the policy priced entirely at $0 is
  `policy_zero`; a policy $0 beside declared rates keeps the declared total
  and marks only its lines. An undeclared meter the policy cannot fill
  leaves the request unpriced with basis `local_price_undeclared`.
  """
  @spec local_cost(String.t(), Pricing.usage() | nil, DateTime.t(), String.t() | nil) ::
          Pricing.costing()
  def local_cost(model, usage, at, backend_id) do
    policy = policy(:local)
    costing = Pricing.cost_by(model, usage, at, backend_id, &local_rate(&1, &2, &3, &4, policy))
    label_local(costing, policy, fn -> undeclared?(model, at, backend_id) end)
  end

  defp label_local(%{unpriced: false, line_items: lines} = costing, policy, _undeclared) do
    provenances = lines |> Enum.map(& &1.provenance) |> Enum.uniq()

    cond do
      @estimated in provenances -> policy_costing(costing, @estimated, :local, policy)
      provenances == [@zero] -> policy_costing(costing, @zero, :local, policy)
      true -> costing
    end
  end

  defp label_local(costing, policy, undeclared) do
    if undeclared.(),
      do:
        Map.merge(costing, %{
          basis: @local_unpriced,
          breakdown: breakdown(:local, policy, unpriced_reason(policy, @local_unpriced))
        }),
      else: costing
  end

  defp undeclared?(model, at, backend_id),
    do: Enum.any?(~w(input output), &(Table.local_rate(model, &1, at, backend_id) == :unpriced))

  ## Subscriptions

  @doc """
  Prices a request served under a subscription by the subscription policy.
  `api_equivalent` needs a complete, successful request with usage whose
  cache semantics are known; otherwise it stays unpriced, as
  `subscription_unallocated`, with the reason recorded.
  """
  @spec subscription_cost(map(), Pricing.usage() | nil) :: Pricing.costing()
  def subscription_cost(envelope, usage),
    do: subscription_cost(policy(:subscription), envelope, usage)

  defp subscription_cost(:unpriced, _envelope, _usage), do: unallocated(nil, nil)

  defp subscription_cost(:zero, _envelope, _usage),
    do: %{
      cost_usd: Decimal.new(0),
      provenance: @zero,
      unpriced: false,
      line_items: [],
      row_ids: [],
      basis: @zero,
      breakdown: breakdown(:subscription, :zero, nil)
    }

  defp subscription_cost(:api_equivalent, envelope, usage) do
    with true <- envelope.status == :ok and envelope.interrupted != true,
         %{"input_tokens" => input, "output_tokens" => output} <- usage,
         true <- is_integer(input) and is_integer(output),
         true <- is_boolean(usage["input_includes_cached"]),
         true <- usage["usage_complete"] != false,
         model when is_binary(model) <- envelope.resolved_model || envelope.requested_model,
         %{unpriced: false} = estimate <-
           SubscriptionReference.price(to_string(envelope.backend_id), model, usage, %{}) do
      %{
        cost_usd: estimate.cost_usd,
        provenance: @estimated,
        unpriced: false,
        line_items: estimate.line_items,
        # Reference rates are catalogue entries, not price-table rows.
        row_ids: [],
        basis: @estimated,
        breakdown:
          :subscription
          |> breakdown(:api_equivalent, nil)
          |> put_in(["undeclared_price", "reference_provider"], estimate.reference_provider)
          |> put_in(["undeclared_price", "reference_source"], estimate.reference_source)
      }
    else
      %{reference_error: error} -> unallocated(:api_equivalent, error)
      _incomplete -> unallocated(:api_equivalent, :incomplete_usage)
    end
  end

  defp unallocated(nil, nil),
    do: %{
      cost_usd: nil,
      provenance: nil,
      unpriced: true,
      line_items: [],
      row_ids: [],
      basis: @subscription_unpriced
    }

  defp unallocated(policy, error) do
    breakdown =
      :subscription
      |> breakdown(policy, "no_api_equivalent")
      |> put_in(["undeclared_price", "reference_error"], to_string(error))

    Map.put(unallocated(nil, nil), :breakdown, breakdown)
  end

  ## Shared

  defp policy_costing(costing, basis, traffic, policy),
    do:
      Map.merge(costing, %{
        provenance: basis,
        basis: basis,
        breakdown: breakdown(traffic, policy, nil)
      })

  defp unpriced_reason(:api_equivalent, _default), do: "no_api_equivalent"
  defp unpriced_reason(_policy, default), do: default

  # Which setting, at which value, produced this outcome: read from the row,
  # so a later change of setting never rewrites what a request recorded.
  defp breakdown(traffic, policy, reason) do
    %{
      "undeclared_price" => %{
        "traffic" => Atom.to_string(traffic),
        "setting" => key(traffic),
        "policy" => Atom.to_string(policy)
      }
    }
    |> then(&if(reason, do: Map.put(&1, "reason", reason), else: &1))
  end

  @doc """
  Whether a settled row was served under a subscription, whatever the
  subscription policy recorded for it.
  """
  @spec subscription?(row :: map()) :: boolean()
  def subscription?(%{cost_basis: @subscription_unpriced}), do: true

  def subscription?(%{cost_breakdown: %{"undeclared_price" => %{"traffic" => "subscription"}}}),
    do: true

  def subscription?(_row), do: false
end
