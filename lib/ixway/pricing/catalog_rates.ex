defmodule Ixway.Pricing.CatalogRates do
  @moduledoc """
  Reads a catalogue entry as the flat rows the price table can hold.

  A component document is authoritative: its missing rates never fall back to
  legacy `cost`. Legacy cost-only models retain their explicitly published
  token rates. No cache rate or TTL is inferred.

  `standard/1` is the seeder's reader (ADR-0277, amending ADR-0125 decision
  1). It loads the *standard request's* projection: unconditional USD token
  rates; cache writes whose only condition is `cache_ttl`; a one-hour write the
  catalogue states as a multiple of `token.input` in the same document; and one
  per-call `web_search` fee, as the `web_search` meter in USD per million calls.
  Multipliers on `token.*` conditioned only on a billed mode (batch, data
  residency, service tier, fast) are set aside, because settlement refuses a
  total for a request in that mode (`Ixway.Pricing.BilledMode`). Other tool and
  storage fees are set aside as unmetered. Anything else — length bands,
  unknown conditions, other currencies, exclusions — refuses the model.
  """
  @meters ~w(input output cache_read cache_write cache_write_5m cache_write_1h)
  @fields ~w(id kind unit rate per meter charge_scope mode source notes applies_when excludes_when multiplier derives_from applies_to)

  # The billed-mode keys a token-wide modifier may be conditioned on and still
  # leave the standard request's rates intact. `request_body` is admitted only
  # as `%{"speed" => _}` (Anthropic fast mode).
  @mode_keys ~w(api inference_geo service_tier regional_processing)

  @typedoc """
  What `standard/1` did not load: `{:fee, name}` is a fee the catalogue prices
  but no meter records; `{:mode, key, value}` is a billed mode whose modifier
  the rows do not carry.
  """
  @type set_aside :: {:fee, String.t()} | {:mode, String.t(), String.t()}

  @type standard :: %{
          rates: %{String.t() => Decimal.t()},
          set_aside: [set_aside()],
          derived: %{String.t() => String.t()}
        }

  @doc """
  The standard request's rates, the fees and modes set aside, and a note per
  meter whose rate the catalogue states as a derivation.
  """
  @spec standard(model :: map()) :: {:ok, standard()} | {:error, atom()}
  def standard(model) do
    model = stringify(model)

    case model["pricing"] do
      nil ->
        with {:ok, rates} <- prices(nil, model["cost"]),
             do: loaded(rates, [], %{})

      pricing ->
        with {:ok, standard} <- standard_document(pricing),
             :ok <- reviewed_metadata(model["extra"]),
             do: {:ok, standard}
    end
  end

  @typedoc """
  One side of a length-banded schedule: the standard request's projection
  (as `standard/1` reads it) for requests whose input tokens are at most
  (`:lte`) or above (`:gt`) the threshold.
  """
  @type band :: %{
          bound: :lte | :gt,
          rates: %{String.t() => Decimal.t()},
          set_aside: [set_aside()],
          derived: %{String.t() => String.t()}
        }

  @doc """
  A published reference schedule whose standard token rates are split at one
  input-token threshold, e.g. OpenAI's `≤ 272,000` and `> 272,000` bands that
  each price the full request.

  This is for display only. Neither the seeder nor settlement reads it: a band
  is not a flat rate the price table can hold, so `standard/1` still refuses
  these models with `:conditional_rates` and a settled total needs a route
  tariff (ADR-0277). Each band is read exactly as `standard/1` reads a flat
  document; any other condition, a banded modifier or a second threshold
  refuses with `standard/1`'s reason. `extra.pricing` is descriptive and is
  not read here, as the schedule shown is the standard tier's alone.
  """
  @spec bands(model :: map()) ::
          {:ok, %{threshold: pos_integer(), bands: [band()]}} | {:error, atom()}
  def bands(model) do
    model = stringify(model)

    with %{"currency" => "USD", "components" => cs} = pricing when is_list(cs) <-
           model["pricing"],
         {:ok, threshold} <- band_threshold(cs),
         {:ok, short} <- band(pricing, :lte, threshold),
         {:ok, long} <- band(pricing, :gt, threshold) do
      {:ok, %{threshold: threshold, bands: [short, long]}}
    else
      {:error, _} = error -> error
      _ -> {:error, :conditional_rates}
    end
  end

  # The single input-token threshold every banded token rate splits on, with
  # rates on both sides of it.
  defp band_threshold(components) do
    bounds =
      for %{"kind" => "token", "applies_when" => %{"input_tokens" => _} = when_} <- components,
          do: band_bound(when_)

    case Enum.uniq(bounds) |> Enum.sort() do
      [{:gt, n}, {:lte, n}] -> {:ok, n}
      _ -> {:error, :conditional_rates}
    end
  end

  defp band_bound(%{"input_tokens" => %{"lte" => n}} = when_)
       when map_size(when_) == 1 and is_integer(n) and n > 0,
       do: {:lte, n}

  defp band_bound(%{"input_tokens" => %{"gt" => n}} = when_)
       when map_size(when_) == 1 and is_integer(n) and n > 0,
       do: {:gt, n}

  defp band_bound(_when), do: :unsupported

  # One band as a flat document: its own token rates without their length
  # condition, the other band's token rates dropped, everything else as is.
  defp band(pricing, bound, threshold) do
    components =
      Enum.flat_map(pricing["components"], fn
        %{"kind" => "token", "applies_when" => %{"input_tokens" => _} = when_} = c ->
          if band_bound(when_) == {bound, threshold},
            do: [Map.delete(c, "applies_when")],
            else: []

        c ->
          [c]
      end)

    with {:ok, standard} <- standard_document(%{pricing | "components" => components}),
         do: {:ok, Map.put(standard, :bound, bound)}
  end

  # `extra.pricing` is descriptive: llm_db's own selector never reads it. A key
  # reviewed under ADR-0277 does not decide whether the
  # components are representable; any other key may describe a charge no
  # component encodes (a dynamic price, a discount, a premium), so it still
  # refuses the model. `long_context_premium` is admitted only as the
  # statement that there is none.
  defp reviewed_metadata(%{"pricing" => %{} = p}) do
    if Map.keys(p) -- ~w(source_urls sources_checked_at long_context_premium) == [] and
         p["long_context_premium"] in [nil, false],
       do: :ok,
       else: {:error, :unsupported_pricing_metadata}
  end

  defp reviewed_metadata(%{"pricing" => nil}), do: :ok
  defp reviewed_metadata(%{"pricing" => _}), do: {:error, :unsupported_pricing_metadata}
  defp reviewed_metadata(_), do: :ok

  defp standard_document(%{"currency" => currency}) when currency != "USD",
    do: {:error, :unsupported_currency}

  defp standard_document(%{"currency" => "USD", "components" => cs} = pricing)
       when is_list(cs) do
    cond do
      Map.keys(pricing) -- ~w(currency components merge excluded_cost_components) != [] ->
        {:error, :unsupported_pricing_metadata}

      pricing["excluded_cost_components"] not in [nil, []] ->
        {:error, :excluded_cost_components}

      not Enum.all?(cs, &is_map/1) ->
        {:error, :incomplete_pricing}

      true ->
        project(cs)
    end
  end

  defp standard_document(_), do: {:error, :incomplete_pricing}

  defp project(components) do
    acc = %{rates: %{}, set_aside: [], derived: %{}, pending: []}

    with {:ok, acc} <- reduce_ok(components, acc, &classify/2),
         {:ok, acc} <- reduce_ok(Enum.reverse(acc.pending), acc, &derive(&1, &2, components)) do
      loaded(acc.rates, Enum.reverse(acc.set_aside), acc.derived)
    end
  end

  defp loaded(rates, set_aside, derived) do
    if Enum.any?(Map.keys(rates), &(&1 in @meters)),
      do: {:ok, %{rates: rates, set_aside: Enum.uniq(set_aside), derived: derived}},
      else: {:error, :missing_rates}
  end

  defp reduce_ok(list, acc, fun) do
    Enum.reduce_while(list, {:ok, acc}, fn item, {:ok, acc} ->
      case fun.(item, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        error -> {:halt, error}
      end
    end)
  end

  defp classify(%{"kind" => "token"} = c, acc) do
    cond do
      not token_component?(c) -> {:error, :unsupported_component}
      c["excludes_when"] not in [nil, %{}] -> {:error, :conditional_rates}
      c["charge_scope"] not in [nil, "full_request"] -> {:error, :unsupported_charge_scope}
      c["mode"] not in [nil, "standard"] -> {:error, :unsupported_mode}
      true -> token(c, ttl(c["applies_when"]), acc)
    end
  end

  defp classify(%{"kind" => kind} = c, acc) when kind in ~w(tool storage) do
    cond do
      Map.keys(c) -- (@fields ++ ["tool"]) != [] -> {:error, :unsupported_component}
      modified?(c) -> {:error, :unsupported_component}
      conditional?(c) -> {:error, :conditional_rates}
      web_search?(c) -> put_rate(acc, "web_search", c)
      true -> {:ok, %{acc | set_aside: [{:fee, fee_name(c)} | acc.set_aside]}}
    end
  end

  defp classify(%{"kind" => "other"} = c, acc) do
    cond do
      Map.keys(c) -- @fields != [] ->
        {:error, :unsupported_component}

      c["charge_scope"] not in [nil, "full_request"] and not banded?(c) ->
        {:error, :unsupported_charge_scope}

      banded?(c) ->
        {:error, :conditional_rates}

      mode_modifier?(c) ->
        {:ok, %{acc | set_aside: Enum.reverse(modes(c)) ++ acc.set_aside}}

      conditional?(c) ->
        {:error, :conditional_rates}

      true ->
        {:error, :unsupported_component}
    end
  end

  defp classify(_c, _acc), do: {:error, :unsupported_component}

  # A plain token rate, or a cache write conditioned only on its lifetime.
  defp token(c, :none, acc) do
    if modified?(c), do: {:error, :derived_or_modified_rates}, else: token_rate(c, acc)
  end

  defp token(c, {:ttl, ttl}, acc) do
    case meter(c) do
      {:ok, "cache_write"} -> cache_write(c, "cache_write_" <> ttl, acc)
      {:ok, _other} -> {:error, :conditional_rates}
      error -> error
    end
  end

  defp token(_c, :conditional, _acc), do: {:error, :conditional_rates}

  defp cache_write(c, meter, acc) do
    cond do
      c["derives_from"] != nil -> {:ok, %{acc | pending: [{meter, c} | acc.pending]}}
      modified?(c) -> {:error, :derived_or_modified_rates}
      true -> put_rate(acc, meter, c)
    end
  end

  defp token_rate(c, acc) do
    with {:ok, meter} <- meter(c), do: put_rate(acc, meter, c)
  end

  defp put_rate(acc, meter, c) do
    with false <- Map.has_key?(acc.rates, meter),
         {:ok, rate} <- per_million(c) do
      {:ok, %{acc | rates: Map.put(acc.rates, meter, rate)}}
    else
      true -> {:error, :ambiguous_meter}
      error -> error
    end
  end

  # The catalogue's own formula, e.g. `token.cache_write.1h = 2 × token.input`:
  # admissible only against an unconditional input rate in the same document,
  # and only as a plain numeric multiple.
  defp derive({meter, c}, acc, components) do
    with "token.input" <- c["derives_from"],
         nil <- c["rate"],
         true <- c["applies_to"] in [nil, []],
         multiplier when is_number(multiplier) and multiplier > 0 <- c["multiplier"],
         [base] <- Enum.filter(components, &(&1["id"] == "token.input")),
         {:ok, "input"} <- meter(base),
         :none <- ttl(base["applies_when"]),
         false <- modified?(base),
         {:ok, rate} <- Map.fetch(acc.rates, "input"),
         false <- Map.has_key?(acc.rates, meter) do
      multiplier = decimal!(multiplier)

      {:ok,
       %{
         acc
         | rates: Map.put(acc.rates, meter, Decimal.mult(rate, multiplier)),
           derived:
             Map.put(
               acc.derived,
               meter,
               "derived ×#{Decimal.to_string(multiplier, :normal)} token.input (catalogue)"
             )
       }}
    else
      true -> {:error, :ambiguous_meter}
      _ -> {:error, :derived_or_modified_rates}
    end
  end

  defp ttl(when_) when when_ in [nil, %{}], do: :none

  defp ttl(%{"cache_ttl" => ttl} = when_) when map_size(when_) == 1 and ttl in ~w(5m 1h),
    do: {:ttl, ttl}

  defp ttl(_), do: :conditional

  defp conditional?(c),
    do: c["applies_when"] not in [nil, %{}] or c["excludes_when"] not in [nil, %{}]

  defp web_search?(c), do: c["tool"] == "web_search" and c["unit"] == "call"

  defp fee_name(%{"tool" => tool}) when is_binary(tool), do: tool
  defp fee_name(%{"kind" => "storage", "id" => "storage." <> name}), do: name <> "_storage"
  defp fee_name(%{"id" => "tool." <> name}), do: name
  defp fee_name(%{"id" => id}) when is_binary(id), do: id
  defp fee_name(_), do: "unnamed fee"

  defp banded?(c) do
    Enum.any?(
      [c["applies_when"], c["excludes_when"]],
      &(is_map(&1) and Map.has_key?(&1, "input_tokens"))
    )
  end

  defp mode_modifier?(c) do
    is_number(c["multiplier"]) and c["applies_to"] == ["token.*"] and c["derives_from"] == nil and
      c["rate"] == nil and mode_condition?(c["applies_when"]) and
      (c["excludes_when"] in [nil, %{}] or mode_condition?(c["excludes_when"]))
  end

  defp mode_condition?(%{} = when_) when map_size(when_) > 0 do
    Enum.all?(when_, fn
      {"request_body", %{"speed" => speed}} = _ ->
        scalar?(speed) and map_size(when_["request_body"]) == 1

      {key, value} ->
        key in @mode_keys and scalar?(value)
    end)
  end

  defp mode_condition?(_), do: false

  defp scalar?(value), do: is_binary(value) or is_boolean(value)

  defp modes(%{"applies_when" => when_}) do
    for {key, value} <- Enum.sort(when_) do
      case {key, value} do
        {"request_body", %{"speed" => speed}} -> {:mode, "speed", to_string(speed)}
        {key, value} -> {:mode, key, to_string(value)}
      end
    end
  end

  defp per_million(c) do
    with {:ok, rate} <- decimal(c["rate"]),
         per when is_integer(per) and per > 0 <- Map.get(c, "per") || 1_000_000 do
      {:ok, rate |> Decimal.mult(1_000_000) |> Decimal.div(per)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_rate}
    end
  end

  defp decimal!(value) do
    {:ok, decimal} = decimal(value)
    decimal
  end

  @doc "A set-aside fee or billed mode, as the Prices page and Route inspector name it."
  @spec set_aside_label(set_aside() | String.t()) :: String.t()
  def set_aside_label({:fee, name}), do: String.replace(name, "_", " ")
  def set_aside_label({:mode, "api", "batch"}), do: "Batch API"
  def set_aside_label({:mode, "inference_geo", "us"}), do: "US-only inference"
  def set_aside_label({:mode, "speed", "fast"}), do: "fast mode"
  def set_aside_label({:mode, "service_tier", tier}), do: "#{tier} service tier"
  def set_aside_label({:mode, "regional_processing", _}), do: "regional processing"

  def set_aside_label({:mode, key, value}),
    do: "#{String.replace(key, "_", " ")} #{String.replace(value, "_", " ")}"

  def set_aside_label(condition) when is_binary(condition) do
    case String.split(condition, ":", parts: 2) do
      [key, value] -> set_aside_label({:mode, key, value})
      [fee] -> set_aside_label({:fee, fee})
    end
  end

  @doc "A set-aside billed mode as the seed summary stores it: `key:value`."
  @spec condition_key(set_aside()) :: String.t()
  def condition_key({:mode, key, value}), do: key <> ":" <> value

  @doc """
  Extracts only token rates for an illustrative API-equivalent comparison.

  Explicit tool and storage components are omitted and must be disclosed as
  excluded fees. Unknown component kinds, modifiers and unsupported token
  conditions still refuse the model. The actual-cost seeder uses `rates/1`
  and continues to require a complete representable tariff.
  """
  @spec token_rates(model :: map()) :: {:ok, %{String.t() => Decimal.t()}} | {:error, atom()}
  def token_rates(model) do
    model = stringify(model)

    with :ok <- extra_metadata(model["extra"]),
         {:ok, rates} <- token_prices(model["pricing"], model["cost"]) do
      if map_size(rates) > 0, do: {:ok, rates}, else: {:error, :missing_rates}
    end
  end

  @doc """
  Why the catalogue cannot price a model, as the Route inspector and Prices
  say it: the clause after "Refresh provider pricing loads no rate for it:".
  """
  @spec explain(reason :: atom() | String.t()) :: String.t()
  def explain(reason) when is_binary(reason) do
    known = ~w(unsupported_component unsupported_pricing_metadata conditional_rates
               derived_or_modified_rates excluded_cost_components unsupported_currency
               missing_rates unsupported_meter ambiguous_meter unknown_catalog_model
               ambiguous_catalog_model)a

    explain(Enum.find(known, &(Atom.to_string(&1) == reason)))
  end

  def explain(:unsupported_component),
    do: "its catalogue entry lists a charge ixway cannot read as a rate or a fee"

  def explain(:unsupported_pricing_metadata),
    do: "its catalogue entry carries pricing terms ixway does not read"

  def explain(:conditional_rates), do: "its catalogue rates depend on conditions, such as length"
  def explain(:derived_or_modified_rates), do: "its catalogue rates are derived or modified"
  def explain(:excluded_cost_components), do: "its catalogue entry leaves some charges out"
  def explain(:unsupported_currency), do: "its catalogue prices are not in US dollars"
  def explain(:missing_rates), do: "the catalogue publishes no token rate for it"

  def explain(reason) when reason in [:unsupported_meter, :ambiguous_meter],
    do: "its catalogue meters do not map onto input, output and cache"

  def explain(:unknown_catalog_model), do: "the catalogue does not list it"
  def explain(:ambiguous_catalog_model), do: "the catalogue lists it more than once"
  def explain(_reason), do: "its catalogue entry cannot be read as flat token rates"

  defp token_prices(%{"components" => components} = pricing, _cost)
       when is_list(components) do
    {tokens, other} = Enum.split_with(components, &(is_map(&1) and &1["kind"] == "token"))

    if Enum.all?(other, &ignorable_non_token?/1) do
      prices(%{pricing | "components" => tokens}, nil)
    else
      {:error, :unsupported_component}
    end
  end

  defp token_prices(pricing, cost), do: prices(pricing, cost)

  defp ignorable_non_token?(%{"kind" => kind} = component)
       when kind in ~w(tool storage) do
    Map.keys(component) -- (@fields ++ ["tool"]) == [] and not modified?(component)
  end

  defp ignorable_non_token?(_), do: false

  defp extra_metadata(%{"pricing" => p}) when is_map(p) do
    if Map.keys(p) -- ~w(source_urls sources_checked_at) == [],
      do: :ok,
      else: {:error, :unsupported_pricing_metadata}
  end

  defp extra_metadata(%{"pricing" => nil}), do: :ok
  defp extra_metadata(%{"pricing" => _}), do: {:error, :unsupported_pricing_metadata}
  defp extra_metadata(_), do: :ok

  defp prices(nil, cost) when is_map(cost) do
    cost = Map.reject(cost, fn {_, v} -> is_nil(v) end)

    if Map.keys(cost) -- @meters == [],
      do: rates_from_cost(cost),
      else: {:error, :unsupported_meter}
  end

  defp prices(nil, _), do: {:error, :missing_rates}

  defp prices(%{"currency" => currency}, _) when currency != "USD",
    do: {:error, :unsupported_currency}

  defp prices(%{"currency" => "USD", "components" => cs} = pricing, _) when is_list(cs) do
    cond do
      Map.keys(pricing) -- ~w(currency components merge excluded_cost_components) != [] ->
        {:error, :unsupported_pricing_metadata}

      pricing["excluded_cost_components"] not in [nil, []] ->
        {:error, :excluded_cost_components}

      true ->
        Enum.reduce_while(cs, {:ok, %{}}, &component/2)
    end
  end

  defp prices(_, _), do: {:error, :incomplete_pricing}

  defp rates_from_cost(cost) do
    Enum.reduce_while(cost, {:ok, %{}}, fn {meter, rate}, {:ok, acc} ->
      case decimal(rate) do
        {:ok, rate} -> {:cont, {:ok, Map.put(acc, meter, rate)}}
        error -> {:halt, error}
      end
    end)
  end

  defp component(c, {:ok, acc}) when is_map(c) do
    with :ok <- unconditional(c),
         {:ok, meter} <- meter(c),
         false <- Map.has_key?(acc, meter),
         {:ok, rate} <- decimal(c["rate"]),
         per when is_integer(per) and per > 0 <- Map.get(c, "per") || 1_000_000 do
      rate = rate |> Decimal.mult(1_000_000) |> Decimal.div(per)
      {:cont, {:ok, Map.put(acc, meter, rate)}}
    else
      {:error, reason} -> {:halt, {:error, reason}}
      true -> {:halt, {:error, :ambiguous_meter}}
      _ -> {:halt, {:error, :invalid_rate}}
    end
  end

  defp component(_, _), do: {:halt, {:error, :incomplete_pricing}}

  defp unconditional(c) do
    cond do
      not token_component?(c) -> {:error, :unsupported_component}
      c["applies_when"] not in [nil, %{}] -> {:error, :conditional_rates}
      c["excludes_when"] not in [nil, %{}] -> {:error, :conditional_rates}
      modified?(c) -> {:error, :derived_or_modified_rates}
      c["charge_scope"] not in [nil, "full_request"] -> {:error, :unsupported_charge_scope}
      c["mode"] not in [nil, "standard"] -> {:error, :unsupported_mode}
      true -> :ok
    end
  end

  defp token_component?(c),
    do: Map.keys(c) -- @fields == [] and c["kind"] == "token" and c["unit"] == "token"

  defp modified?(c),
    do: c["multiplier"] != nil or c["derives_from"] != nil or c["applies_to"] not in [nil, []]

  defp meter(%{"meter" => meter}) when is_binary(meter) do
    meter = String.replace_suffix(meter, "_tokens", "")
    if meter in @meters, do: {:ok, meter}, else: {:error, :unsupported_meter}
  end

  defp meter(%{"id" => "token." <> meter}) when meter in @meters, do: {:ok, meter}
  defp meter(_), do: {:error, :unsupported_meter}

  defp decimal(rate) when is_integer(rate) and rate >= 0, do: {:ok, Decimal.new(rate)}
  defp decimal(rate) when is_float(rate) and rate >= 0, do: {:ok, Decimal.from_float(rate)}
  defp decimal(_), do: {:error, :invalid_rate}

  defp stringify(%_{} = struct), do: struct |> Map.from_struct() |> stringify()

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value
end
