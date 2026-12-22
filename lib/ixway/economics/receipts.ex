defmodule Ixway.Economics.Receipts do
  @moduledoc "Key-owned settlement read model. A request total is never reconstructed from partial lines."
  import Ecto.Query
  alias Ixway.Observe.{RequestRecord, SubscriptionValue}
  alias Ixway.Pricing.UndeclaredPrice
  alias Ixway.Repo

  @doc "Reads a settled receipt only for the key that owns the request."
  @spec fetch(key_id :: binary(), id :: binary()) :: {:ok, map()} | {:error, :not_found}
  def fetch(key_id, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %RequestRecord{} = row <-
           Repo.one(from r in RequestRecord, where: r.id == ^uuid and r.virtual_key_id == ^key_id) do
      {:ok, present(row)}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Presents settlement evidence and withholds totals when attempts or cost lines are incomplete."
  @spec present(row :: RequestRecord.t()) :: map()
  def present(row) do
    decision = row.routing_decision || %{}
    features = decision["feature_values"] || %{}
    usage = row.usage || %{}
    attempts = decision["attempts"] || []
    uncertain_attempts = Enum.count(attempts, &possibly_billed?/1) > 1

    complete = usage_complete?(usage, row.interrupted)

    receipt = %{
      "schema_version" => "1",
      "request_id" => row.id,
      "state" => "settled",
      "requested_model" => row.requested_model,
      "route" => %{"model" => row.resolved_model, "backend" => row.backend_id},
      "quote" => features["quote"],
      "usage" => usage,
      "usage_complete" => complete,
      "cost" => cost(row, complete, uncertain_attempts),
      "savings_billing" => %{
        "state" => "provisional",
        "agreement_id" =>
          get_in(row.counterfactual || %{}, ["inputs", "billing", "agreement", "id"]),
        "reason" => "requires_approved_period_statement"
      },
      "status" => row.status,
      "interrupted" => row.interrupted,
      "completed_at" => row.completed_at,
      "attempt_count" => length(attempts),
      "tariffs" => get_in(features, ["economics", "tariffs"])
    }

    # A subscription row the policy already estimated carries the estimate
    # as its cost; any other subscription row gets the read-time comparison.
    if UndeclaredPrice.subscription?(row) and row.cost_basis != UndeclaredPrice.estimated_basis(),
      do: Map.put(receipt, "api_equivalent", api_equivalent(row, complete, uncertain_attempts)),
      else: receipt
  end

  # The comparison is calculated from the installed API catalog when the
  # receipt is read. It is never a subscription charge or a ledger line.
  defp api_equivalent(row, complete, uncertain_attempts) do
    estimate =
      if complete and not uncertain_attempts, do: SubscriptionValue.request_estimate(row)

    {state, amount, reason} =
      case estimate do
        %{unpriced: false, cost_usd: %Decimal{} = amount} ->
          {"estimated", decimal(amount), nil}

        %{reference_error: reason} ->
          {"unknown", nil, to_string(reason)}

        nil ->
          {"unknown", nil, unavailable_reference_reason(row, uncertain_attempts)}
      end

    %{
      "state" => state,
      "amount" => amount,
      "currency" => "USD",
      "basis" => "api_catalog_token_equivalent",
      "billed" => false,
      "reference_provider" => estimate && estimate.reference_provider,
      "reference_source" => estimate && estimate.reference_source,
      "reason" => reason,
      "excludes" => ["subscription_fee", "api_tool_fees", "api_storage_fees"]
    }
  end

  defp unavailable_reference_reason(_row, true), do: "earlier_attempt_usage_unknown"

  defp unavailable_reference_reason(%{status: status}, false) when status != "ok",
    do: "request_not_successful"

  defp unavailable_reference_reason(%{interrupted: true}, false), do: "interrupted"
  defp unavailable_reference_reason(_row, false), do: "incomplete_usage"

  defp usage_complete?(usage, interrupted) do
    usage["usage_complete"] == true or
      (is_nil(usage["usage_complete"]) and interrupted != true and
         is_integer(usage["input_tokens"]) and is_integer(usage["output_tokens"]))
  end

  defp cost(row, complete, uncertain_attempts) do
    priced = billable_cost?(row, complete, uncertain_attempts)
    floor = partial_floor(row, complete, uncertain_attempts)

    %{
      # An estimate the pricing policy supplied is never a known cost (ADR-0300).
      "state" =>
        cond do
          priced and row.cost_basis == UndeclaredPrice.estimated_basis() -> "estimated"
          priced -> "known"
          floor -> "partial"
          true -> "unknown"
        end,
      "amount" => if(priced, do: decimal(row.cost_usd), else: floor),
      "currency" => "USD",
      "basis" => row.cost_basis || row.cost_provenance,
      "invoice_verified" => false,
      "coverage" => coverage(uncertain_attempts, floor),
      "reason" => reason(row, complete, uncertain_attempts),
      "line_items" => row.cost_line_items || [],
      "details" => row.cost_breakdown
    }
  end

  # ADR-0277: tokens and metered fees priced, a fee the catalogue prices left
  # unmetered. The amount is a floor, never a total.
  defp partial_floor(%{cost_basis: "catalog_partial"} = row, true, false),
    do: (row.cost_breakdown || %{})["priced_usd"]

  defp partial_floor(_row, _complete, _uncertain_attempts), do: nil

  defp coverage(true, _floor), do: "final_attempt_only"
  defp coverage(false, nil), do: "request"
  defp coverage(false, _floor), do: "tokens_and_metered_fees"

  defp billable_cost?(row, complete, uncertain_attempts),
    do:
      row.cost_basis != "subscription_unallocated" and complete and row.unpriced == false and
        not is_nil(row.cost_usd) and not uncertain_attempts

  defp possibly_billed?(%{"outcome" => %{"kind" => kind}})
       when kind in ~w(relayed upstream_status saturated connect_error), do: true

  defp possibly_billed?(%{"outcome" => "relayed"}), do: true

  defp possibly_billed?(%{"outcome" => [kind | _]})
       when kind in ~w(upstream_status saturated connect_error), do: true

  defp possibly_billed?(_), do: false
  defp reason(_, _, true), do: "earlier_attempt_cost_unknown"
  defp reason(_, false, _), do: "incomplete_usage"
  defp reason(%{cost_basis: "subscription_unallocated"}, _, _), do: "subscription_unallocated"

  defp reason(%{unpriced: true, cost_breakdown: details}, _, _),
    do: (details || %{})["reason"] || "unpriced"

  defp reason(_, _, _), do: nil
  defp decimal(nil), do: nil
  defp decimal(value), do: Decimal.to_string(value, :normal)
end
