defmodule Ixway.Admin.Operations.PricesOverride do
  @moduledoc """
  Price models the catalogue does not, or at the rate actually paid: override
  and negotiated rates in the price table.

  Tier 2. See `Ixway.Admin.Operation`.

  This is Settings › Model Pricing's Add override, through
  `Ixway.Pricing.Overrides`, the same path that page's review uses: it needs
  `configure_pricing` with assurance, is refused on an installation whose
  prices change only through approved proposals, and declares each rate with
  `Ixway.Pricing.Table.declare/2`, which closes the rate it replaces and logs
  a `"price"` change row (source `"mcp"`, linked to the plan). Nothing is
  re-priced: requests settled before approval keep their price.

  The fence is `Ixway.Pricing.Overrides.fence/1`: the rows in effect for
  each rate's pattern, meter and provider scope when the plan was described,
  so a rate someone changes before approval makes the plan stale.

  A rate may be scoped to a provider a `provider.add` earlier in the same
  plan adds (`describe/3` checks backends against the topology the plan
  will leave), which is how a harness prices a model the new provider serves
  that the catalogue has no rate for.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Access
  alias Ixway.Admin.Operations
  alias Ixway.Billing.Authority
  alias Ixway.Operator.Refusal
  alias Ixway.Pricing.{Overrides, PriceRow, Table}

  @max_rates 20
  @fields ~w(model meter usd_per_million backend kind source_ref)

  @impl true
  def kind, do: "prices.override"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Set override or negotiated rates (US dollars per 1M) for models the catalogue leaves " <>
        "unpriced or prices wrongly, optionally for one provider, including one added earlier " <>
        "in the same plan. Applies to requests settled after approval; history is never rewritten."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["rates"],
      "properties" => %{
        "rates" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => @max_rates,
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["model", "meter", "usd_per_million", "kind", "source_ref"],
            "properties" => %{
              "model" => %{
                "type" => "string",
                "description" => "Exact model ID, or a prefix ending in * (claude-*)."
              },
              "meter" => %{"type" => "string", "enum" => PriceRow.usage_types()},
              "usd_per_million" => %{
                "type" => ["number", "string"],
                "description" =>
                  "US dollars per 1M tokens (per 1M searches for web_search), zero or more."
              },
              "backend" => %{
                "type" => "string",
                "description" => "Backend ID the rate applies to. Omit for any provider."
              },
              "kind" => %{"type" => "string", "enum" => Overrides.provenances()},
              "source_ref" => %{
                "type" => "string",
                "description" =>
                  "Where the number came from: a contract, invoice, page or ticket."
              }
            }
          }
        }
      }
    }
  end

  @impl true
  def cast(%{"rates" => rates} = args) when is_list(rates) do
    cond do
      Map.keys(args) != ["rates"] ->
        {:error, "Pass only rates."}

      rates == [] or length(rates) > @max_rates ->
        {:error, "Name between 1 and #{@max_rates} rates."}

      true ->
        cast_rates(rates)
    end
  end

  def cast(_args),
    do:
      {:error,
       "Pass rates: a list of {model, meter, usd_per_million, kind, source_ref, backend?}."}

  defp cast_rates(rates) do
    rates
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {rate, index}, {:ok, acc} ->
      with {:ok, row} <- cast_rate(rate),
           :ok <- Overrides.once(row, acc) do
        {:cont, {:ok, [row | acc]}}
      else
        {:error, sentence} -> {:halt, {:error, "Rate #{index}: #{sentence}"}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, %{"rates" => rows |> Enum.reverse() |> Enum.map(&params/1)}}
      error -> error
    end
  end

  defp cast_rate(rate) when is_map(rate) do
    cond do
      Map.keys(rate) -- @fields != [] ->
        {:error, "pass only #{Enum.join(@fields, ", ")}."}

      Map.has_key?(rate, "backend") and not (is_binary(rate["backend"]) and rate["backend"] != "") ->
        {:error, "give backend as a backend ID, or leave it out for any provider."}

      true ->
        Overrides.row(row_attrs(rate))
    end
  end

  defp cast_rate(_rate), do: {:error, "give each rate as an object."}

  defp row_attrs(rate),
    do: %{
      pattern: rate["model"],
      usage_type: rate["meter"],
      usd_per_million: rate["usd_per_million"],
      provenance: rate["kind"],
      source_ref: rate["source_ref"],
      backend_id: rate["backend"]
    }

  defp params(row),
    do: %{
      "model" => row.pattern,
      "meter" => row.usage_type,
      "usd_per_million" => Decimal.to_string(row.usd_per_million, :normal),
      "kind" => row.provenance,
      "source_ref" => row.source_ref,
      "backend" => row.backend_id
    }

  defp rows(%{"rates" => rates}) do
    Enum.map(rates, fn rate ->
      {:ok, row} = Overrides.row(row_attrs(rate))
      row
    end)
  end

  @impl true
  def permitted?(scope, _params), do: Access.permitted_for?(scope, :configure_pricing, nil)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(_scope, params, prior) do
    rows = rows(params)
    backends = Overrides.backend_ids(Operations.planned_topology(prior))

    with :ok <- writable(),
         :ok <- each(rows, &Overrides.known_backend(&1, backends)),
         :ok <- each(rows, &not_planned(&1, planned_rates(prior))) do
      {:ok,
       %{
         label: if(length(rows) == 1, do: "Price override", else: "Price overrides"),
         target: Enum.map_join(rows, "; ", &target/1),
         before: Enum.map_join(rows, "; ", &"#{target(&1)}: #{Overrides.before_text(&1)}"),
         after: Enum.map_join(rows, "; ", &"#{target(&1)}: #{Overrides.rate_text(&1)}"),
         consequences: consequences(rows),
         fence: Overrides.fence(rows),
         egress: []
       }}
    end
  end

  defp writable do
    case Authority.legacy_write() do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "Prices cannot be overridden here: #{Refusal.sentence(reason)}."}
    end
  end

  defp each(rows, check) do
    Enum.find_value(rows, :ok, fn row ->
      case check.(row) do
        :ok -> nil
        error -> error
      end
    end)
  end

  # A second operation for the same pattern, meter and scope would find the
  # first's row in its fence at apply and refuse the plan as stale.
  defp not_planned(row, planned) do
    if Enum.any?(planned, &(Overrides.key(&1) == Overrides.key(row))),
      do:
        {:error,
         "An earlier prices.override in this plan already sets #{target(row)}; " <>
           "put those rates in one operation."},
      else: :ok
  end

  # Rates earlier `prices.override` operations of the same plan set.
  defp planned_rates(prior) do
    for %{"kind" => "prices.override", "params" => params} <- prior,
        row <- rows(params),
        do: row
  end

  defp target(row),
    do:
      "#{row.pattern} #{row.usage_type}" <>
        if(row.backend_id, do: " on #{row.backend_id}", else: "")

  # The shared sentences once for the plan, then each rate's own facts.
  defp consequences(rows),
    do:
      [Overrides.effect("the plan is approved"), Overrides.precedence()] ++
        Enum.flat_map(rows, &row_facts(&1, rows))

  defp row_facts(row, rows),
    do:
      Overrides.facts(row, %{
        label: target(row),
        replaces: Overrides.replaces(row),
        outranked_by: Overrides.outranked_by(row),
        missing: missing(row, rows)
      })

  # Input without output (or the reverse) for an exact model still leaves its
  # requests unpriced: a request is priced only when every meter it used has
  # a rate. The other meter counts as set when this plan sets it at the same
  # scope or for any provider, or the table already has one there.
  defp missing(%{usage_type: meter} = row, rows) when meter in ["input", "output"] do
    other = if meter == "input", do: "output", else: "input"

    planned? =
      Enum.any?(rows, fn sibling ->
        sibling.pattern == row.pattern and sibling.usage_type == other and
          sibling.backend_id in [nil, row.backend_id]
      end)

    if not planned? and not Overrides.wildcard?(row.pattern) and
         Table.provider_rate(row.pattern, other, DateTime.utc_now(), row.backend_id) == :unpriced,
       do: other
  end

  defp missing(_row, _rows), do: nil

  @impl true
  def apply(scope, params, fence) when is_map(fence) do
    rows = rows(params)

    case Overrides.declare(scope, rows, fence, source: "mcp") do
      {:ok, declared} ->
        {:ok,
         %{
           summary:
             "Declared #{length(declared)} #{noun(declared)}: #{Enum.map_join(rows, "; ", &target/1)}."
         }}

      {:error, :stale_revision} ->
        {:error,
         "A rate this plan sets changed in the price table after the plan was made; propose the plan again."}

      {:error, reason} ->
        {:error, "Prices were not overridden: #{Refusal.sentence(reason)}."}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  defp noun([_one]), do: "rate"
  defp noun(_many), do: "rates"
end
