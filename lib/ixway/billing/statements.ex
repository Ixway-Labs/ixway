defmodule Ixway.Billing.Statements do
  @moduledoc """
  Frozen quarterly savings statements, qualified independently of dashboard estimates.

  Every row in the project period participates, including negative savings and
  Ixway overhead. Missing costs, ambiguous attempts, missing approvals, or a
  reconciliation difference hold the entire statement provisional. Evidence is
  an explicit, jointly approved attestation, never an inferred provider invoice.
  A late ledger row changes the digest, and `current?/2` then reports the
  statement as needing an adjustment.

  No new statement can be proposed (ADR-0303): `Ixway.Billing.Terms` refuses
  the kind. This module keeps the statements earlier releases recorded
  verifiable. `preview/3` re-runs a quarter against an existing agreement and
  `current?/2` compares the result with the frozen report, fee fields
  included.

  ## The fee formula is frozen

  `finish/4` computes the savings-share fee exactly as the statements that
  exist were computed: net = baseline − spend − gateway use; billable =
  max(0, net); fee = billable × the agreement's share rate. A changed formula
  would make every recorded statement read as needing an adjustment, so it
  must not change. A different commercial model is a new methodology, not an
  edit here.
  """
  import Ecto.Query
  alias Ixway.Billing.{Authority, Captured, Document, Governance, Terms}
  alias Ixway.Economics.Tariffs
  alias Ixway.Observe.{Chain, RequestRecord}
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.Config

  @doc "Qualifies one full quarter against the selected approved agreement and supplied evidence."
  @spec preview(String.t(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def preview(scope, params, actor) when is_map(params) do
    with :ok <- Authority.authorize(actor, scope, "view"),
         true <- Map.keys(params) -- ~w(agreement_id from to evidence) == [],
         {:ok, agreement} <- Governance.get(scope, params["agreement_id"], actor),
         true <- agreement.kind == "agreement" and agreement.state in ~w(active retired),
         true <- Governance.approved?(agreement),
         {:ok, from, 0} <- Terms.datetime(params["from"]),
         {:ok, to, 0} <- Terms.datetime(params["to"]),
         true <- quarter?(from, to),
         true <- covered?(agreement, from, to) do
      {:ok, facts} =
        Repo.transaction(fn ->
          from(r in RequestRecord,
            where: r.project_id == ^scope and r.requested_at >= ^from and r.requested_at < ^to,
            order_by: [asc: r.requested_at, asc: r.id]
          )
          |> Repo.stream(max_rows: 500)
          |> Enum.reduce(initial(), &accumulate(&1, &2, agreement))
        end)

      {:ok, finish(facts, agreement, params, to)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_statement_period}
    end
  end

  def preview(_, _, _), do: {:error, :invalid_statement_period}

  @doc "Compares the frozen report with a fresh preview using the actor’s current access."
  @spec current?(Document.t(), String.t()) :: boolean()
  def current?(doc, actor) do
    case preview(doc.scope_id, doc.body["request"], actor) do
      {:ok, report} -> report == doc.body["report"]
      _ -> false
    end
  end

  @doc "Builds a statement view for the actor with its current document state."
  @spec present(Document.t(), String.t()) :: map()
  def present(doc, actor) do
    data = Governance.snapshot(doc) |> Map.put("state", doc.state)

    if doc.kind == "statement" and doc.state == "active",
      do:
        Map.put(
          data,
          "reconciliation_status",
          if(current?(doc, actor), do: "current", else: "requires_adjustment")
        ),
      else: data
  end

  defp initial do
    %{
      requests: 0,
      customer_requests: 0,
      overhead_requests: 0,
      actual: Decimal.new(0),
      baseline: Decimal.new(0),
      overhead: Decimal.new(0),
      reasons: %{},
      routes: %{},
      digest: Config.fingerprint("billing-period-v1")
    }
  end

  defp accumulate(row, facts, agreement) do
    facts = %{
      facts
      | requests: facts.requests + 1,
        digest:
          Config.fingerprint(
            {facts.digest, row.id, row.row_hash, row.cost_usd, row.counterfactual}
          )
    }

    own = row.request_class in Eligibility.self_traffic_classes()
    counter = if own, do: :overhead_requests, else: :customer_requests
    facts = Map.update!(facts, counter, &(&1 + 1))
    billing = get_in(row.counterfactual || %{}, ["inputs", "billing", "agreement"])

    cond do
      not captured_agreement?(billing, agreement) -> reason(facts, "agreement_not_captured")
      not valid_hash?(row) -> reason(facts, "ledger_hash_unverified")
      ambiguous_attempts?(row) -> reason(facts, "attempt_costs_unresolved")
      true -> accumulate_priced(row, facts, own)
    end
  end

  defp captured_agreement?(%{"body" => %{"actual_tariffs" => actuals}} = captured, agreement)
       when is_map(actuals) do
    expected = Governance.snapshot(agreement)
    expected = update_in(expected, ["body", "actual_tariffs"], &Map.take(&1, Map.keys(actuals)))
    captured == expected
  end

  defp captured_agreement?(_, _), do: false

  defp accumulate_priced(row, facts, own) do
    case Captured.reproduce(row) do
      {:ok, amounts} ->
        route = Tariffs.key(%{backend: row.backend_id, model: row.resolved_model})

        facts = %{
          facts
          | routes: Map.update(facts.routes, route, amounts.cost, &Decimal.add(&1, amounts.cost))
        }

        if own do
          %{facts | overhead: Decimal.add(facts.overhead, amounts.cost)}
        else
          %{
            facts
            | actual: Decimal.add(facts.actual, amounts.cost),
              baseline: Decimal.add(facts.baseline, amounts.baseline)
          }
        end

      {:error, reason} ->
        reason(facts, to_string(reason))
    end
  end

  # Version 5 adds the provider-reported serving fields (ADR-0295); the
  # statement's own inputs are unchanged, so both encodings qualify a row.
  defp valid_hash?(%{hash_version: version} = row) when version in [4, 5] do
    # The writer and chain verifier use schemaless UUID bytes, while this
    # reader loads Ecto UUID strings. Preserve the historical hash encoding.
    fields =
      Enum.reduce([:virtual_key_id, :project_id], Map.from_struct(row), fn key, fields ->
        Map.update!(fields, key, &dump_id/1)
      end)

    Chain.row_hash(fields, version) == row.row_hash
  end

  defp valid_hash?(_), do: false

  defp dump_id(nil), do: nil
  defp dump_id(value), do: Ecto.UUID.dump!(value)

  defp ambiguous_attempts?(row) do
    observation = get_in(row.counterfactual || %{}, ["inputs", "billing", "observation"]) || %{}

    row.status != "ok" or observation["interrupted"] != false or observation["successful"] != true or
      observation["attempts"] not in [0, 1]
  end

  # Frozen (ADR-0303): see the moduledoc before changing anything below.
  defp finish(facts, agreement, params, to) do
    facts = if facts.customer_requests == 0, do: reason(facts, "no_customer_traffic"), else: facts

    facts =
      if DateTime.diff(DateTime.utc_now(), to) < 3600,
        do: reason(facts, "period_not_closed"),
        else: facts

    facts =
      if valid_evidence?(params["evidence"], facts),
        do: facts,
        else: reason(facts, "reconciliation_or_quality_evidence_missing")

    net = facts.baseline |> Decimal.sub(facts.actual) |> Decimal.sub(facts.overhead)
    positive = Decimal.max(net, Decimal.new(0))
    {:ok, rate} = Terms.decimal(agreement.body["share_rate"])
    ready = map_size(facts.reasons) == 0

    %{
      "eligibility" => if(ready, do: "ready_for_approval", else: "provisional"),
      "reasons" => facts.reasons,
      "currency" => "USD",
      "scope_id" => agreement.scope_id,
      "agreement_id" => agreement.id,
      "agreement_revision" => agreement.revision,
      "requests" => facts.requests,
      "customer_requests" => facts.customer_requests,
      "overhead_requests" => facts.overhead_requests,
      "rows_digest" => facts.digest,
      "baseline_priced_subtotal_usd" => money(facts.baseline),
      "actual_priced_subtotal_usd" => money(facts.actual),
      "overhead_priced_subtotal_usd" => money(facts.overhead),
      "reconciliation_routes" => Map.new(facts.routes, fn {k, v} -> {k, money(v)} end),
      "net_savings_usd" => if(ready, do: money(net)),
      "billable_savings_usd" => if(ready, do: money(positive)),
      "share_rate" => agreement.body["share_rate"],
      "share_usd" => if(ready, do: money(Decimal.mult(positive, rate))),
      "methodology" => agreement.body["methodology"]
    }
  end

  defp valid_evidence?(%{"routes" => routes} = evidence, facts) when is_map(routes) do
    Enum.all?(~w(reconciliation_ref quality_ref completeness_ref), &Terms.text?(evidence[&1])) and
      is_binary(evidence["sha256"]) and Regex.match?(~r/\A[a-f0-9]{64}\z/, evidence["sha256"]) and
      Enum.sort(Map.keys(routes)) == Enum.sort(Map.keys(facts.routes)) and
      Enum.all?(routes, fn {route, amount} ->
        case Terms.decimal(amount) do
          {:ok, value} -> Decimal.equal?(value, facts.routes[route])
          _ -> false
        end
      end)
  end

  defp valid_evidence?(_, _), do: false

  defp covered?(agreement, from, to) do
    {:ok, start, _} = DateTime.from_iso8601(agreement.body["effective_from"])
    {:ok, stop, _} = DateTime.from_iso8601(agreement.body["effective_to"])
    DateTime.compare(start, from) != :gt and DateTime.compare(stop, to) != :lt
  end

  defp quarter?(from, to) do
    from.day == 1 and from.month in [1, 4, 7, 10] and
      Time.compare(DateTime.to_time(from), ~T[00:00:00]) == :eq and
      DateTime.compare(DateTime.shift(from, month: 3), to) == :eq
  end

  defp reason(facts, key), do: %{facts | reasons: Map.update(facts.reasons, key, 1, &(&1 + 1))}
  defp money(value), do: value |> Decimal.normalize() |> Decimal.to_string(:normal)
end
