defmodule Ixway.Observe.Routing.Escalation.Costs do
  @moduledoc """
  Off-path cost evidence for a bounded escalation cohort.

  `known_usd` sums immutable recorded amounts, even when usage is incomplete;
  `usd` is a complete total only when every component is available. Neither is
  a reconciled provider invoice. Original line items and accounting inputs are
  retained separately from today's catalog resolved at the request's time.
  An originally unpriced request stays unpriced when catalog rates arrive later.
  `line_items` are the stored snapshot; `rates` are lookup metadata from the
  currently retained price rows, not a second immutable historical snapshot.

  Request IDs are deduplicated before summing. Sessions include virtual key ID;
  an asserted session string alone is not an ownership boundary. Cache charges
  are already in ledger totals, and are never added again. Fixed-usage candidate
  repricing cannot measure alternate execution, task quality or cache-switch loss.
  """
  import Ecto.Query
  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing
  alias Ixway.Pricing.PriceRow
  alias Ixway.Pricing.Table
  alias Ixway.Repo

  @components ~w(input output cache_read cache_write cache_write_5m cache_write_1h)

  @doc """
  Catalog-only preflight, without inference or a claim about account billing.
  The caller names every usage tier the proposed run can bill (input/output
  by default). Rates alone cannot establish verified cloud billing terms,
  future usage, cost coverage or an enforced spending ceiling.
  """
  @spec preflight(candidate :: map(), at :: DateTime.t(), usage_types :: [String.t()]) :: map()
  def preflight(%{model: model, backend_id: backend}, at, usage_types \\ ["input", "output"]) do
    components = Enum.uniq(usage_types)

    rates =
      Enum.map(components, fn component ->
        {component,
         if(component in @components,
           do: Table.resolve(model, component, at, backend),
           else: :unpriced
         )}
      end)

    ids = for {_component, {:ok, price}} <- rates, do: price.row_id
    facts = attach_rates(%{row_ids: ids}, rate_rows(ids))

    %{
      model: model,
      backend_id: backend,
      at: at,
      usage_types: components,
      basis: :current_catalog_preflight,
      missing_rate_components: for({component, :unpriced} <- rates, do: component),
      rates: facts.rates,
      accounting_basis: :operator_verification_required,
      dollar_economics: :insufficient_evidence
    }
  end

  @doc "Costs of the judge calls, grouped by their source request's owner/session."
  @spec judges(calls :: [map()], source_requests :: [map()]) :: map()
  def judges(calls, source_requests) do
    sources = Map.new(source_requests, &{&1.id, &1})
    ids = calls |> Enum.map(& &1.judge_request_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    ledger = if ids == [], do: [], else: Repo.all(from r in RequestRecord, where: r.id in ^ids)
    details = ledger |> entries() |> Map.new(&{&1.request_id, &1})

    calls
    |> Enum.with_index()
    |> Enum.uniq_by(fn {call, index} -> call.judge_request_id || {:missing, index} end)
    |> Enum.map(fn {call, _} ->
      entry = Map.get(details, call.judge_request_id) || missing(call.judge_request_id)
      source = Map.get(sources, call.request_id, %{})

      Map.merge(entry, %{
        source_request_id: call.request_id,
        virtual_key_id: Map.get(source, :virtual_key_id),
        session_id: Map.get(source, :session_id),
        verdict: call.verdict
      })
    end)
    |> summarize(length(calls))
    |> Map.put(:verdicts, Enum.frequencies_by(calls, & &1.verdict))
  end

  @doc "Recorded model costs for exactly the supplied requests, not the whole sessions."
  @spec requests(rows :: [map()]) :: map()
  def requests(rows) do
    rows |> Enum.uniq_by(& &1.id) |> entries() |> summarize(length(rows))
  end

  @doc "Hypothetical same-token candidate minus recorded spend; excludes judge cost."
  @spec hypothetical(rows :: [map()], candidate :: map() | nil) :: map()
  def hypothetical(rows, %{model: model, backend_id: backend} = candidate)
      when is_binary(model) and is_binary(backend) do
    rows = Enum.uniq_by(rows, & &1.id)
    observed = requests(rows)

    projected =
      Enum.map(rows, fn row ->
        row |> Map.put(:resolved_model, model) |> Map.put(:backend_id, backend) |> catalog()
      end)

    known = projected |> Enum.map(& &1.usd) |> sum()
    complete = Enum.count(projected, &(&1.missing_reasons == []))
    total = if complete == length(rows), do: known

    %{
      basis: :hypothetical_same_token_repricing,
      candidate: %{
        model: candidate.model,
        backend_id: backend,
        rows: length(rows),
        complete: complete,
        known_usd: known,
        usd: total
      },
      incremental_usd: if(total && observed.usd, do: Decimal.sub(total, observed.usd)),
      judge_cost_included: false,
      actual_alternate_task_cost_usd: nil
    }
  end

  def hypothetical(_rows, _candidate) do
    %{
      basis: :hypothetical_same_token_repricing,
      candidate: nil,
      incremental_usd: nil,
      reason: :explicit_candidate_required,
      judge_cost_included: false,
      actual_alternate_task_cost_usd: nil
    }
  end

  defp entries(rows) do
    entries = Enum.map(rows, &entry/1)

    ids =
      Enum.flat_map(entries, fn entry ->
        entry.observed.row_ids ++
          if(entry.catalog_diagnostic, do: entry.catalog_diagnostic.row_ids, else: [])
      end)
      |> Enum.uniq()

    rates = rate_rows(ids)

    Enum.map(entries, fn entry ->
      entry
      |> Map.update!(:observed, &attach_rates(&1, rates))
      |> Map.update!(:catalog_diagnostic, fn
        nil -> nil
        diagnostic -> attach_rates(diagnostic, rates)
      end)
    end)
  end

  defp rate_rows([]), do: %{}

  defp rate_rows(ids) do
    Repo.all(from p in PriceRow, where: p.id in ^ids)
    |> Map.new(fn row ->
      {row.id,
       Map.take(row, [
         :id,
         :pattern,
         :usage_type,
         :usd_per_million,
         :provenance,
         :source_ref,
         :effective_from,
         :effective_to,
         :backend_id
       ])}
    end)
  end

  defp attach_rates(detail, rates) do
    detail
    |> Map.put(:rate_metadata_basis, :current_retained_price_rows)
    |> Map.put(
      :rates,
      Enum.map(detail.row_ids, &Map.get(rates, &1, %{id: &1, unavailable: true}))
    )
  end

  defp entry(row) do
    on_prem =
      (not is_nil(row.cost_breakdown) and not price_table_breakdown?(row)) or
        row.cost_provenance == "amortized"

    diagnostic = if not on_prem, do: catalog(row)
    reasons = missing_reasons(row, diagnostic, on_prem)

    %{
      request_id: row.id,
      virtual_key_id: row.virtual_key_id,
      session_id: row.session_id,
      model: row.resolved_model || row.requested_model,
      backend_id: row.backend_id,
      status: row.status,
      http_status: row.http_status,
      missing_reasons: reasons,
      observed: %{
        usd: row.cost_usd,
        provenance: row.cost_provenance,
        rate_at: row.requested_at,
        accounting_basis: accounting_basis(row),
        breakdown: row.cost_breakdown,
        usage: row.usage,
        line_items: row.cost_line_items || [],
        row_ids: row.cost_row_ids || []
      },
      catalog_diagnostic: diagnostic
    }
  end

  # A price-table row records its evaluator in a breakdown too (ADR-0277),
  # and a pricing policy outcome its setting (ADR-0300); neither is an
  # on-prem basis.
  defp price_table_breakdown?(%{cost_breakdown: %{"undeclared_price" => _}}), do: true

  defp price_table_breakdown?(%{cost_basis: basis, cost_breakdown: breakdown}),
    do:
      basis in [nil, "catalog_partial", "catalog_mode_unpriced"] and
        Map.has_key?(breakdown, "pricing_version")

  defp accounting_basis(%{cost_basis: basis}) when is_binary(basis), do: basis

  defp accounting_basis(%{cost_provenance: provenance})
       when provenance in ["catalog", "negotiated", "override", "mixed"],
       do: "catalog_usage_computed"

  defp accounting_basis(_row), do: "unavailable"

  defp missing_reasons(%{cost_usd: nil}, _diagnostic, true), do: [:accounting_inputs_unavailable]
  defp missing_reasons(_row, _diagnostic, true), do: []

  defp missing_reasons(row, diagnostic, false) do
    usage_reasons = usage_reasons(row.usage)

    cond do
      usage_reasons != [] -> usage_reasons
      not is_nil(row.cost_usd) -> []
      diagnostic.missing_reasons != [] -> diagnostic.missing_reasons
      true -> [:unpriced_recorded]
    end
  end

  defp catalog(row) do
    model = row.resolved_model || row.requested_model
    reasons = usage_reasons(row.usage)

    costing =
      if is_binary(model) and not is_nil(row.requested_at),
        do: Pricing.cost(model, row.usage, row.requested_at, row.backend_id),
        else: nil

    missing = missing_components(row.usage, costing)
    line_items = if costing, do: costing.line_items, else: []

    reasons = catalog_reasons(reasons, costing, missing)

    %{
      basis: :current_catalog_at_recorded_time,
      at: row.requested_at,
      model: model,
      backend_id: row.backend_id,
      missing_reasons: reasons,
      missing_rate_components: missing,
      usd: if(reasons == [], do: costing.cost_usd),
      known_component_usd: line_items |> Enum.map(& &1.usd) |> sum(),
      row_ids: Enum.map(line_items, & &1.row_id),
      line_items: line_items
    }
  end

  defp catalog_reasons([_ | _] = reasons, _costing, _missing), do: reasons
  defp catalog_reasons([], nil, _missing), do: [:missing_pricing_inputs]
  defp catalog_reasons([], _costing, [_ | _]), do: [:missing_rate]
  defp catalog_reasons([], _costing, []), do: []

  defp usage_reasons(nil), do: [:missing_usage]

  defp usage_reasons(usage) do
    cond do
      Enum.all?(~w(input_tokens output_tokens cache_read_tokens), &is_nil(usage[&1])) ->
        [:missing_usage]

      Enum.any?(~w(input_tokens output_tokens), &(not is_integer(usage[&1]))) ->
        [:incomplete_usage]

      Enum.any?(
        ~w(cache_read_tokens cache_write_tokens cache_write_5m_tokens cache_write_1h_tokens),
        &((usage[&1] || 0) > 0)
      ) and
          not is_boolean(usage["input_includes_cached"]) ->
        [:missing_cache_accounting_discriminator]

      true ->
        []
    end
  end

  defp missing_components(nil, _costing), do: []
  defp missing_components(_usage, nil), do: []

  defp missing_components(usage, costing) do
    priced = Enum.map(costing.line_items, & &1.usage_type)

    Enum.filter(@components, fn component ->
      count =
        if component == "input",
          do: Pricing.uncached_input(usage),
          else: usage[component <> "_tokens"]

      is_integer(count) and count > 0 and component not in priced
    end)
  end

  defp missing(id) do
    %{
      request_id: id,
      status: nil,
      observed: %{usd: nil},
      catalog_diagnostic: nil,
      missing_reasons: [
        if(is_nil(id), do: :missing_judge_request_id, else: :missing_ledger_settlement)
      ]
    }
  end

  defp summarize(entries, references) do
    sessions =
      entries
      |> Enum.group_by(&{&1.virtual_key_id, &1.session_id})
      |> Enum.map(fn {{key, session}, rows} ->
        Map.merge(totals(rows), %{virtual_key_id: key, session_id: session})
      end)
      |> Enum.sort_by(&{&1.virtual_key_id, &1.session_id})

    entries
    |> totals()
    |> Map.merge(%{
      references: references,
      requests: entries,
      sessions: sessions,
      statuses: Enum.frequencies_by(entries, & &1.status)
    })
  end

  defp totals(entries) do
    known = entries |> Enum.map(& &1.observed.usd) |> sum()
    complete = Enum.count(entries, &(&1.missing_reasons == []))

    %{
      rows: length(entries),
      recorded_priced: Enum.count(entries, &(not is_nil(&1.observed.usd))),
      complete: complete,
      known_usd: known,
      usd: if(complete == length(entries), do: known),
      missing_reasons: entries |> Enum.flat_map(& &1.missing_reasons) |> Enum.frequencies()
    }
  end

  defp sum(values),
    do: values |> Enum.reject(&is_nil/1) |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
end
