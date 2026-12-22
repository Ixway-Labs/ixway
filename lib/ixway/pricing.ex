defmodule Ixway.Pricing do
  @moduledoc """
  Cost resolution over the effective-dated, provenance-tagged price table
  (docs/architecture.md#usage-pricing-and-evidence).

  The catalog (llm_db) is a *source that populates the table*, never a lookup
  the request path performs. Pricing runs in the ingest pipeline, off the hot
  path. `UNPRICED` is a first-class outcome — never a silent `$0`.

  ## Normalized usage

  Every consumer of usage in ixway speaks this shape (string keys — it
  round-trips through JSONB):

      %{
        "input_tokens" => integer | nil,
        "output_tokens" => integer | nil,
        "cache_read_tokens" => integer | nil,
        "cache_write_tokens" => integer | nil,
        "cache_write_5m_tokens" => integer | nil,
        "cache_write_1h_tokens" => integer | nil,
        "reasoning_tokens" => integer | nil,
        "web_search_requests" => integer | nil,
        "input_includes_cached" => boolean | nil,
        "usage_complete" => boolean
      }

  Anthropic compaction retains top-level/context counts here and in `usage_json`.
  `billing_iterations`, when present, holds separately normalized sampling usage;
  pricing sums those iterations instead of charging top-level usage again. Lines
  retain `iteration_index` and `iteration_type`. Malformed iteration evidence sets
  `billing_usage_complete: false`, preserving known lines without a total.

  `input_includes_cached` is the cached-input accounting discriminator:
  Anthropic's `input_tokens` excludes cached tokens, OpenAI's includes them.
  NULL is preserved as NULL — a missing count means unknown, never zero.
  `web_search_requests` is a fee count, not tokens: it prices on the
  `web_search` meter and is present only on the copy settlement prices
  (`Ixway.Pricing.BilledMode`), never on stored usage.
  `usage_complete` is optional for older/non-stream sources. Explicit false
  means observed counts cannot price the whole request, even when all are zero
  — the request is `unpriced` with no total and no provenance. It does *not*
  mean the request had no priceable components: a cancelled stream's prompt
  was sent and billed in full, so its line items are still resolved and
  recorded (ADR-0115). Read a total from `cost_usd`, never by summing line
  items.
  """

  alias Ixway.Pricing.{Iterations, Table}

  # Translated usage also retains ReqLLM billing completeness, reasoning
  # semantics and structured tool/image/storage meters for shared tariffs.
  @type usage :: %{
          optional(String.t()) => number() | boolean() | map() | list() | String.t() | nil
        }
  @type resolved_price :: %{
          usd_per_million: Decimal.t(),
          provenance: String.t(),
          row_id: binary() | nil
        }
  @type line_item :: %{
          usage_type: String.t(),
          tokens: non_neg_integer(),
          usd_per_million: Decimal.t(),
          usd: Decimal.t(),
          provenance: String.t(),
          row_id: binary() | nil
        }
  @type costing :: %{
          optional(:basis) => String.t() | nil,
          optional(:breakdown) => map() | nil,
          required(:cost_usd) => Decimal.t() | nil,
          required(:provenance) => String.t() | nil,
          required(:unpriced) => boolean(),
          required(:line_items) => [line_item()],
          required(:row_ids) => [binary()]
        }

  # `nil` when the request's model never resolved; that prices as nothing.
  @callback resolve(
              model :: String.t() | nil,
              usage_type :: String.t(),
              at :: DateTime.t(),
              backend_id :: String.t() | nil
            ) :: {:ok, resolved_price()} | :unpriced

  @usage_components [
    {"input", :uncached_input},
    {"output", "output_tokens"},
    {"cache_read", "cache_read_tokens"},
    {"cache_write", "cache_write_tokens"},
    {"cache_write_5m", "cache_write_5m_tokens"},
    {"cache_write_1h", "cache_write_1h_tokens"},
    # A per-call fee, not tokens (ADR-0277). Settlement supplies the count from
    # the provider's reported usage; nothing on the request path does.
    {"web_search", "web_search_requests"}
  ]

  @doc """
  Prices normalized usage for a model at a point in time.

  Components with zero or unknown token counts are skipped. If any component
  with a positive count has no price row in effect, the whole costing is
  `unpriced` — partial totals masquerading as totals are how spend dashboards
  lose trust.
  """
  @spec cost(
          model :: String.t(),
          usage :: usage() | nil,
          at :: DateTime.t(),
          backend_id :: String.t() | nil
        ) :: costing()
  def cost(model, usage, at, backend_id \\ nil)

  def cost(model, usage, at, backend_id),
    do: cost_using(model, usage, at, backend_id, &Table.resolve/4)

  @doc """
  Prices usage as `cost/4` does, at the rates `resolve` answers per meter
  (`{:ok, resolved_price}` or `:unpriced`). Self-hosted inference passes
  `Ixway.Pricing.UndeclaredPrice.local_rate/5`.
  """
  @spec cost_by(
          model :: String.t(),
          usage :: usage() | nil,
          at :: DateTime.t(),
          backend_id :: String.t() | nil,
          resolve :: (String.t(), String.t(), DateTime.t(), String.t() | nil ->
                        {:ok, resolved_price()} | :unpriced)
        ) :: costing()
  def cost_by(model, usage, at, backend_id, resolve),
    do: cost_using(model, usage, at, backend_id, resolve)

  defp cost_using(_model, nil, _at, _backend_id, _resolve) do
    %{cost_usd: nil, provenance: nil, unpriced: true, line_items: [], row_ids: []}
  end

  defp cost_using(model, %{"billing_iterations" => iterations} = usage, at, backend_id, resolve)
       when is_list(iterations) and iterations != [] do
    Iterations.cost(usage, &cost_using(model, &1, at, backend_id, resolve))
  end

  defp cost_using(model, %{"billing_usage_complete" => false} = usage, at, backend_id, resolve),
    do:
      cost_using(
        model,
        usage |> Map.delete("billing_usage_complete") |> Map.put("usage_complete", false),
        at,
        backend_id,
        resolve
      )

  # An incomplete stream is unpriceable as a *request*, never as a set of
  # components (ADR-0115 amending ADR-0109 §3). A cancelled turn's prompt was
  # sent and billed in full — only the output total never arrived — so the
  # resolvable components are recorded exactly as the partial-price branch
  # below records them: line items with their own provenance, and no
  # request-level total, provenance or row ids for anything to mistake for
  # one. Dropping them left real charges out of waste and out of every
  # invoice reconciliation.
  defp cost_using(model, %{"usage_complete" => false} = usage, at, backend_id, resolve) do
    {line_items, _missing} = price_components(model, usage, at, backend_id, resolve)

    %{cost_usd: nil, provenance: nil, unpriced: true, line_items: line_items, row_ids: []}
  end

  defp cost_using(model, usage, at, backend_id, resolve) when is_map(usage) do
    cost_with(model, usage, at, backend_id, resolve)
  end

  @doc "Prices usage at a separately selected, safe reference rate map."
  @spec reference_cost(usage() | nil, %{String.t() => Decimal.t()}, String.t()) :: costing()
  def reference_cost(nil, _rates, _source) do
    %{cost_usd: nil, provenance: nil, unpriced: true, line_items: [], row_ids: []}
  end

  def reference_cost(%{"billing_iterations" => iterations} = usage, rates, source)
      when is_list(iterations) and iterations != [] do
    Iterations.cost(usage, &reference_cost(&1, rates, source))
  end

  def reference_cost(%{"billing_usage_complete" => false} = usage, rates, source),
    do:
      reference_cost(
        usage |> Map.delete("billing_usage_complete") |> Map.put("usage_complete", false),
        rates,
        source
      )

  def reference_cost(%{"usage_complete" => false} = usage, rates, source) do
    {line_items, _missing} =
      price_components("", usage, nil, nil, reference_resolver(rates, source))

    %{cost_usd: nil, provenance: nil, unpriced: true, line_items: line_items, row_ids: []}
  end

  def reference_cost(usage, rates, source) when is_map(usage) do
    cost_with("", usage, nil, nil, reference_resolver(rates, source))
  end

  defp reference_resolver(rates, source) do
    fn _model, tier, _at, _backend ->
      case Map.fetch(rates, tier) do
        {:ok, rate} ->
          {:ok, %{usd_per_million: rate, provenance: "catalog", row_id: "#{source}:#{tier}"}}

        :error ->
          :unpriced
      end
    end
  end

  defp cost_with(model, usage, at, backend_id, resolve) do
    {line_items, missing} = price_components(model, usage, at, backend_id, resolve)

    if missing != [] or (line_items == [] and no_usage?(usage)) do
      %{cost_usd: nil, provenance: nil, unpriced: true, line_items: line_items, row_ids: []}
    else
      total = Enum.reduce(line_items, Decimal.new(0), &Decimal.add(&2, &1.usd))

      %{
        cost_usd: total,
        provenance: combined_provenance(line_items),
        unpriced: false,
        line_items: line_items,
        row_ids: for(%{row_id: id} <- line_items, is_binary(id), do: id)
      }
    end
  end

  defp price_components(model, usage, at, backend_id, resolve) do
    results =
      for {usage_type, source} <- @usage_components,
          tokens = component_tokens(usage, source),
          is_integer(tokens) and tokens > 0 do
        case resolve.(model, usage_type, at, backend_id) do
          {:ok, price} -> {:ok, line_item(usage_type, tokens, price)}
          :unpriced -> {:unpriced, usage_type}
        end
      end

    {for({:ok, item} <- results, do: item),
     for({:unpriced, usage_type} <- results, do: usage_type)}
  end

  @doc """
  The total prompt size a prefix delta is differenced over.

  `input_tokens` alone is **not** prompt size — under Anthropic's accounting it
  is what remained after the last cache breakpoint, so the full prompt is
  uncached input plus everything read from or written to the cache.

  `nil` in, `nil` out. A request whose usage never arrived has an *unknown*
  prompt size, and differencing against a zero would charge its entire
  successor's prompt to a single suffix.
  """
  @spec total_input(usage :: usage() | nil) :: non_neg_integer() | nil
  def total_input(nil), do: nil

  def total_input(usage) do
    case uncached_input(usage) do
      nil ->
        nil

      uncached ->
        uncached + (usage["cache_read_tokens"] || 0) + (usage["cache_write_tokens"] || 0) +
          (usage["cache_write_5m_tokens"] || 0) + (usage["cache_write_1h_tokens"] || 0)
    end
  end

  @doc """
  The billable-input count under the cached-input discriminator: when the provider's
  `input_tokens` already includes cached tokens, uncached input is
  `max(input − cache_read − cache_writes, 0)`; when it excludes them
  (Anthropic), `input_tokens` already *is* the uncached count.
  """
  @spec uncached_input(usage()) :: integer() | nil
  def uncached_input(usage) do
    case usage["input_tokens"] do
      nil ->
        nil

      input when is_integer(input) ->
        if usage["input_includes_cached"] do
          cached =
            (usage["cache_read_tokens"] || 0) + (usage["cache_write_tokens"] || 0) +
              (usage["cache_write_5m_tokens"] || 0) + (usage["cache_write_1h_tokens"] || 0)

          max(input - cached, 0)
        else
          input
        end
    end
  end

  defp component_tokens(usage, :uncached_input), do: uncached_input(usage)
  defp component_tokens(usage, key) when is_binary(key), do: usage[key]

  defp no_usage?(usage) do
    Enum.all?(
      ["input_tokens", "output_tokens", "cache_read_tokens"],
      &is_nil(usage[&1])
    )
  end

  defp line_item(usage_type, tokens, price) do
    usd =
      tokens
      |> Decimal.new()
      |> Decimal.mult(price.usd_per_million)
      |> Decimal.div(1_000_000)

    %{
      usage_type: usage_type,
      tokens: tokens,
      usd_per_million: price.usd_per_million,
      usd: usd,
      provenance: price.provenance,
      row_id: price.row_id
    }
  end

  defp combined_provenance(line_items) do
    case line_items |> Enum.map(& &1.provenance) |> Enum.uniq() do
      [] -> nil
      [single] -> single
      _mixed -> "mixed"
    end
  end
end
