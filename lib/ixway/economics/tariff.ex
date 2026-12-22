defmodule Ixway.Economics.Tariff do
  @moduledoc """
  Versioned conditional token tariffs. This pure evaluator is shared by quotes
  and settlement. Conditions refer to total prompt tokens (including cache),
  never the uncached input meter. Overlapping components are refused, not added.
  Marginal components charge only the intersection of their input interval;
  marginal cache/output tariffs require a richer allocation model and decline.
  Unknown components, modes and incomplete usage cannot produce a request total.
  """
  alias Ixway.Economics.SharedPricing
  alias Ixway.Routing.Intelligence.Config

  @meters ~w(input output cache_read cache_write cache_write_5m cache_write_1h)
  @conditions ~w(input_tokens_gt input_tokens_lte service_tier api region)
  @fields ~w(currency source effective_from effective_to coverage components bounds catalog evaluator upstream_pricing pricing_context pricing_metadata)

  @doc """
  Pricing semantics bound into quotes. Bump whenever evaluation or coverage rules change.

  `-5`: custom tariffs refuse sampling iterations and incomplete billing evidence,
  matching the shared evaluator instead of pricing only top-level message usage.

  `-4` (ADR-0277): the price table gained the `web_search` meter and
  settlement's billed-mode guard and partial coverage. Price-table
  settlements record it in `cost_breakdown.pricing_version`.
  """
  @spec version() :: String.t()
  def version, do: "ixway-token-tariff-5/" <> SharedPricing.version()

  @doc "Validates the route price, effective dates and evaluator before fingerprinting the revision."
  @spec normalize(value :: term()) :: {:ok, map()} | {:error, String.t()}
  def normalize(value) when is_map(value) do
    with true <- Map.keys(value) -- @fields == [],
         true <- value["currency"] == "USD",
         true <- text?(value["source"], 512),
         true <- value["coverage"] in ~w(tokens request),
         true <- is_binary(value["effective_from"]),
         {:ok, from, 0} <- DateTime.from_iso8601(value["effective_from"] || ""),
         true <- end_time?(value["effective_to"], from),
         true <- bounds?(value["bounds"]),
         true <- catalog?(value["catalog"]),
         true <- evaluator?(value) do
      normalized = Map.put(value, "effective_to", value["effective_to"])
      {:ok, Map.put(normalized, "revision", Config.fingerprint(normalized))}
    else
      _ ->
        {:error,
         "Invalid route price: supply USD, source, effective dates, coverage and explicit conditional components"}
    end
  end

  def normalize(_), do: {:error, "A route price must be an object"}

  defp evaluator?(%{"evaluator" => "req_llm"} = value), do: SharedPricing.valid?(value)

  defp evaluator?(%{"components" => components} = value) when is_list(components) do
    value["evaluator"] == nil and
      not Enum.any?(
        ~w(upstream_pricing pricing_context pricing_metadata),
        &Map.has_key?(value, &1)
      ) and
      length(components) in 2..64 and Enum.all?(components, &component?/1) and
      length(Enum.uniq_by(components, & &1["id"])) == length(components)
  end

  defp evaluator?(_), do: false

  @doc "Includes the opening instant and excludes the optional closing instant."
  @spec active?(tariff :: map(), now :: DateTime.t()) :: boolean()
  def active?(tariff, now) do
    {:ok, from, _} = DateTime.from_iso8601(tariff["effective_from"])
    DateTime.compare(now, from) != :lt and before_end?(tariff["effective_to"], now)
  end

  @doc "Evaluates provider usage under the selected terms, preserving unknown charges when evidence is incomplete."
  @spec cost(tariff :: map(), usage :: map() | nil, terms :: map()) :: map()
  def cost(%{"evaluator" => "req_llm"} = tariff, usage, terms),
    do: SharedPricing.cost(tariff, usage, terms, version())

  def cost(tariff, %{"billing_iterations" => _}, _terms),
    do: unknown("sampling_iteration_tariff_unqualified", tariff)

  def cost(tariff, %{"billing_usage_complete" => false}, _terms),
    do: unknown("incomplete_usage", tariff)

  def cost(tariff, usage, terms) when is_map(usage) do
    with true <- usage["usage_complete"] == true,
         {:ok, meters, total_input} <- meters(usage),
         {:ok, lines} <- price_meters(tariff, meters, Map.put(terms, "input_tokens", total_input)) do
      total = Enum.reduce(lines, Decimal.new(0), &Decimal.add(&2, &1.usd))
      complete = tariff["coverage"] == "request" and Map.get(terms, "request_coverage", true)

      %{
        cost_usd: if(complete, do: total),
        provenance: if(complete, do: "tariff"),
        unpriced: not complete,
        line_items: lines,
        row_ids: [],
        basis: "conditional_tariff",
        breakdown: %{
          "tariff_revision" => tariff["revision"],
          "pricing_version" => version(),
          "currency" => tariff["currency"],
          "coverage" => tariff["coverage"],
          "token_cost_usd" => Decimal.to_string(total, :normal),
          "reason" => if(complete, do: nil, else: "non_token_coverage_unknown")
        }
      }
    else
      {:error, reason} -> unknown(reason, tariff)
      _ -> unknown("incomplete_usage", tariff)
    end
  end

  def cost(tariff, _, _), do: unknown("incomplete_usage", tariff)

  @doc "Prices assumed input and output counts for planning."
  @spec estimate(
          tariff :: map(),
          input :: non_neg_integer(),
          output :: non_neg_integer(),
          terms :: map()
        ) :: map()
  def estimate(tariff, input, output, terms),
    do:
      cost(
        tariff,
        %{
          "input_tokens" => input,
          "output_tokens" => output,
          "cache_read_tokens" => 0,
          "cache_write_tokens" => 0,
          "input_includes_cached" => false,
          "usage_complete" => true
        },
        terms
      )

  @doc "A provider/operator-declared per-attempt ceiling; no byte estimate is a bound."
  @spec upper_bound(tariff :: map(), output_cap :: term(), terms :: map()) ::
          {:ok, Decimal.t()} | {:error, atom()}
  def upper_bound(_, _, %{"request_coverage" => false}), do: {:error, :bound_unavailable}

  def upper_bound(%{"evaluator" => "req_llm"}, _, _), do: {:error, :bound_unavailable}

  def upper_bound(%{"coverage" => "request", "bounds" => %{} = bounds} = tariff, output, terms)
      when is_integer(output) and output > 0 do
    with true <- output <= bounds["output_tokens"],
         :ok <- complete_domain(tariff, bounds["input_tokens"], terms) do
      components = Enum.filter(tariff["components"], &mode_matches?(&1["when"] || %{}, terms))
      input_rates = for c <- components, c["meter"] != "output", do: unit_rate(c)
      output_rates = for c <- components, c["meter"] == "output", do: unit_rate(c)
      input_rate = Enum.max(input_rates, Decimal)
      output_rate = Enum.max(output_rates, Decimal)

      {:ok,
       Decimal.add(
         Decimal.mult(input_rate, bounds["input_tokens"]),
         Decimal.mult(output_rate, output)
       )}
    else
      _ -> {:error, :bound_unavailable}
    end
  end

  def upper_bound(_, _, _), do: {:error, :bound_unavailable}

  defp complete_domain(tariff, maximum, terms) do
    boundaries =
      tariff["components"]
      |> Enum.flat_map(fn c ->
        w = c["when"] || %{}
        [w["input_tokens_gt"], w["input_tokens_lte"]]
      end)
      |> Enum.filter(&is_integer/1)

    points = [0, maximum | Enum.flat_map(boundaries, &[&1, &1 + 1])]

    valid =
      points
      |> Enum.filter(&(&1 >= 0 and &1 <= maximum))
      |> Enum.uniq()
      |> Enum.all?(fn n ->
        ctx = Map.put(terms, "input_tokens", n)

        Enum.all?(
          ~w(input output cache_read cache_write cache_write_5m cache_write_1h),
          fn meter ->
            match?({:ok, _}, price_meter(tariff, meter, max(n, 1), ctx))
          end
        )
      end)

    if valid, do: :ok, else: {:error, :incomplete_domain}
  end

  defp price_meters(tariff, meters, terms) do
    Enum.reduce_while(meters, {:ok, []}, fn
      {_meter, 0}, acc ->
        {:cont, acc}

      {meter, count}, {:ok, lines} ->
        case price_meter(tariff, meter, count, terms) do
          {:ok, items} -> {:cont, {:ok, lines ++ items}}
          error -> {:halt, error}
        end
    end)
  end

  defp price_meter(tariff, meter, count, terms) do
    unresolved =
      Enum.any?(tariff["components"], fn c ->
        c["meter"] == meter and
          (c["charge_scope"] == "marginal" or token_matches?(c["when"] || %{}, terms)) and
          mode_status(c["when"] || %{}, terms) == :unknown
      end)

    if unresolved,
      do: {:error, "billing_context_unknown"},
      else: resolved_meter(tariff, meter, count, terms)
  end

  defp resolved_meter(tariff, meter, count, terms) do
    all =
      Enum.filter(
        tariff["components"],
        &component_applies?(&1, meter, terms)
      )

    full =
      Enum.filter(
        all,
        &full_applies?(&1, terms)
      )

    marginal = Enum.filter(all, &(&1["charge_scope"] == "marginal"))

    case {full, marginal} do
      {[component], []} ->
        {:ok, [line(component, count)]}

      {[], [_ | _]} when meter == "input" ->
        if count == terms["input_tokens"],
          do: marginal_lines(marginal, count),
          else: {:error, "marginal_cache_allocation_unknown"}

      {[], []} ->
        {:error, "missing_#{meter}_rate"}

      _ ->
        {:error, "ambiguous_or_unsupported_#{meter}_rate"}
    end
  end

  defp component_applies?(component, meter, terms),
    do: component["meter"] == meter and mode_matches?(component["when"] || %{}, terms)

  defp full_applies?(component, terms),
    do:
      component["charge_scope"] == "full_request" and
        token_matches?(component["when"] || %{}, terms)

  defp marginal_lines(components, count) do
    sorted = Enum.sort_by(components, &(get_in(&1, ["when", "input_tokens_gt"]) || 0))

    Enum.reduce_while(sorted, {:ok, 0, []}, &marginal_step(&1, &2, count))
    |> case do
      {:ok, ^count, lines} -> {:ok, lines}
      _ -> {:error, "marginal_gap_or_overlap"}
    end
  end

  defp marginal_step(c, {:ok, covered, lines}, count) do
    low = get_in(c, ["when", "input_tokens_gt"]) || 0
    high = min(get_in(c, ["when", "input_tokens_lte"]) || count, count)

    cond do
      low < covered and high > low -> {:halt, {:error, "marginal_gap_or_overlap"}}
      covered == count -> {:cont, {:ok, covered, lines}}
      low != covered -> {:halt, {:error, "marginal_gap_or_overlap"}}
      high <= low -> {:cont, {:ok, covered, lines}}
      true -> {:cont, {:ok, high, lines ++ [line(c, high - low)]}}
    end
  end

  defp line(c, count) do
    rate = Decimal.mult(unit_rate(c), 1_000_000)

    %{
      usage_type: c["meter"],
      tokens: count,
      usd_per_million: rate,
      usd: Decimal.mult(unit_rate(c), count),
      provenance: "tariff",
      row_id: nil,
      component_id: c["id"]
    }
  end

  defp unit_rate(c), do: Decimal.div(Decimal.new(c["rate"]), c["per"])

  defp meters(u) do
    input = u["input_tokens"]
    output = u["output_tokens"]
    read = u["cache_read_tokens"] || 0
    short = u["cache_write_5m_tokens"] || 0
    long = u["cache_write_1h_tokens"] || 0
    write = u["cache_write_tokens"] || 0
    counts = [input, output, read, short, long, write]

    with true <- Enum.all?(counts, &(is_integer(&1) and &1 >= 0)),
         true <- short + long == 0 or write in [0, short + long] do
      normalize_meters(input, output, read, short, long, write, u["input_includes_cached"])
    else
      _ -> {:error, "ambiguous_usage"}
    end
  end

  defp normalize_meters(input, output, read, short, long, write, includes_cached) do
    write = if short + long > 0, do: 0, else: write
    cached = read + short + long + write
    uncached = if includes_cached == true, do: input - cached, else: input

    if uncached >= 0 and (cached == 0 or is_boolean(includes_cached)) do
      {:ok, Enum.zip(@meters, [uncached, output, read, write, short, long]), uncached + cached}
    else
      {:error, "ambiguous_usage"}
    end
  end

  defp component?(c) when not is_map(c), do: false

  defp component?(c) when is_map(c) do
    w = c["when"] || %{}

    component_identity?(c) and valid_conditions?(w) and
      c["charge_scope"] in ~w(full_request marginal) and
      (c["charge_scope"] == "full_request" or c["meter"] == "input")
  end

  defp component_identity?(c) do
    Map.keys(c) -- ~w(id meter rate per when charge_scope) == [] and text?(c["id"], 128) and
      c["meter"] in @meters and rate?(c["rate"]) and is_integer(c["per"]) and c["per"] > 0
  end

  defp valid_conditions?(w) when is_map(w) do
    Map.keys(w) -- @conditions == [] and Enum.all?(w, &condition?/1) and
      (w["input_tokens_lte"] || 9_999_999_999) > (w["input_tokens_gt"] || -1)
  end

  defp valid_conditions?(_), do: false

  defp condition?({k, v}) when k in ~w(input_tokens_gt input_tokens_lte),
    do: is_integer(v) and v >= 0

  defp condition?({_k, v}), do: text?(v, 128)

  defp mode_matches?(w, terms), do: mode_status(w, terms) == :match

  defp mode_status(w, terms) do
    w
    |> Map.drop(~w(input_tokens_gt input_tokens_lte))
    |> Enum.reduce_while(:match, fn {k, v}, state ->
      case terms[k] do
        nil -> {:cont, :unknown}
        ^v -> {:cont, state}
        _ -> {:halt, :excluded}
      end
    end)
  end

  defp token_matches?(w, terms),
    do:
      terms["input_tokens"] > (w["input_tokens_gt"] || -1) and
        (is_nil(w["input_tokens_lte"]) or terms["input_tokens"] <= w["input_tokens_lte"])

  defp rate?(v) when is_binary(v) and byte_size(v) <= 32 do
    case Decimal.parse(v) do
      {%Decimal{coef: coef, exp: exp} = d, ""} when is_integer(coef) and exp in -18..18 ->
        Decimal.compare(d, 0) != :lt and Decimal.compare(d, 1_000_000_000) != :gt

      _ ->
        false
    end
  end

  defp rate?(_), do: false
  defp bounds?(nil), do: true

  defp bounds?(%{"input_tokens" => i, "output_tokens" => o, "source" => s} = b),
    do:
      map_size(b) == 3 and is_integer(i) and i in 1..10_000_000 and is_integer(o) and
        o in 1..1_000_000 and text?(s, 512)

  defp bounds?(_), do: false

  # Provenance is part of the immutable tariff revision and receipt snapshot.
  # A verification date is deliberately not an effective date.
  defp catalog?(nil), do: true

  defp catalog?(c) when is_map(c) do
    Map.keys(c) --
      ~w(adapter_version document_revision provider model sources_checked_at source_urls components) ==
      [] and
      catalog_identity?(c) and
      (is_nil(c["sources_checked_at"]) or text?(c["sources_checked_at"], 64)) and
      bounded_list?(c["source_urls"], 16, &text?(&1, 2048)) and
      bounded_list?(c["components"], 64, &annotation?/1)
  end

  defp catalog?(_), do: false

  defp catalog_identity?(c) do
    Enum.all?(
      [{"adapter_version", 32}, {"document_revision", 128}, {"provider", 128}, {"model", 256}],
      fn {field, limit} -> text?(c[field], limit) end
    )
  end

  defp bounded_list?(xs, max, check) when is_list(xs),
    do: length(xs) <= max and Enum.all?(xs, check)

  defp bounded_list?(_, _, _), do: false

  defp annotation?(c) when is_map(c),
    do:
      Map.keys(c) -- ~w(id source notes mode) == [] and text?(c["id"], 128) and
        Enum.all?(Map.drop(c, ["id"]), fn {_, v} -> is_nil(v) or text?(v, 2048) end)

  defp annotation?(_), do: false
  defp text?(v, max), do: is_binary(v) and byte_size(v) in 1..max
  defp end_time?(nil, _), do: true

  defp end_time?(v, from) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, to, 0} -> DateTime.compare(to, from) == :gt
      _ -> false
    end
  end

  defp end_time?(_, _), do: false
  defp before_end?(nil, _), do: true

  defp before_end?(v, now) do
    {:ok, to, _} = DateTime.from_iso8601(v)
    DateTime.compare(now, to) == :lt
  end

  defp unknown(reason, tariff),
    do: %{
      cost_usd: nil,
      provenance: nil,
      unpriced: true,
      line_items: [],
      row_ids: [],
      basis: "conditional_tariff",
      breakdown: %{
        "reason" => reason,
        "pricing_version" => version(),
        "tariff_revision" => tariff["revision"],
        "currency" => tariff["currency"]
      }
    }
end
