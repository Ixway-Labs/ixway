defmodule Ixway.Observe.SubscriptionValue do
  @moduledoc """
  Illustrative API-equivalent value of subscription traffic.

  The comparison uses the installed API catalog across the selected window
  and groups by workflow version, backend, and resolved model. It prices only
  complete successful usage with known input cache semantics. Missing cache
  fields are never presented as telemetry coverage; the estimate uses the
  reported components and discloses that limitation. This read never changes
  billed spend, savings, or the hash-chained ledger.
  """

  import Ecto.Query

  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing.{SubscriptionReference, UndeclaredPrice}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @doc "Prices one complete subscription request against the installed API catalog."
  @spec request_estimate(RequestRecord.t()) :: map() | nil
  def request_estimate(%RequestRecord{} = request) do
    case UndeclaredPrice.subscription?(request) && request do
      %RequestRecord{
        status: "ok",
        interrupted: false,
        resolved_model: model,
        input_includes_cached: includes,
        usage: %{"input_tokens" => input, "output_tokens" => output} = usage
      }
      when is_binary(model) and is_boolean(includes) and is_integer(input) and
             is_integer(output) ->
        if usage["usage_complete"] != false,
          do:
            SubscriptionReference.price(
              request.backend_id,
              model,
              Map.put(usage, "input_includes_cached", includes),
              %{}
            )

      _ ->
        nil
    end
  end

  # Subscription rows, whatever the subscription pricing policy recorded
  # for them (ADR-0300).
  defp subscription_rows,
    do:
      dynamic(
        [request: r],
        r.cost_basis == "subscription_unallocated" or
          fragment("?->'undeclared_price'->>'traffic' = 'subscription'", r.cost_breakdown)
      )

  @doc "Estimates subscription traffic’s API-equivalent value for the filtered requests at the supplied time."
  @spec report(Filter.t(), DateTime.t()) :: [map()]
  def report(%Filter{} = filter, at \\ DateTime.utc_now()) do
    base =
      from(r in RequestRecord,
        as: :request,
        left_join: k in assoc(r, :virtual_key),
        as: :key,
        where: ^subscription_rows(),
        select: %{
          id: r.id,
          backend: r.backend_id,
          model: r.resolved_model,
          application: r.application_name,
          workflow: r.workflow_name,
          version: r.workflow_version,
          eligible:
            r.status == "ok" and r.interrupted == false and
              not is_nil(r.input_includes_cached) and
              fragment("?->>'input_tokens' is not null", r.usage) and
              fragment("?->>'output_tokens' is not null", r.usage) and
              fragment("coalesce(?->>'usage_complete', 'true') <> 'false'", r.usage),
          cache_reported:
            fragment(
              "coalesce(?->>'cache_read_tokens', ?->>'cache_write_tokens', ?->>'cache_write_5m_tokens', ?->>'cache_write_1h_tokens') is not null and (coalesce(?, '') <> 'req_llm' or coalesce((?->>'cache_read_tokens')::bigint, 0) + coalesce((?->>'cache_write_tokens')::bigint, 0) + coalesce((?->>'cache_write_5m_tokens')::bigint, 0) + coalesce((?->>'cache_write_1h_tokens')::bigint, 0) > 0)",
              r.usage,
              r.usage,
              r.usage,
              r.usage,
              r.egress_path,
              r.usage,
              r.usage,
              r.usage,
              r.usage
            ),
          input:
            fragment(
              "case when ? then greatest((?->>'input_tokens')::bigint - coalesce((?->>'cache_read_tokens')::bigint, 0) - coalesce((?->>'cache_write_tokens')::bigint, 0) - coalesce((?->>'cache_write_5m_tokens')::bigint, 0) - coalesce((?->>'cache_write_1h_tokens')::bigint, 0), 0) else (?->>'input_tokens')::bigint end",
              r.input_includes_cached,
              r.usage,
              r.usage,
              r.usage,
              r.usage,
              r.usage,
              r.usage
            ),
          output: fragment("(?->>'output_tokens')::bigint", r.usage),
          read: fragment("coalesce((?->>'cache_read_tokens')::bigint, 0)", r.usage),
          write: fragment("coalesce((?->>'cache_write_tokens')::bigint, 0)", r.usage),
          write_5m: fragment("coalesce((?->>'cache_write_5m_tokens')::bigint, 0)", r.usage),
          write_1h: fragment("coalesce((?->>'cache_write_1h_tokens')::bigint, 0)", r.usage)
        }
      )
      |> Filter.Ecto.apply(filter, Bindings.get(:requests), at)

    from(v in subquery(base),
      group_by: [v.backend, v.model, v.application, v.workflow, v.version],
      select: %{
        backend: v.backend,
        model: v.model,
        application: v.application,
        workflow: v.workflow,
        version: v.version,
        requests: count(v.id),
        eligible: filter(count(v.id), v.eligible),
        cache_reported: filter(count(v.id), v.eligible and v.cache_reported),
        input: filter(sum(v.input), v.eligible),
        output: filter(sum(v.output), v.eligible),
        read: filter(sum(v.read), v.eligible),
        write: filter(sum(v.write), v.eligible),
        write_5m: filter(sum(v.write_5m), v.eligible),
        write_1h: filter(sum(v.write_1h), v.eligible)
      }
    )
    |> Repo.all()
    |> Enum.map(&price_group/1)
    |> Enum.sort_by(&{-&1.requests, &1.workflow || "", &1.model || ""})
  end

  defp price_group(group) do
    counts =
      for key <- [:input, :output, :read, :write, :write_5m, :write_1h], into: %{} do
        {key, count(Map.fetch!(group, key))}
      end

    group = Map.merge(group, counts)

    usage = %{
      "input_tokens" => group.input,
      "output_tokens" => group.output,
      "cache_read_tokens" => group.read,
      "cache_write_tokens" => group.write,
      "cache_write_5m_tokens" => group.write_5m,
      "cache_write_1h_tokens" => group.write_1h,
      "input_includes_cached" => false,
      "usage_complete" => true
    }

    costing = price_usage(group, usage)

    {estimated, priced, average, lines} =
      case costing do
        %{unpriced: false, cost_usd: usd, line_items: lines} ->
          {usd, group.eligible, Decimal.div(usd, group.eligible), lines}

        _ ->
          {nil, 0, nil, []}
      end

    Map.merge(group, %{
      estimated_usd: estimated,
      priced_requests: priced,
      average_usd: average,
      line_items: lines,
      reference_provider: costing && costing.reference_provider,
      reference_source: costing && costing.reference_source,
      unpriced_reason: reference_error(group, costing)
    })
  end

  defp price_usage(%{eligible: eligible, model: model, backend: backend}, usage)
       when eligible > 0 and is_binary(model),
       do: SubscriptionReference.price(backend, model, usage)

  defp price_usage(_group, _usage), do: nil

  defp reference_error(%{eligible: 0}, _), do: :incomplete_usage
  defp reference_error(_group, %{reference_error: reason}), do: reason
  defp reference_error(_group, _), do: :no_api_catalog_model

  defp count(nil), do: 0
  defp count(%Decimal{} = value), do: Decimal.to_integer(value)
  defp count(value) when is_integer(value), do: value
end
