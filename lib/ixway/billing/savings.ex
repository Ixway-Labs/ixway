defmodule Ixway.Billing.Savings do
  @moduledoc """
  Operational savings estimates and diagnostic identities (ADR-0009, ADR-0132).

  These calculations permit UI filters and exclude unpriced requests while
  counting them. They are provisional diagnostics, not financial documents.

  Three figures (`figures/2`): `gross_saving_usd` (Saved) is baseline cost
  minus spend over the priced customer rows and may be negative;
  `net_saving_usd` (Saved, net of gateway use) subtracts Ixway's own use and
  is not floored; `billable_saving_usd` (Saved, after the zero floor) floors
  the net at zero. Unknown Ixway overhead makes the net and the floored
  figure unknown as well. The `billable_*` names are kept for compatibility.

  `share_rate`, `estimated_share_usd` and `share_usd` are retired
  (ADR-0303): they are always nil in this release and will be removed in a
  later one.

  The operational mechanism breakdown is approximate.
  `identity_findings/1` remains the live audit of recorded per-request arithmetic.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing.UndeclaredPrice
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @type coverage :: %{
          excluded: non_neg_integer(),
          unpriced_actual: non_neg_integer(),
          policy_zero_actual: non_neg_integer(),
          estimated_actual: non_neg_integer(),
          estimated_actual_usd: Decimal.t() | nil,
          unpriced_baseline: non_neg_integer(),
          no_baseline_declared: non_neg_integer()
        }

  @type chain_range :: %{
          chain_id: String.t(),
          from_seq: integer(),
          to_seq: integer(),
          rows: non_neg_integer()
        }

  @type ixway_consumed :: %{
          requests: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          unpriced: non_neg_integer()
        }

  @type statement :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          requests: non_neg_integer(),
          billable_requests: non_neg_integer(),
          baseline_cost_usd: Decimal.t() | nil,
          actual_cost_usd: Decimal.t() | nil,
          gross_saving_usd: Decimal.t() | nil,
          billable_saving_usd: Decimal.t() | nil,
          ixway_consumed: ixway_consumed(),
          net_saving_usd: Decimal.t() | nil,
          share_rate: nil,
          share_usd: nil,
          estimated_share_usd: nil,
          billing_status: String.t(),
          billing_reasons: [String.t()],
          coverage: coverage(),
          methodology_versions: %{pos_integer() => non_neg_integer()},
          baseline_bases: %{String.t() => non_neg_integer()},
          chains: [chain_range()]
        }

  @type mechanism :: :model_substitution | :local_diversion | :rate_difference

  # The SQL labels, mapped explicitly rather than through `to_existing_atom` —
  # a typespec is not a guarantee that an atom has been loaded, and a report
  # that raises on its own classification is worse than one that is wrong.
  @mechanisms %{
    "local_diversion" => :local_diversion,
    "model_substitution" => :model_substitution,
    "rate_difference" => :rate_difference
  }

  # Ordered, not overlapping. Diversion first: when a request was served by
  # amortized on-prem hardware, that is the fact worth reporting even though
  # the model almost certainly differs too — which is exactly why the
  # attribution is approximate. One CASE, so `mechanisms/3`'s rows and the
  # `mechanism` dimension a row drills to select the same requests.
  @mechanism_case "CASE WHEN ? LIKE 'amortized%' THEN 'local_diversion' WHEN ? IS DISTINCT FROM ? THEN 'model_substitution' ELSE 'rate_difference' END"

  @doc """
  The provisional operational summary for one time window.

  Every figure comes from rows between `from` (inclusive) and `to`
  (exclusive) — either side may be `nil` for an open bound — and the
  statement names the chain sequence ranges it covers so
  `mix ixway.verify_chain` can be pointed at exactly those rows.
  `opts[:filter]` is `/savings`'s `Ixway.Query.Filter`; its clauses (key,
  model, backend, requested model, policy, person, unit) narrow every
  figure alike, over the `:request` and `:key` bindings, while its window
  is the caller's to resolve into `from`/`to` once.
  """
  @spec statement(from :: DateTime.t() | nil, to :: DateTime.t() | nil, opts :: keyword()) ::
          statement()
  def statement(from, to, opts \\ []) do
    filter = Keyword.get(opts, :filter)
    totals = billable_totals(from, to, filter)
    consumed = ixway_consumed(from, to, filter)

    %{gross_saving_usd: gross, net_saving_usd: net, billable_saving_usd: billable} =
      figures(totals.saving_usd, consumed)

    %{
      from: from,
      to: to,
      requests: request_count(from, to, filter),
      billable_requests: totals.requests,
      baseline_cost_usd: totals.baseline_cost_usd,
      actual_cost_usd: totals.actual_cost_usd,
      gross_saving_usd: gross,
      billable_saving_usd: billable,
      ixway_consumed: consumed,
      net_saving_usd: net,
      # Retired (ADR-0303): nil for one release, then removed.
      share_rate: nil,
      estimated_share_usd: nil,
      share_usd: nil,
      billing_status: "provisional",
      billing_reasons:
        if(consumed.unpriced > 0,
          do: ["overhead_unpriced", "statement_not_finalized"],
          else: ["statement_not_finalized"]
        ),
      coverage: coverage(from, to, filter),
      methodology_versions: methodology_versions(from, to, filter),
      baseline_bases: baseline_bases(from, to, filter),
      chains: chains(from, to, filter)
    }
  end

  @doc """
  The three figures from a period's saving and Ixway's own use: subtract the
  gateway's use first, then apply the zero floor.

    * `gross_saving_usd` — **Saved**: baseline cost minus spend, as given.
      May be negative.
    * `net_saving_usd` — **Saved, net of gateway use**: Saved minus what
      Ixway's own requests cost. Not floored, so it may be negative.
    * `billable_saving_usd` — **Saved, after the zero floor**: the net,
      floored at zero (`apply_floor/1`).

  A period with no measured saving (`nil`) nets nothing. Ixway's own use
  with any unpriced request makes the net, and so the floored figure,
  unknown: an unknown cost is never subtracted as zero. Own use with no
  requests (`cost_usd: nil`, nothing unpriced) subtracts nothing.

      iex> Ixway.Billing.Savings.figures(Decimal.new("-5"), %{requests: 1, cost_usd: Decimal.new("2"), unpriced: 0})
      %{gross_saving_usd: Decimal.new("-5"), net_saving_usd: Decimal.new("-7"), billable_saving_usd: Decimal.new("0")}

  """
  @spec figures(gross :: Decimal.t() | nil, consumed :: ixway_consumed()) :: %{
          gross_saving_usd: Decimal.t() | nil,
          net_saving_usd: Decimal.t() | nil,
          billable_saving_usd: Decimal.t() | nil
        }
  def figures(gross, consumed) do
    net = net_saving(gross, consumed)
    %{gross_saving_usd: gross, net_saving_usd: net, billable_saving_usd: apply_floor(net)}
  end

  @doc """
  The zero floor: a period that saved nothing counts as zero, never below.

  Separate from `statement/2` so the rule is testable on its own and stated
  once. `nil` in, `nil` out — a period with no measured savings has not
  measured zero.
  """
  @spec apply_floor(gross :: Decimal.t() | nil) :: Decimal.t() | nil
  def apply_floor(nil), do: nil

  def apply_floor(%Decimal{} = gross) do
    if Decimal.negative?(gross), do: Decimal.new(0), else: gross
  end

  # Every total in the statement's identity comes from this one query, over
  # this one row set: rows that produced a saving. Taking them from different
  # sets is how `baseline - actual == saving` stops holding.
  defp billable_totals(from, to, filter) do
    Repo.one(
      from r in customer_scope(from, to, filter),
        where: not is_nil(r.saving_usd),
        select: %{
          requests: count(r.id),
          baseline_cost_usd: sum(r.baseline_cost_usd),
          actual_cost_usd: sum(r.cost_usd),
          saving_usd: sum(r.saving_usd)
        }
    )
  end

  defp request_count(from, to, filter),
    do: Repo.aggregate(customer_scope(from, to, filter), :count)

  # The netting line (ADR-0009, first slice): what ixway itself consumed in
  # the period. `cost_usd` is nil when nothing priced — an unpriced labeling
  # call has a *known* existence and an *unknown* cost, counted beside the
  # total rather than laundered into a $0 that would flatter the net.
  defp ixway_consumed(from, to, filter) do
    Repo.one(
      from r in scope(from, to, filter),
        where: r.request_class in ^Eligibility.self_traffic_classes(),
        select: %{
          requests: count(r.id),
          cost_usd: sum(r.cost_usd),
          unpriced: filter(count(r.id), r.unpriced)
        }
    )
  end

  # Nothing measured nets nothing — a period with no savings figure has not
  # measured zero, however much was consumed. An unpriced own request makes
  # the net unknown. Otherwise the consumed spend subtracts from the gross
  # saving, unfloored: the floor applies once, afterwards (`figures/2`).
  defp net_saving(nil, _consumed), do: nil
  defp net_saving(%Decimal{}, %{unpriced: unpriced}) when unpriced > 0, do: nil
  defp net_saving(%Decimal{} = gross, %{cost_usd: nil}), do: gross

  defp net_saving(%Decimal{} = gross, %{cost_usd: %Decimal{} = consumed}),
    do: Decimal.sub(gross, consumed)

  # Why each excluded row was excluded. `no_baseline_declared` is the row that
  # never had a counterfactual computed at all — a contract gap, not a pricing
  # one, and invisible if it is lumped in with unpriced baselines. A request
  # the pricing policy costed ($0 by policy, an API estimate) records no
  # saving and is counted on its own row (ADR-0300).
  defp coverage(from, to, filter) do
    Repo.one(
      from r in customer_scope(from, to, filter),
        where: is_nil(r.saving_usd),
        select: %{
          excluded: count(r.id),
          unpriced_actual: filter(count(r.id), r.unpriced),
          policy_zero_actual: filter(count(r.id), r.cost_basis == ^UndeclaredPrice.zero_basis()),
          estimated_actual:
            filter(count(r.id), r.cost_basis == ^UndeclaredPrice.estimated_basis()),
          estimated_actual_usd:
            filter(sum(r.cost_usd), r.cost_basis == ^UndeclaredPrice.estimated_basis()),
          no_baseline_declared: filter(count(r.id), is_nil(r.counterfactual)),
          unpriced_baseline:
            filter(count(r.id), r.baseline_unpriced and not is_nil(r.counterfactual))
        }
    )
  end

  defp methodology_versions(from, to, filter) do
    Repo.all(
      from r in customer_scope(from, to, filter),
        where: not is_nil(r.saving_usd),
        group_by: fragment("(?->>'methodology_version')::int", r.counterfactual),
        select: {fragment("(?->>'methodology_version')::int", r.counterfactual), count(r.id)}
    )
    |> Map.new()
  end

  # What each billable row was measured against (ADR-0270): the model it
  # asked for, the declared baseline standing in for it, the declared
  # baseline overriding it, or an approved agreement. Methodology versions
  # already keep the methods apart; this names the reference inside each, so
  # a window that sums two bases says so. A row from before the bases were
  # recorded was priced at the declared baseline.
  @basis_case "CASE WHEN (?->>'methodology_version')::int = 2 THEN 'agreement' ELSE coalesce(?->'inputs'->>'baseline_basis', 'declared_override') END"

  defp baseline_bases(from, to, filter) do
    Repo.all(
      from r in customer_scope(from, to, filter),
        where: not is_nil(r.saving_usd),
        group_by: fragment(@basis_case, r.counterfactual, r.counterfactual),
        select: {fragment(@basis_case, r.counterfactual, r.counterfactual), count(r.id)}
    )
    |> Map.new()
  end

  # The auditor's handle on this statement: which chains, which sequence
  # ranges. A statement that named only a wall-clock period would leave an
  # auditor re-deriving which rows it meant.
  defp chains(from, to, filter) do
    Repo.all(
      from r in scope(from, to, filter),
        group_by: r.chain_id,
        order_by: r.chain_id,
        select: %{
          chain_id: r.chain_id,
          from_seq: min(r.chain_seq),
          to_seq: max(r.chain_seq),
          rows: count(r.id)
        }
    )
  end

  ## Audit invariants

  @doc """
  Findings where a billable row cannot be reproduced from its own inputs.

  Three distinct defects, all of which make the savings figures unauditable:

  * a `saving_usd` that is not `baseline_cost_usd − cost_usd` — the number was
    restated rather than computed, which is the single edit a party with
    database access would make to inflate a saving;
  * a saving with a NULL on either side of the subtraction — there is no
    identity it could satisfy;
  * a saving with no recorded counterfactual inputs or no methodology version —
    both are required precisely so a methodology correction can re-derive
    history, and a row missing them can only be taken on trust.

  Rows *without* a saving are not examined here: an unpriced actual or baseline
  is coverage, reported by `statement/2`, not tampering.
  """
  @spec identity_findings(since :: DateTime.t() | nil) :: [String.t()]
  def identity_findings(since \\ nil) do
    mismatched(since) ++ half_priced(since) ++ inputless(since)
  end

  defp mismatched(since) do
    Repo.all(
      from r in since_scope(since),
        where: not is_nil(r.saving_usd),
        where: not is_nil(r.baseline_cost_usd) and not is_nil(r.cost_usd),
        where: r.saving_usd != r.baseline_cost_usd - r.cost_usd,
        select: %{
          id: type(r.id, Ecto.UUID),
          saving: r.saving_usd,
          baseline: r.baseline_cost_usd,
          actual: r.cost_usd
        },
        limit: 50
    )
    |> Enum.map(fn row ->
      "request #{row.id} claims a saving of #{row.saving} which does not equal " <>
        "#{row.baseline} − #{row.actual}"
    end)
  end

  defp half_priced(since) do
    count =
      Repo.aggregate(
        from(r in since_scope(since),
          where: not is_nil(r.saving_usd),
          where: is_nil(r.baseline_cost_usd) or is_nil(r.cost_usd)
        ),
        :count
      )

    if count > 0 do
      ["#{count} row(s) carry a saving with no priced baseline or actual behind it"]
    else
      []
    end
  end

  defp inputless(since) do
    count =
      Repo.aggregate(
        from(r in since_scope(since),
          where: not is_nil(r.saving_usd),
          where:
            is_nil(r.counterfactual) or
              is_nil(fragment("?->>'methodology_version'", r.counterfactual))
        ),
        :count
      )

    if count > 0 do
      ["#{count} billable row(s) have no recorded inputs or methodology version"]
    else
      []
    end
  end

  ## The approximate diagnostic

  @doc """
  Savings split by apparent cause, for explanation only.

  Ships with `approximate?: true` and is never what the three figures are
  computed from — see the moduledoc. The classification is ordered rather than
  overlapping, so a request that was both diverted to local hardware and
  served by a different model is counted once, under diversion.
  """
  @spec mechanisms(from :: DateTime.t() | nil, to :: DateTime.t() | nil, opts :: keyword()) :: %{
          approximate?: true,
          rows: [%{mechanism: mechanism(), requests: non_neg_integer(), saving_usd: Decimal.t()}]
        }
  def mechanisms(from, to, opts \\ []) do
    filter = Keyword.get(opts, :filter)

    rows =
      Repo.all(
        from r in customer_scope(from, to, filter),
          where: not is_nil(r.saving_usd),
          group_by: fragment(@mechanism_case, r.cost_basis, r.resolved_model, r.baseline_model),
          order_by: [desc: sum(r.saving_usd)],
          select:
            {fragment(@mechanism_case, r.cost_basis, r.resolved_model, r.baseline_model),
             count(r.id), sum(r.saving_usd)}
      )
      |> Enum.map(fn {mechanism, requests, saving} ->
        %{mechanism: Map.fetch!(@mechanisms, mechanism), requests: requests, saving_usd: saving}
      end)

    %{approximate?: true, rows: rows}
  end

  @doc """
  The `mechanism` dimension as a clause over the `:request` binding — the
  CASE `mechanisms/3` groups by, so a mechanism row on `/savings` drills to
  exactly the requests it counted. Only a request with a saving has a
  mechanism: `exists` is "has a saving at all", and a mechanism test is
  false, not unknown, on a row without one. Named by `Ixway.Query.Bindings`
  for the ledger page.
  """
  @spec mechanism_clause(binding :: atom(), field :: :mechanism, op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def mechanism_clause(_binding, :mechanism, :eq, value), do: mechanism_in([value])
  def mechanism_clause(_binding, :mechanism, :in, values), do: mechanism_in(values)

  def mechanism_clause(_binding, :mechanism, :neq, value),
    do: dynamic(not (^mechanism_in([value])))

  def mechanism_clause(_binding, :mechanism, :nin, values),
    do: dynamic(not (^mechanism_in(values)))

  def mechanism_clause(_binding, :mechanism, :exists, true),
    do: dynamic([request: r], not is_nil(r.saving_usd))

  def mechanism_clause(_binding, :mechanism, :exists, false),
    do: dynamic([request: r], is_nil(r.saving_usd))

  defp mechanism_in(values) do
    dynamic(
      [request: r],
      not is_nil(r.saving_usd) and
        fragment(@mechanism_case, r.cost_basis, r.resolved_model, r.baseline_model) in ^values
    )
  end

  ## Sidecar experiment

  @doc """
  Compares sidecar-guided traffic with its unguided holdout using only the
  counterfactual ledger.

  The arm totals use the same row identity as `statement/2`. Incremental
  savings normalizes by each arm's declared baseline spend, then asks what the
  sidecar arm would have saved at the holdout arm's observed saving rate. It
  is descriptive A/B evidence, not a per-mechanism attribution.
  """
  @spec holdout_comparison(DateTime.t() | nil, DateTime.t() | nil, opts :: keyword()) :: map()
  def holdout_comparison(from, to, opts \\ []) do
    filter = Keyword.get(opts, :filter)
    sidecar = experiment_arm(from, to, filter, "sidecar")
    holdout = experiment_arm(from, to, filter, "holdout")

    case {saving_rate(sidecar), saving_rate(holdout)} do
      {{:ok, sidecar_rate}, {:ok, holdout_rate}} ->
        incremental =
          sidecar.baseline_cost_usd
          |> Decimal.mult(Decimal.sub(sidecar_rate, holdout_rate))
          |> apply_floor()

        %{
          state: :ready,
          sidecar: sidecar,
          holdout: holdout,
          incremental_saving_usd: incremental,
          sidecar_saving_rate: sidecar_rate,
          holdout_saving_rate: holdout_rate
        }

      _insufficient ->
        %{
          state: :insufficient_data,
          sidecar: sidecar,
          holdout: holdout,
          incremental_saving_usd: nil,
          sidecar_saving_rate: nil,
          holdout_saving_rate: nil
        }
    end
  end

  @doc "Audit findings for the holdout's session-stable experiment unit."
  @spec holdout_findings(DateTime.t() | nil) :: [String.t()]
  def holdout_findings(since \\ nil) do
    scope = since_scope(since)

    flipped =
      Repo.all(
        from r in scope,
          where: r.policy_source in ["sidecar", "holdout"],
          where: not is_nil(r.session_id),
          where: r.session_source in ["client_header", "metadata"],
          group_by: r.session_id,
          having: count(fragment("DISTINCT ?", r.policy_source)) > 1,
          select: r.session_id,
          limit: 50
      )
      |> Enum.map(&"session #{&1} appears in both holdout arms")

    unstable_holdout =
      Repo.aggregate(
        from(r in scope,
          where: r.policy_source == "holdout",
          where:
            is_nil(r.session_id) or
              is_nil(r.session_source) or
              r.session_source not in ["client_header", "metadata"]
        ),
        :count
      )

    if unstable_holdout > 0,
      do: flipped ++ ["#{unstable_holdout} holdout row(s) have no stable asserted session key"],
      else: flipped
  end

  defp experiment_arm(from, to, filter, source) do
    Repo.one(
      from r in customer_scope(from, to, filter),
        where: r.policy_source == ^source,
        where: not is_nil(r.session_id),
        where: r.session_source in ["client_header", "metadata"],
        select: %{
          requests: count(r.id),
          sessions: count(r.session_id, :distinct),
          billable_requests: filter(count(r.id), not is_nil(r.saving_usd)),
          baseline_cost_usd: filter(sum(r.baseline_cost_usd), not is_nil(r.saving_usd)),
          actual_cost_usd: filter(sum(r.cost_usd), not is_nil(r.saving_usd)),
          gross_saving_usd: filter(sum(r.saving_usd), not is_nil(r.saving_usd)),
          excluded: filter(count(r.id), is_nil(r.saving_usd))
        }
    )
  end

  defp saving_rate(%{requests: requests, baseline_cost_usd: baseline, gross_saving_usd: saving})
       when requests > 0 and not is_nil(baseline) and not is_nil(saving) do
    if Decimal.positive?(baseline), do: {:ok, Decimal.div(saving, baseline)}, else: :error
  end

  defp saving_rate(_arm), do: :error

  ## Plumbing

  # The window's rows over the `:request` and `:key` bindings, narrowed by
  # the page's filter clauses. The filter's own window is deliberately not
  # applied here: the caller resolved it to `from`/`to` at one `now`, and a
  # statement bounded twice against two clocks could name rows it does not
  # sum.
  defp scope(from, to, filter) do
    from(r in RequestRecord,
      as: :request,
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id
    )
    |> then(fn q -> if from, do: where(q, [r], r.requested_at >= ^from), else: q end)
    |> then(fn q -> if to, do: where(q, [r], r.requested_at < ^to), else: q end)
    |> filter_clauses(filter)
  end

  defp filter_clauses(query, nil), do: query

  defp filter_clauses(query, %Filter{} = filter),
    do: Filter.Ecto.apply_clauses(query, filter, Bindings.get(:savings))

  # The customer's traffic: everything except ixway's own calls — extraction
  # and classification escalations — which appear in the
  # statement once, as the consumed line. The class list is Eligibility's,
  # the single owner of "which classes are ixway talking to itself." The
  # chains list deliberately stays on the full scope — self-traffic rows are
  # part of what this statement covers, on the other side of the subtraction.
  defp customer_scope(from, to, filter) do
    from r in scope(from, to, filter),
      where: r.request_class not in ^Eligibility.self_traffic_classes()
  end

  defp since_scope(nil), do: from(r in RequestRecord)
  defp since_scope(since), do: from(r in RequestRecord, where: r.requested_at >= ^since)
end
