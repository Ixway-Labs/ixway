defmodule Ixway.Observe.Displacement do
  @moduledoc """
  What contention actually cost, measured backwards from recorded traffic.

  The gateway records `inflight_at_dispatch` — the queue depth a request *faced*
  at its backend, read before taking its own lease — on the same row as the
  TTFT it went on to experience. That pairing is unreconstructable after the
  fact, which is why it has been accumulating from the start with nothing
  reading it. This reads it.

  ## A retrospective, deliberately

  There is no model here and no prediction. The predictive displacement-cost
  model does not exist yet (ADR-0010 keeps admission control out of the diversion
  decision until it exists), and
  the research this rests on is blunt that nobody has formulated it rigorously.
  This report exists to answer the cheaper question first: *did contention cost
  anything worth modelling?* On a cloud backend the answer is usually no, and
  finding that out from a query is better than finding it out from a model.

  ## The estimator, and the bias it refuses

  Per backend, the baseline is the median TTFT of requests dispatched into an
  empty queue. Each deeper level's median is compared against it, and the
  difference multiplied by the requests that faced that depth.

  **Differences are carried signed.** A depth whose median came in *faster*
  than the baseline contributes a negative number rather than a zero. Clamping
  each level at zero is how you manufacture a displacement figure out of
  sampling noise: with enough thinly-populated depths, a backend under no
  contention at all reports a confident positive cost. A backend that is
  genuinely uncontended should report approximately nothing, and it does.

  Medians rather than means, because TTFT is long-tailed and one cold start
  would otherwise become a fleet-wide finding. Request counts ship beside every
  level so a reader can discount the thin ones themselves.

  ## What it cannot say

  **Who did the displacing.** The row records how many requests were in flight,
  not which. Attributing delay to the *class* that caused it needs concurrent
  request identity, which is not recorded, so what is broken down by class here
  is delay **suffered**, not delay **caused**. Reporting the second from this
  data would be an invention.

  **What the delay was worth.** Converting waiting to dollars needs a
  value-of-time term that is a business input, not a measurement. Time is
  reported; the reader supplies the rest.
  """

  import Ecto.Query

  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @type level :: %{
          depth: non_neg_integer(),
          requests: non_neg_integer(),
          ttft_p50_ms: float() | nil,
          added_ms: float() | nil
        }

  @type backend :: %{
          backend_id: String.t(),
          requests: non_neg_integer(),
          uncontended_requests: non_neg_integer(),
          baseline_ttft_p50_ms: float() | nil,
          contended_requests: non_neg_integer(),
          added_ms_total: float() | nil,
          added_ms_per_contended: float() | nil,
          levels: [level()]
        }

  @type report :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          backends: [backend()],
          suffered_by_class: [map()],
          measurable?: boolean()
        }

  @doc """
  The displacement retrospective for a window.

  A backend with no requests dispatched into an empty queue has no baseline to
  compare against, and is reported with `baseline_ttft_p50_ms: nil` rather than
  dropped — "we could not measure this one" is a different statement from "this
  one cost nothing".
  """
  @spec report(from :: DateTime.t(), to :: DateTime.t()) :: report()
  def report(%DateTime{} = from, %DateTime{} = to) do
    backends = from |> levels(to) |> Enum.group_by(& &1.backend_id) |> Enum.map(&summarize/1)

    %{
      from: from,
      to: to,
      backends: Enum.sort_by(backends, &(&1.added_ms_total || 0), :desc),
      suffered_by_class: suffered_by_class(from, to),
      measurable?: Enum.any?(backends, &(&1.baseline_ttft_p50_ms != nil))
    }
  end

  # One grouped query: median TTFT and volume at every {backend, depth} the
  # window saw. Everything after this is arithmetic.
  defp levels(from, to) do
    Repo.all(
      from r in scope(from, to),
        group_by: [r.backend_id, r.inflight_at_dispatch],
        select: %{
          backend_id: r.backend_id,
          depth: r.inflight_at_dispatch,
          requests: count(r.id),
          ttft_p50_ms:
            fragment(
              "percentile_cont(0.5) WITHIN GROUP (ORDER BY EXTRACT(EPOCH FROM (? - ?)) * 1000)",
              r.first_byte_at,
              r.requested_at
            )
        }
    )
  end

  defp summarize({backend_id, levels}) do
    levels = Enum.sort_by(levels, & &1.depth)
    baseline = Enum.find(levels, &(&1.depth == 0))
    baseline_ms = baseline && baseline.ttft_p50_ms

    levels = Enum.map(levels, &add_delta(&1, baseline_ms))
    contended = Enum.filter(levels, &(&1.depth > 0))
    contended_requests = contended |> Enum.map(& &1.requests) |> Enum.sum()
    added_total = total_added(contended, baseline_ms)

    %{
      backend_id: backend_id,
      requests: levels |> Enum.map(& &1.requests) |> Enum.sum(),
      uncontended_requests: (baseline && baseline.requests) || 0,
      baseline_ttft_p50_ms: baseline_ms,
      contended_requests: contended_requests,
      added_ms_total: added_total,
      added_ms_per_contended: per_request(added_total, contended_requests),
      levels: Enum.map(levels, &Map.delete(&1, :backend_id))
    }
  end

  defp add_delta(level, nil), do: Map.put(level, :added_ms, nil)

  defp add_delta(%{ttft_p50_ms: nil} = level, _baseline), do: Map.put(level, :added_ms, nil)

  defp add_delta(level, baseline_ms) do
    # Signed. See the moduledoc: clamping here is what turns noise into a
    # finding.
    Map.put(level, :added_ms, level.ttft_p50_ms - baseline_ms)
  end

  defp total_added(_contended, nil), do: nil

  defp total_added(contended, _baseline) do
    contended
    |> Enum.reject(&is_nil(&1.added_ms))
    |> Enum.reduce(0.0, fn level, total -> total + level.added_ms * level.requests end)
  end

  defp per_request(nil, _requests), do: nil
  defp per_request(_total, 0), do: nil
  defp per_request(total, requests), do: total / requests

  # Delay *suffered*, never delay caused — the row knows its own class and its
  # own queue depth, and nothing about who else was in the queue.
  defp suffered_by_class(from, to) do
    Repo.all(
      from r in scope(from, to),
        where: r.inflight_at_dispatch > 0,
        group_by: r.request_class,
        select: %{
          request_class: r.request_class,
          requests: count(r.id),
          mean_depth: avg(r.inflight_at_dispatch),
          ttft_p50_ms:
            fragment(
              "percentile_cont(0.5) WITHIN GROUP (ORDER BY EXTRACT(EPOCH FROM (? - ?)) * 1000)",
              r.first_byte_at,
              r.requested_at
            )
        }
    )
    |> Enum.sort_by(& &1.requests, :desc)
  end

  defp scope(from, to) do
    from r in RequestRecord,
      where: r.requested_at >= ^from and r.requested_at < ^to,
      where: not is_nil(r.first_byte_at) and not is_nil(r.inflight_at_dispatch)
  end
end
