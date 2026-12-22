defmodule Ixway.Observe.CacheEconomics do
  @moduledoc """
  Provider-reported prompt-cache activity and its recorded charges.

  This read-side report groups settled requests by backend, resolved model,
  client dialect, and cost basis. A missing cache field is not a zero. Token
  totals count reported fields only, and `observed` discloses their coverage.
  ReqLLM-translated zero cache fields are treated as unverified because the
  library may synthesize them without provider cache telemetry.
  Dollar amounts come only from complete request prices and their recorded
  line items. Subscription traffic, including managed Codex, remains
  `subscription_unallocated`; its reported tokens never acquire API list
  dollars here. Reads are a provider-reported cache hit, not a claim that
  ixway saved a counterfactual amount.
  """

  import Ecto.Query

  alias Ixway.Observe.RequestRecord
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @doc "Summarizes provider-reported prompt-cache use and recorded charges within the filter."
  @spec report(Filter.t()) :: [map()]
  def report(%Filter{} = filter) do
    from(r in RequestRecord,
      as: :request,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      group_by: [r.backend_id, r.resolved_model, r.ingress_dialect, r.cost_basis],
      select: %{
        backend: r.backend_id,
        model: r.resolved_model,
        dialect: r.ingress_dialect,
        cost_basis: r.cost_basis,
        requests: count(r.id),
        explicit_marked: filter(count(r.id), r.prompt_cache_outcome == "explicit_marked"),
        explicit_skipped: filter(count(r.id), r.prompt_cache_outcome == "explicit_skipped"),
        observed:
          filter(
            count(r.id),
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
            )
          ),
        hits:
          filter(
            count(r.id),
            fragment("coalesce((?->>'cache_read_tokens')::bigint, 0) > 0", r.usage)
          ),
        unpriced: filter(count(r.id), is_nil(r.cost_usd)),
        read_tokens: sum(fragment("coalesce((?->>'cache_read_tokens')::integer, 0)", r.usage)),
        write_tokens: sum(fragment("coalesce((?->>'cache_write_tokens')::integer, 0)", r.usage)),
        write_5m_tokens:
          sum(fragment("coalesce((?->>'cache_write_5m_tokens')::integer, 0)", r.usage)),
        write_1h_tokens:
          sum(fragment("coalesce((?->>'cache_write_1h_tokens')::integer, 0)", r.usage)),
        read_usd:
          type(
            sum(
              fragment(
                "case when ? is not null then coalesce((select sum((line->>'usd')::numeric) from jsonb_array_elements(coalesce(?, '[]'::jsonb)) as line where line->>'usage_type' = 'cache_read'), 0) else 0 end",
                r.cost_usd,
                r.cost_line_items
              )
            ),
            :decimal
          ),
        write_usd:
          type(
            sum(
              fragment(
                "case when ? is not null then coalesce((select sum((line->>'usd')::numeric) from jsonb_array_elements(coalesce(?, '[]'::jsonb)) as line where line->>'usage_type' = 'cache_write'), 0) else 0 end",
                r.cost_usd,
                r.cost_line_items
              )
            ),
            :decimal
          ),
        write_5m_usd:
          type(
            sum(
              fragment(
                "case when ? is not null then coalesce((select sum((line->>'usd')::numeric) from jsonb_array_elements(coalesce(?, '[]'::jsonb)) as line where line->>'usage_type' = 'cache_write_5m'), 0) else 0 end",
                r.cost_usd,
                r.cost_line_items
              )
            ),
            :decimal
          ),
        write_1h_usd:
          type(
            sum(
              fragment(
                "case when ? is not null then coalesce((select sum((line->>'usd')::numeric) from jsonb_array_elements(coalesce(?, '[]'::jsonb)) as line where line->>'usage_type' = 'cache_write_1h'), 0) else 0 end",
                r.cost_usd,
                r.cost_line_items
              )
            ),
            :decimal
          )
      }
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:requests))
    |> Repo.all()
    |> Enum.sort_by(&{-&1.requests, &1.backend || "", &1.model || ""})
  end
end
