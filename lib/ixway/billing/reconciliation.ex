defmodule Ixway.Billing.Reconciliation do
  @moduledoc """
  "We computed $X, your invoice said $Y, here is the delta and why."

  That sentence is the difference between a spend dashboard and a system of
  record (ADR-0005), and the *and why* is the load-bearing half. A
  reconciliation that reports a delta and shrugs teaches the reader to distrust
  both numbers.

  ## The decomposition is exact, not heuristic

  Per model, the gap between what the provider billed and what we computed
  splits into two terms:

      invoice_usd − computed_usd
        = (invoice_tokens − computed_tokens) × invoice_rate    # volume
        + computed_tokens × (invoice_rate − our_rate)          # rate

  This is algebra, not attribution — expand it and the middle terms cancel to
  `invoice_tokens × invoice_rate − computed_tokens × our_rate`. So every dollar
  of a row both terms can decompose lands in exactly one of two buckets with
  a concrete meaning:

  * **Volume** — tokens on the invoice that never went through ixway (someone
    called the provider directly, or a key bypassed the proxy), or tokens we
    recorded that this invoice does not cover (a different account).
  * **Rate** — our price row disagrees with what was actually charged.
    Committed-spend discounts, regional pricing and mid-period changes all
    surface here, and each is a `negotiated` price row waiting to be declared.

  A row with no token count on one side has no rate to decompose by (a credit
  or fee line on the invoice, say). Its delta is reported as a third figure,
  **unexplained**, rather than absorbed into either term.

  ## What stays outside the decomposition, and says so

  * **Unpriced requests** have no `our_rate`, so they have no rate term and
    none of their line items is in the computed total, even a meter that
    priced. Their complete token counts are valued separately at the blended rate of a
    token-only invoice as an *estimate* — labelled as one, because an unknown cost
    is not a measured one, and an estimate presented as a reconciliation is how
    a residual gets hidden.
  * **Requests the pricing policy costed** (ADR-0300: $0.00 by policy, or an
    estimated API equivalent) were never a provider's charge. They are
    counted, with the estimate's amount, beside the computed total.
  * **Unmapped invoice lines** — a usage type whose vocabulary we do not know —
    are counted and their money reported, never dropped. Dropping them shrinks
    the delta in the flattering direction. The lines themselves travel in the
    result (`unmapped`), so a reader can see *which* labels still need a
    mapping rather than only how much money they carry.

  ## Fixtures prove the arithmetic, not the mapping

  This is developed against synthetic fixtures. It is not finished until a real
  invoice period has been through it, because the thing fixtures cannot test is
  whether a provider's column names and usage-type vocabulary are what we
  assumed. That verification needs a real invoice: run it through
  `mix ixway.reconcile` (or the Spend page's "Reconcile against an invoice")
  for one full invoice period, and treat it as done only when every line is
  mapped and no `unexplained` delta remains.
  """

  import Ecto.Query

  alias Ixway.Billing.Invoice
  alias Ixway.Observe.{CostParts, RequestRecord}
  alias Ixway.{Pricing, Repo}

  @token_meters ~w(input output cache_read cache_write cache_write_5m cache_write_1h)

  @type model_row :: %{
          model: String.t(),
          usage_type: String.t() | nil,
          invoice_tokens: non_neg_integer(),
          computed_tokens: non_neg_integer(),
          invoice_usd: Decimal.t(),
          computed_usd: Decimal.t() | nil,
          volume_usd: Decimal.t() | nil,
          rate_usd: Decimal.t() | nil,
          delta_usd: Decimal.t()
        }

  @type result :: %{
          provider: String.t(),
          from: DateTime.t(),
          to: DateTime.t(),
          invoice_usd: Decimal.t(),
          computed_usd: Decimal.t() | nil,
          delta_usd: Decimal.t(),
          volume_usd: Decimal.t(),
          rate_usd: Decimal.t(),
          unexplained_usd: Decimal.t(),
          rows: [model_row()],
          unpriced: %{
            requests: non_neg_integer(),
            estimated_usd: Decimal.t() | nil
          },
          policy: %{
            requests: non_neg_integer(),
            estimated_requests: non_neg_integer(),
            estimated_usd: Decimal.t() | nil,
            zero_requests: non_neg_integer()
          },
          unmapped_lines: non_neg_integer(),
          unmapped_usd: Decimal.t(),
          unmapped: [Invoice.line()]
        }

  @doc """
  Reconciles one invoice against what this deployment computed for the same
  period.

  `:backend_id` scopes the comparison to the backend that fronts this provider
  account, which is almost always what you want — an invoice from one provider
  reconciled against every backend's traffic reports the rest of the fleet as
  volume variance.
  """
  @spec reconcile(invoice :: Invoice.t(), opts :: keyword()) :: result()
  def reconcile(%Invoice{} = invoice, opts \\ []) do
    %{computed: computed, unpriced: unpriced, tokens: tokens, policy: policy} =
      ledger_totals(invoice.from, invoice.to, opts)

    invoiced = Enum.group_by(invoice.lines, &{&1.model, &1.usage_type})

    rows =
      (Map.keys(invoiced) ++ Map.keys(computed))
      |> Enum.uniq()
      |> Enum.map(&row(&1, invoiced, computed))
      |> Enum.sort_by(&abs_float(&1.delta_usd), :desc)

    unmapped = Invoice.unmapped(invoice)
    computed_total = sum(rows, :computed_usd)

    %{
      provider: invoice.provider,
      from: invoice.from,
      to: invoice.to,
      invoice_usd: invoice.total_usd,
      computed_usd: computed_total,
      delta_usd: Decimal.sub(invoice.total_usd, computed_total),
      volume_usd: sum(rows, :volume_usd),
      rate_usd: sum(rows, :rate_usd),
      unexplained_usd: unexplained(rows),
      rows: rows,
      unpriced: %{requests: unpriced, estimated_usd: estimate(tokens, invoice)},
      policy: %{
        requests: policy.estimated_rows + policy.policy_zero_rows,
        estimated_requests: policy.estimated_rows,
        estimated_usd: CostParts.labels(policy).estimated_usd,
        zero_requests: policy.policy_zero_rows
      },
      unmapped_lines: length(unmapped),
      unmapped_usd: Enum.reduce(unmapped, Decimal.new(0), &Decimal.add(&2, &1.usd)),
      unmapped: unmapped
    }
  end

  # Sum recorded charges by invoice meter, from requests priced by a declared
  # rate only. An unpriced request's meters that did price stay out: its
  # complete usage is valued once, in the separate token-rate estimate, and
  # adding its priced lines here as well counted them twice. A request the
  # pricing policy costed ($0.00 or an API-equivalent estimate, ADR-0300) is
  # no provider's charge, so it is counted beside the computed total instead
  # of inside it. A cursor keeps a full invoice period from materializing
  # every line item on the BEAM at once.
  defp ledger_totals(from, to, opts) do
    query =
      from r in scope(from, to, opts),
        where: not is_nil(r.cost_line_items) or r.unpriced,
        select: %{
          model: r.resolved_model,
          items: r.cost_line_items,
          unpriced: r.unpriced,
          cost_usd: r.cost_usd,
          cost_basis: r.cost_basis,
          cost_provenance: r.cost_provenance,
          usage: fragment("CASE WHEN ? THEN ? END", r.unpriced, r.usage)
        }

    {:ok, totals} =
      Repo.transaction(fn ->
        query
        |> Repo.stream()
        |> Enum.reduce(
          %{computed: %{}, unpriced: 0, tokens: 0, policy: CostParts.zero()},
          &sum_request/2
        )
      end)

    totals
  end

  defp sum_request(%{unpriced: true} = request, acc),
    do: %{acc | unpriced: acc.unpriced + 1, tokens: add_usage(acc.tokens, request.usage)}

  defp sum_request(request, acc) do
    if CostParts.part(request) in [:estimated, :policy_zero],
      do: %{acc | policy: CostParts.add_row(acc.policy, request)},
      else: %{acc | computed: add_items(acc.computed, request.model, request.items)}
  end

  defp add_items(computed, model, items) do
    Enum.reduce(items || [], computed, fn item, totals ->
      count = to_integer(item["tokens"])
      usd = decimal(item["usd"])

      Map.update(totals, {model, item["usage_type"]}, {count, usd}, fn {n, total} ->
        {n + count, Decimal.add(total, usd)}
      end)
    end)
  end

  defp row({model, usage_type} = key, invoiced, computed) do
    lines = Map.get(invoiced, key, [])
    invoice_tokens = lines |> Enum.map(& &1.tokens) |> Enum.sum()
    invoice_usd = Enum.reduce(lines, Decimal.new(0), &Decimal.add(&2, &1.usd))

    {computed_tokens, computed_usd} = Map.get(computed, key, {0, nil})

    %{
      model: model,
      usage_type: usage_type,
      invoice_tokens: invoice_tokens,
      computed_tokens: computed_tokens,
      invoice_usd: invoice_usd,
      computed_usd: computed_usd,
      volume_usd: volume(invoice_tokens, computed_tokens, invoice_usd, computed_usd),
      rate_usd: rate(invoice_tokens, computed_tokens, invoice_usd, computed_usd),
      delta_usd: Decimal.sub(invoice_usd, computed_usd || Decimal.new(0))
    }
  end

  # (invoice_tokens − computed_tokens) × invoice_rate.
  defp volume(invoice_tokens, computed_tokens, invoice_usd, _computed_usd)
       when invoice_tokens > 0 do
    invoice_usd
    |> Decimal.mult(invoice_tokens - computed_tokens)
    |> Decimal.div(invoice_tokens)
  end

  # A model we recorded that this invoice has no line for: traffic billed to a
  # different account, or a period boundary. There is no invoice rate to price
  # it at, so it is priced at ours — which is the only rate that exists, and
  # which keeps `volume + rate == delta` exact instead of pushing the whole
  # amount into `unexplained` where it reads as a defect in the decomposition
  # rather than as the finding it is.
  defp volume(0, computed_tokens, _invoice_usd, %Decimal{} = computed_usd)
       when computed_tokens > 0 do
    Decimal.negate(computed_usd)
  end

  defp volume(_invoice_tokens, _computed_tokens, _invoice_usd, _computed_usd), do: nil

  # computed_tokens × (invoice_rate − our_rate). Undefined without both rates:
  # a model we never priced has no rate to disagree with.
  defp rate(_invoice_tokens, 0, _invoice_usd, _computed_usd), do: nil
  defp rate(_invoice_tokens, _computed_tokens, _invoice_usd, nil), do: nil
  defp rate(0, _computed_tokens, _invoice_usd, _computed_usd), do: nil

  defp rate(invoice_tokens, computed_tokens, invoice_usd, computed_usd) do
    invoice_rate = Decimal.div(invoice_usd, invoice_tokens)

    invoice_rate
    |> Decimal.mult(computed_tokens)
    |> Decimal.sub(computed_usd)
  end

  # Whatever the two terms do not account for. On a well-formed invoice this
  # is zero by algebra; it is non-zero exactly when a row had a delta but no
  # decomposition — which is the case worth surfacing rather than absorbing.
  #
  # Summed row by row, and a row both terms decompose contributes nothing *by
  # construction* rather than by subtraction: its volume and rate each carry
  # a division, and a rate with no terminating decimal (any real invoice's)
  # leaves a 28-digit rounding residual of ~1e-34 that is not money. Read as
  # unexplained, it would put a "<$0.01" on every real reconciliation. The
  # row deltas sum to `invoice_total − computed_total`, so this is the same
  # quantity with that noise left out.
  defp unexplained(rows) do
    rows
    |> Enum.reject(&(&1.volume_usd && &1.rate_usd))
    |> Enum.reduce(Decimal.new(0), fn row, total ->
      row.delta_usd
      |> Decimal.sub(row.volume_usd || Decimal.new(0))
      |> Decimal.sub(row.rate_usd || Decimal.new(0))
      |> Decimal.add(total)
    end)
  end

  # The estimate needs complete token counts for every unpriced request.
  # Sampling iterations carry the billed usage in place of top-level counts.
  defp add_usage(nil, _usage), do: nil
  defp add_usage(_tokens, %{"usage_complete" => false}), do: nil
  defp add_usage(_tokens, %{"billing_usage_complete" => false}), do: nil

  defp add_usage(tokens, %{"billing_iterations" => [_ | _] = iterations}),
    do: Enum.reduce(iterations, tokens, &add_usage(&2, &1))

  defp add_usage(tokens, %{"output_tokens" => output} = usage)
       when is_integer(output) and output >= 0 do
    case Pricing.total_input(usage) do
      input when is_integer(input) and input >= 0 -> tokens + input + output
      _unknown -> nil
    end
  end

  defp add_usage(_tokens, _usage), do: nil

  defp estimate(tokens, %Invoice{lines: lines, total_usd: total})
       when is_integer(tokens) and tokens > 0 do
    invoice_tokens = Enum.sum_by(lines, & &1.tokens)

    if invoice_tokens > 0 and Enum.all?(lines, &(&1.usage_type in @token_meters)) do
      total |> Decimal.div(invoice_tokens) |> Decimal.mult(tokens)
    end
  end

  defp estimate(_tokens, _invoice), do: nil

  defp scope(from, to, opts) do
    query = from r in RequestRecord, where: r.requested_at >= ^from and r.requested_at < ^to

    case Keyword.get(opts, :backend_id) do
      nil -> query
      backend_id -> where(query, [r], r.backend_id == ^backend_id)
    end
  end

  defp sum(rows, field) do
    rows
    |> Enum.map(&Map.fetch!(&1, field))
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
  end

  defp abs_float(%Decimal{} = value), do: value |> Decimal.abs() |> Decimal.to_float()

  defp to_integer(nil), do: 0
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)

  defp decimal(nil), do: Decimal.new(0)
  defp decimal(%Decimal{} = value), do: value
  defp decimal(value) when is_binary(value), do: Decimal.new(value)
  defp decimal(value) when is_integer(value), do: Decimal.new(value)
end
