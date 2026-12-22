defmodule Ixway.Pricing.RouteInspector do
  @moduledoc """
  What Settings › Model Pricing's Route inspector reads: for one route, a model
  on one provider, how a request to it is priced, every rate it would be priced
  at with where that rate came from, and how much of its recent traffic was
  priced.

  How a route prices is `Ixway.Pricing.Basis.choose/1`, the function
  settlement calls, applied to the facts a request would carry. The facts
  differ by path: a request that names the model carries economics only if
  this route has a tariff, while one routed through a profile carries them
  once any of the profile's candidates has a tariff
  (`Ixway.Economics.Tariffs.capture/3`). So the same route can price one way
  by name and another through a profile, and the inspector shows both.

  Off the request path: it reads Postgres for the price rows' sources and the
  recorded traffic.
  """

  import Ecto.Query

  alias Ixway.Economics.Tariffs
  alias Ixway.Gateway.{Backend, ModelCatalog, Registry, RoutingDecision}
  alias Ixway.Observe.{CostParts, RequestRecord}
  alias Ixway.Pricing.{Basis, CatalogRates, PriceRow, Table, UndeclaredPrice}
  alias Ixway.Repo

  @typedoc "One model on one provider."
  @type target :: %{backend: String.t(), model: String.t()}

  @typedoc "How a request on one path to a route is priced."
  @type path :: %{
          path: :by_name | {:profile, String.t()},
          kind: atom(),
          label: String.t(),
          detail: String.t(),
          tariff: map() | nil
        }

  @doc "The routing profiles, in the registry's order, each with its routes."
  @spec profiles() :: [%{name: String.t(), targets: [target()]}]
  def profiles do
    for intent <- Registry.intents(),
        do: %{name: intent.name, targets: Enum.map(intent.targets, &target/1)}
  end

  @doc "Every route a client can call by name, ordered by provider then model."
  @spec routes() :: [target()]
  def routes do
    routes =
      for {model, backends} <- ModelCatalog.models_by_backend(),
          backend <- backends,
          uniq: true,
          do: %{backend: backend, model: model}

    Enum.sort_by(routes, &{&1.backend, &1.model})
  end

  @doc "A route's stable key, the same one route tariffs use."
  @spec key(target()) :: String.t()
  def key(target), do: Tariffs.key(target)

  @doc "The route a key names, if it is still one."
  @spec from_key(key :: String.t()) :: {:ok, target()} | :error
  def from_key(key) when is_binary(key) do
    case Jason.decode(key) do
      {:ok, [backend, model]} when is_binary(backend) and is_binary(model) ->
        {:ok, %{backend: backend, model: model}}

      _ ->
        :error
    end
  end

  def from_key(_key), do: :error

  @doc """
  How a request reaching `target` on `path` is priced: by its model name, or
  through the named routing profile.
  """
  @spec path(target(), :by_name | {:profile, String.t()}) :: path()
  def path(target, path) do
    choice = Basis.choose(facts(target, candidates(target, path)))
    describe(target, path, choice)
  end

  @doc """
  The rate per meter at `at`: the row in force, with its source, scope,
  start and row id, and how many rows it outranks. A meter with no row has
  `rate: nil`; a request that uses it is unpriced as a whole. A local meter
  with no declared row shows what the local pricing policy fills in
  (`Ixway.Pricing.UndeclaredPrice`), or no rate when it fills nothing.
  """
  @spec rates(target(), at :: DateTime.t()) :: [map()]
  def rates(target, at \\ DateTime.utc_now()) do
    local? = Basis.local_tokens?(target.backend)
    candidates_for = if local?, do: &Table.local_candidates/4, else: &Table.candidates/4

    by_meter =
      Map.new(PriceRow.usage_types(), fn meter ->
        {meter, candidates_for.(target.model, meter, at, target.backend)}
      end)

    sources = sources(by_meter |> Map.values() |> List.flatten() |> Enum.map(& &1.id))

    for meter <- PriceRow.usage_types(),
        candidates = by_meter[meter],
        candidates != [] or meter in ~w(input output) do
      case candidates do
        [] when local? ->
          policy_rate(target, meter, at)

        [] ->
          %{meter: meter, rate: nil, outranked: []}

        [best | outranked] ->
          %{
            meter: meter,
            rate: best.usd_per_million,
            provenance: best.provenance,
            source_ref: sources[best.id],
            scope: if(best.backend_id, do: :provider, else: :any),
            pattern: best.pattern,
            since: best.effective_from,
            row_id: best.id,
            outranked:
              Enum.map(outranked, fn row ->
                %{
                  provenance: row.provenance,
                  rate: row.usd_per_million,
                  scope: if(row.backend_id, do: :provider, else: :any),
                  source_ref: sources[row.id]
                }
              end)
          }
      end
    end
  end

  defp sources([]), do: %{}

  defp sources(ids) do
    Repo.all(from p in PriceRow, where: p.id in ^Enum.uniq(ids), select: {p.id, p.source_ref})
    |> Map.new()
  end

  @doc """
  Recorded traffic per route since `since`: requests, how many were priced and
  at what spend, the split by how each was priced, and the baseline's side.
  Keyed by `key/1`.
  """
  @spec traffic([target()], since :: DateTime.t()) :: %{String.t() => map()}
  def traffic([], _since), do: %{}

  def traffic(targets, since) do
    wanted = MapSet.new(targets, &{&1.backend, &1.model})

    rows =
      Repo.all(
        from r in RequestRecord,
          where: r.requested_at >= ^since,
          where: r.backend_id in ^Enum.map(targets, & &1.backend),
          where: r.resolved_model in ^Enum.map(targets, & &1.model),
          group_by: [r.backend_id, r.resolved_model, r.cost_provenance, r.cost_basis, r.unpriced],
          select: %{
            backend: r.backend_id,
            model: r.resolved_model,
            provenance: r.cost_provenance,
            basis: r.cost_basis,
            unpriced: r.unpriced,
            requests: count(r.id),
            cost: sum(r.cost_usd),
            baseline: sum(r.baseline_cost_usd),
            saving: sum(r.saving_usd)
          }
      )

    rows
    |> Enum.filter(&MapSet.member?(wanted, {&1.backend, &1.model}))
    |> Enum.group_by(&key(%{backend: &1.backend, model: &1.model}))
    |> Map.new(fn {route, groups} -> {route, summarize(groups)} end)
  end

  @doc "The empty traffic summary, for a route nothing reached."
  @spec no_traffic() :: map()
  def no_traffic, do: summarize([])

  # Three sides, kept apart (ADR-0300): priced by a declared rate, priced by
  # the pricing policy ($0.00 or an estimate), and unpriced. `priced` and
  # `spend` are the declared side only, so the baseline panel's actual cost,
  # baseline and saving describe the same requests; the policy side records a
  # baseline but no saving and is reported beside them.
  defp summarize(groups) do
    {unpriced, priced_any} = Enum.split_with(groups, &(part(&1) == :unpriced))
    {policy, priced} = Enum.split_with(priced_any, &(part(&1) in [:estimated, :policy_zero]))
    estimated = Enum.filter(policy, &(part(&1) == :estimated))

    %{
      requests: total(groups, :requests),
      priced: total(priced, :requests),
      unpriced: total(unpriced, :requests),
      spend: sum(priced, :cost),
      baseline_priced: sum(priced, :baseline),
      saving: sum(priced, :saving),
      baseline_unpriced: sum(unpriced, :baseline),
      policy: total(policy, :requests),
      policy_zero: total(policy, :requests) - total(estimated, :requests),
      estimated: total(estimated, :requests),
      estimated_spend: sum(estimated, :cost),
      baseline_policy: sum(policy, :baseline),
      split:
        groups
        |> Enum.group_by(&split_label/1)
        |> Enum.map(fn {label, rows} ->
          %{label: label, unpriced: hd(rows).unpriced, requests: total(rows, :requests)}
        end)
        |> Enum.sort_by(&{&1.unpriced, -&1.requests})
    }
  end

  defp part(group),
    do:
      CostParts.part(%{
        unpriced: group.unpriced,
        cost_usd: group.cost,
        cost_basis: group.basis,
        cost_provenance: group.provenance
      })

  defp total(rows, field), do: Enum.reduce(rows, 0, &(&2 + (Map.fetch!(&1, field) || 0)))

  defp sum(rows, field) do
    case Enum.reject(Enum.map(rows, &Map.fetch!(&1, field)), &is_nil/1) do
      [] -> nil
      values -> Enum.reduce(values, &Decimal.add/2)
    end
  end

  defp split_label(%{unpriced: false, basis: "policy_zero"}), do: "$0.00 by policy"

  defp split_label(%{unpriced: false, basis: "estimated_api_equivalent"}),
    do: "estimated · API equivalent"

  defp split_label(%{unpriced: false, provenance: "local_default"}),
    do: "$0.00 local default · before the pricing policy"

  defp split_label(%{unpriced: false, basis: "conditional_tariff"}), do: "route price"
  defp split_label(%{unpriced: false, basis: "amortized_observed"}), do: "hardware"
  defp split_label(%{unpriced: false, basis: "system_one_declared"}), do: "judge rates"
  defp split_label(%{unpriced: false}), do: "price table"
  defp split_label(%{basis: "tariff_missing"}), do: "unpriced · route price missing"

  defp split_label(%{basis: "subscription_unallocated"}),
    do: "unpriced · subscription, no per-request cost"

  defp split_label(%{basis: "non_token_coverage_unknown"}), do: "unpriced · tokens only"
  defp split_label(%{basis: "catalog_partial"}), do: "partial · a fee not metered"
  defp split_label(%{basis: "catalog_mode_unpriced"}), do: "unpriced · nonstandard billed mode"
  defp split_label(%{basis: "local_price_undeclared"}), do: "unpriced · no local token rate"
  defp split_label(%{basis: nil}), do: "unpriced · no rate or usage incomplete"
  defp split_label(%{basis: basis}), do: "unpriced · " <> String.replace(basis, "_", " ")

  # ── The facts a request would carry ────────────────────────────────────

  defp candidates(target, :by_name), do: [target]

  defp candidates(target, {:profile, name}) do
    case Enum.find(profiles(), &(&1.name == name)) do
      %{targets: targets} -> if target in targets, do: targets, else: [target]
      nil -> [target]
    end
  end

  # The decision a request reaching `target` carries at settlement: the
  # economics `Tariffs.capture/3` would capture for these candidates, and the
  # subscription basis dispatch records for a subscription backend.
  defp facts(target, candidates) do
    decision =
      %RoutingDecision{candidates: candidates, selected: target, feature_values: %{}}
      |> Tariffs.capture(%{}, nil)

    features =
      case Registry.backend(target.backend) do
        {:ok, %{subscription: config}} when is_map(config) ->
          Map.put(decision.feature_values, :subscription_cost_basis, :subscription)

        {:ok, %{codex_account_id: id}} when is_binary(id) ->
          Map.put(decision.feature_values, :codex_cost_basis, :subscription)

        _ ->
          decision.feature_values
      end

    %{
      backend_id: target.backend,
      resolved_model: target.model,
      egress_path: nil,
      routing_decision: %{decision | feature_values: features}
    }
  end

  defp describe(target, path, {:route_tariff, economics}) do
    case economics["tariffs"][key(target)] do
      nil ->
        %{
          path: path,
          kind: :tariff_missing,
          label: "Route price expected, none declared",
          detail:
            "Another model in this profile has a route price, so the profile's requests are " <>
              "priced by route prices. This route has none, so they settle unpriced: route price missing.",
          tariff: nil
        }

      %{"coverage" => "request"} = tariff ->
        %{
          path: path,
          kind: :route_tariff,
          label: "Route price",
          detail: "Priced at the reviewed route price below, as a whole request.",
          tariff: tariff
        }

      tariff ->
        %{
          path: path,
          kind: :route_tariff_tokens,
          label: "Route price · tokens only",
          detail:
            "Records a token cost but no request total, so these requests count as unpriced.",
          tariff: tariff
        }
    end
  end

  defp describe(_target, path, :subscription) do
    policy = UndeclaredPrice.policy(:subscription)

    %{
      path: path,
      kind: :subscription,
      label: "Subscription",
      detail:
        "Served under a subscription. By the subscription pricing policy, its requests are " <>
          UndeclaredPrice.describe(:subscription, policy) <> ".",
      tariff: nil
    }
  end

  defp describe(_target, path, {:hardware, _model}),
    do: %{
      path: path,
      kind: :hardware,
      label: "Hardware · amortized",
      detail:
        "Priced from the declared hardware cost at observed utilization. Unpriced until there " <>
          "is enough utilization to divide by.",
      tariff: nil
    }

  defp describe(target, path, :price_table) do
    if Basis.local_tokens?(target.backend),
      do: describe_local(target, path, UndeclaredPrice.policy(:local)),
      else: describe_table(target, path)
  end

  defp describe(_target, path, choice),
    do: %{
      path: path,
      kind: Basis.tag(choice),
      label: choice |> Basis.tag() |> to_string() |> String.replace("_", " "),
      detail: "",
      tariff: nil
    }

  # A local route prices at the rates its operator declared; for a meter
  # with none, the local pricing policy answers (ADR-0300).
  defp describe_local(target, path, policy) do
    now = DateTime.utc_now()

    declared? =
      Enum.all?(
        ~w(input output),
        &match?({:ok, _}, Table.local_rate(target.model, &1, now, target.backend))
      )

    priced? =
      Enum.all?(
        ~w(input output),
        &match?(
          {:ok, _},
          UndeclaredPrice.local_rate(target.model, &1, now, target.backend, policy)
        )
      )

    {kind, label, detail} =
      cond do
        declared? ->
          {:price_table, "Local token rates",
           "Priced at the local token rates you declared. Include electricity and hardware " <>
             "depreciation in them to count those."}

        priced? and policy == :zero ->
          {:price_table, "Local tokens · $0.00 by policy",
           "No token rate is declared, so the local pricing policy settles its requests at " <>
             "$0.00. Savings counts them on their own row. Declare a rate, or change the " <>
             "policy in Model Pricing."}

        priced? ->
          {:price_table, "Local tokens · estimated API spend",
           "No token rate is declared, so its requests are estimated at the API catalogue " <>
             "rate for this model and labelled estimated. Declare a rate, or change the " <>
             "policy in Model Pricing."}

        policy == :api_equivalent ->
          {:price_table_unpriced, "Local tokens · no rate",
           "No token rate is declared and no API catalogue listing prices this model, so its " <>
             "requests settle unpriced, never $0.00. Declare a rate, $0 included."}

        true ->
          {:price_table_unpriced, "Local tokens · no rate",
           "No token rate is declared, so by the local pricing policy its requests settle " <>
             "unpriced, never $0.00. Declare a rate, $0 included, or change the policy in " <>
             "Model Pricing."}
      end

    %{path: path, kind: kind, label: label, detail: detail, tariff: nil}
  end

  defp describe_table(target, path) do
    if priced_now?(target) do
      %{
        path: path,
        kind: :price_table,
        label: "Price table",
        detail:
          "The rates below. Priced when every meter the request uses has a rate." <>
            catalogue_note(target),
        tariff: nil
      }
    else
      %{
        path: path,
        kind: :price_table_unpriced,
        label: "Price table · no rate",
        detail:
          "Refresh provider pricing loads no rate for it: #{catalogue_reason(target)}. " <>
            "Its requests settle unpriced until an override or a route price prices it.",
        tariff: nil
      }
    end
  end

  @doc "Why the provider catalogue gives a route no flat rate, as a clause."
  @spec catalogue_reason(target()) :: String.t()
  def catalogue_reason(target) do
    case catalogue_standard(target) do
      {:error, reason} -> CatalogRates.explain(reason)
      {:ok, _standard} -> "its catalogue rates are not loaded yet; run it"
    end
  end

  # What the catalogue's standard request leaves out for this route
  # (ADR-0277): the fees it meters, the fees it cannot, and the billed modes
  # whose requests settle unpriced. Empty for a route outside the catalogue.
  defp catalogue_note(target) do
    case catalogue_standard(target) do
      {:ok, %{rates: rates, set_aside: set_aside}} ->
        fees = for {:fee, _} = fee <- set_aside, do: CatalogRates.set_aside_label(fee)
        modes = for {:mode, _, _} = mode <- set_aside, do: CatalogRates.set_aside_label(mode)

        [
          if(Map.has_key?(rates, "web_search"), do: " Web search is metered per search."),
          if(fees != [],
            do:
              " Not metered: #{Enum.join(fees, ", ")}; a request that uses one records a " <>
                "floor, not a total."
          ),
          if(modes != [],
            do:
              " Not priced by these rows: #{Enum.join(modes, ", ")}; a request in that mode " <>
                "settles unpriced unless a route price prices it."
          )
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join()

      {:error, _reason} ->
        ""
    end
  end

  defp catalogue_standard(target) do
    with {:ok, backend} <- Registry.backend(target.backend),
         provider when not is_nil(provider) <- Backend.logical_provider(backend),
         {:ok, model} <- LLMDB.model(provider, target.model) do
      CatalogRates.standard(model)
    else
      _ -> {:error, :unknown_catalog_model}
    end
  end

  defp policy_rate(target, meter, at) do
    case UndeclaredPrice.local_rate(target.model, meter, at, target.backend) do
      {:ok, rate} ->
        %{
          meter: meter,
          rate: rate.usd_per_million,
          provenance: rate.provenance,
          source_ref:
            if(rate.provenance == UndeclaredPrice.zero_basis(),
              do: "Local pricing policy: $0.00",
              else: "Local pricing policy: API catalogue estimate"
            ),
          scope: :provider,
          pattern: target.model,
          since: nil,
          row_id: rate.row_id,
          outranked: []
        }

      :unpriced ->
        %{meter: meter, rate: nil, outranked: []}
    end
  end

  defp priced_now?(target) do
    now = DateTime.utc_now()

    Enum.all?(~w(input output), fn meter ->
      match?({:ok, _}, Table.resolve(target.model, meter, now, target.backend))
    end)
  end

  defp target(%{backend: backend, model: model}), do: %{backend: backend, model: model}
end
