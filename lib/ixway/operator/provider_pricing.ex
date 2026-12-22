defmodule Ixway.Operator.ProviderPricing do
  @moduledoc """
  What editing a provider changes for pricing, in sentences a provider
  edit's review and a `provider.update` plan share
  (`Ixway.Operator.GatewayChanges.update_consequences/3`).

  A backend's logical provider is its price scope: Refresh provider pricing
  loads that provider's catalogue rates for the models it serves, scoped to
  the backend (`Ixway.Pricing.Seeder`), and a subscription's API-equivalent
  estimate reads that provider's catalogue
  (`Ixway.Pricing.SubscriptionReference.api_provider/1`). Changing the
  provider, the model list or the subscription policy can therefore move a
  flat-rate plan into apparent per-token spend, or leave requests unpriced.

  The basis is the one settlement would choose: `Ixway.Pricing.Basis.choose/1`
  reads the facts a request to the edited backend would carry, the
  subscription basis dispatch records for a subscription backend included,
  as the Route inspector does. Which catalogue rows match is read the way
  the seed reads it (`Ixway.Pricing.CatalogRates.standard/1`), without
  writing. Route prices a routing profile captures are not considered: they
  depend on the profile a request arrives through, not on the backend.
  """

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.GatewayConfig
  alias Ixway.Pricing.{Basis, CatalogRates, SubscriptionReference, UndeclaredPrice}

  # The topology fields whose change can move a backend's price scope or basis.
  @pricing_fields ~w(provider models subscription codex_account_id)
  @listed 8

  @doc """
  The pricing consequences of editing backend object `before` into
  `after_edit` (topology objects, as stored). Empty when no field that
  bears on pricing changed.
  """
  @spec consequences(before :: map(), after_edit :: map()) :: [String.t()]
  def consequences(before, after_edit) do
    if Map.take(before, @pricing_fields) == Map.take(after_edit, @pricing_fields) do
      []
    else
      old = view(before)
      new = view(after_edit)

      Enum.filter(
        [scope_sentence(old, new) | basis_sentences(old, new)] ++ catalogue_sentences(old, new),
        &is_binary/1
      )
    end
  end

  # ── What a backend object prices on ──

  defp view(config) do
    runtime = runtime(config)
    provider = runtime && Backend.logical_provider(runtime)
    models = served(runtime)
    priced = Enum.filter(models, &catalogue_priced?(provider, &1))

    %{
      provider: provider,
      basis: basis(config, runtime),
      reference: runtime && SubscriptionReference.api_provider(runtime),
      models: models,
      priced: priced,
      unpriced: models -- priced
    }
  end

  defp runtime(config) do
    config |> GatewayConfig.runtime_backend!() |> Backend.from_config!()
  rescue
    # A backend object the validator refuses has no basis to state.
    ArgumentError -> nil
  end

  defp served(nil), do: []

  defp served(runtime),
    do: runtime |> Backend.served_models() |> Enum.reject(&String.contains?(&1, "*"))

  # The seed loads a model only when its provider's catalogue lists that
  # exact id with flat standard rates.
  defp catalogue_priced?(nil, _model), do: false

  defp catalogue_priced?(provider, model) do
    case LLMDB.model(provider, model) do
      {:ok, %{id: ^model} = entry} -> match?({:ok, _}, CatalogRates.standard(entry))
      _absent -> false
    end
  end

  defp basis(config, runtime) do
    case config |> facts() |> Basis.choose() |> Basis.tag() do
      :price_table -> if runtime && Basis.local_tokens?(runtime), do: :local, else: :price_table
      tag -> tag
    end
  end

  # The facts a request served by this backend carries into settlement.
  defp facts(config) do
    features =
      cond do
        is_map(config["subscription"]) -> %{subscription_cost_basis: :subscription}
        is_binary(config["codex_account_id"]) -> %{codex_cost_basis: :subscription}
        true -> %{}
      end

    %{
      backend_id: config["id"],
      egress_path: nil,
      routing_decision: %{feature_values: features}
    }
  end

  # ── Sentences ──

  defp scope_sentence(%{provider: same}, %{provider: same}), do: nil

  defp scope_sentence(old, new),
    do:
      "Its price scope moves from #{scope_name(old.provider)} to #{scope_name(new.provider)}: " <>
        "catalogue prices and API-equivalent estimates follow the new provider."

  defp basis_sentences(%{basis: :subscription} = old, %{basis: :subscription} = new) do
    if old.reference == new.reference,
      do: [],
      else: [reference_sentence(new.reference)]
  end

  defp basis_sentences(_old, %{basis: :subscription} = new),
    do: [
      "This backend becomes a subscription: its requests record no per-token spend, and " <>
        "under the subscription pricing policy they are " <>
        UndeclaredPrice.describe(:subscription, UndeclaredPrice.policy(:subscription)) <> ".",
      reference_sentence(new.reference)
    ]

  defp basis_sentences(%{basis: :subscription}, new),
    do: ["This backend is not a subscription: these requests will now record #{spend(new)}."]

  defp basis_sentences(%{basis: same}, %{basis: same}), do: []

  defp basis_sentences(_old, new), do: ["Its requests will now record #{spend(new)}."]

  # The API-equivalent estimate is the subscription pricing policy's
  # `api_equivalent` outcome and the read side's comparison alike.
  defp reference_sentence(nil),
    do:
      "Subscription requests on this backend have no API-equivalent estimate: it has no " <>
        "provider whose catalogue prices them."

  defp reference_sentence(provider),
    do:
      "Subscription requests on this backend will now be estimated against the #{provider} " <>
        "catalogue."

  defp spend(%{basis: :local}),
    do: "local token prices, " <> UndeclaredPrice.describe(:local, UndeclaredPrice.policy(:local))

  defp spend(%{basis: :hardware}), do: "the cost of the backend's declared hardware"
  defp spend(_new), do: "per-token spend from the price table"

  # Catalogue rows price a request only on the price-table basis: a
  # subscription, declared hardware or a local deployment's policy decides
  # instead.
  defp catalogue_sentences(old, %{basis: :price_table} = new) do
    was_priced = if old.basis == :price_table, do: old.priced, else: []
    # A new price scope is stated whole; otherwise only what newly lacks a price.
    was_unpriced =
      if old.basis == :price_table and old.provider == new.provider, do: old.unpriced, else: []

    added = new.priced -- was_priced

    [
      added != [] && added_sentence(added),
      (added != [] and old.basis == :price_table) &&
        "If this backend is a flat-rate plan, set its subscription policy in the same change: " <>
          "otherwise those requests record per-token spend.",
      (was_priced -- new.priced) |> dropped_sentence(),
      (new.unpriced -- was_unpriced) |> unpriced_sentence(new.provider)
    ]
  end

  defp catalogue_sentences(%{basis: :price_table, priced: [_ | _] = priced}, new),
    do: [
      "Catalogue prices for #{count(priced)} no longer price its requests while it is " <>
        "#{basis_name(new.basis)}."
    ]

  defp catalogue_sentences(_old, _new), do: []

  defp added_sentence(models),
    do:
      "Catalogue prices for #{count(models)} now apply to this backend: #{listed(models)}. " <>
        "Refresh provider pricing loads them; until then their requests settle unpriced " <>
        "unless an override prices them."

  defp dropped_sentence([]), do: nil

  defp dropped_sentence(models),
    do:
      "Catalogue prices for #{count(models)} stop applying to this backend: #{listed(models)}. " <>
        "Rates already loaded keep pricing its requests until Refresh provider pricing closes them."

  defp unpriced_sentence([], _provider), do: nil

  defp unpriced_sentence(models, provider),
    do:
      "No catalogue price under #{scope_name(provider)} matches #{count(models)}: " <>
        "#{listed(models)}. Their requests settle unpriced unless an override prices them."

  defp basis_name(:subscription), do: "a subscription"
  defp basis_name(:codex_purchased_credits), do: "a ChatGPT account"
  defp basis_name(:hardware), do: "priced by its declared hardware"
  defp basis_name(:local), do: "a local deployment priced by the local pricing policy"
  defp basis_name(_basis), do: "priced another way"

  defp scope_name(nil), do: "no provider"
  defp scope_name(provider), do: to_string(provider)

  defp count([_]), do: "1 model"
  defp count(models), do: "#{length(models)} models"

  defp listed(models) do
    {shown, rest} = Enum.split(models, @listed)
    more = if rest == [], do: "", else: " and #{length(rest)} more"
    Enum.join(shown, ", ") <> more
  end
end
