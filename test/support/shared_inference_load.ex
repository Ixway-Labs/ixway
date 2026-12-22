defmodule Ixway.Bench.SharedInference do
  @moduledoc false
  alias Ixway.Bench.Sustained

  # Four seconds at 5 RPS for B, with 20 RPS for A in the middle two seconds.
  def arrivals(call) do
    {outcomes, delays, elapsed} =
      Sustained.arrivals(100, 40_000, [], fn n ->
        phase = phase(n)

        cond do
          rem(n, 5) == 0 -> timed(call, n, :b, phase)
          phase == :burst -> timed(call, n, :a, phase)
          true -> :idle
        end
      end)

    requests =
      for {request, {start_delay, _}} <- Enum.zip(outcomes, delays),
          request != :idle,
          do: Map.put(request, :start_delay_us, start_delay)

    {requests, elapsed}
  end

  defp phase(n) when n < 25, do: :before
  defp phase(n) when n < 75, do: :burst
  defp phase(_), do: :after

  defp timed(call, n, tenant, phase) do
    start = System.monotonic_time(:microsecond)
    request = call.(n, tenant)
    Map.merge(request, %{phase: phase, response_us: System.monotonic_time(:microsecond) - start})
  end

  def timings(requests) do
    requests
    |> Enum.group_by(&{&1.phase, &1.tenant})
    |> Enum.sort()
    |> Enum.map(fn {{phase, tenant}, samples} ->
      times = samples |> Enum.map(& &1.response_us) |> Enum.sort()

      %{
        phase: phase,
        tenant: tenant,
        completed: Enum.count(samples, &(&1.status == 200)),
        offered: length(samples),
        p95_response_us: Enum.at(times, ceil(length(times) * 0.95) - 1),
        worst_start_delay_us: Enum.max_by(samples, & &1.start_delay_us).start_delay_us
      }
    end)
  end

  # Independent observation on this arm's synthetic database. Sample accepted
  # claims awaiting their atomic ledger/receipt pair, including one final sample.
  def observe(connection, tenants) do
    initial = Map.new(tenants, fn {id, _} -> {id, %{peak: 0, oldest_us: 0, final: 0}} end)
    Task.async(fn -> sample(connection, tenants, initial, 0) end)
  end

  def finish(observer) do
    send(observer.pid, :finish)
    Task.await(observer, 5_000)
  end

  @debt """
  SELECT c.tenant_id::text, count(*),
    ceil(extract(epoch FROM statement_timestamp() - min(c.accepted_at)) * 1000000)::bigint
  FROM public.tenant_dispatch_claims c WHERE c.tenant_id=ANY($1::text[]::uuid[])
    AND NOT EXISTS (SELECT FROM public.gateway_requests g JOIN public.usage_receipts r USING(tenant_id,id)
      WHERE (g.tenant_id,g.tenant_storage_era,g.id)=(c.tenant_id,c.storage_era,c.id))
  GROUP BY c.tenant_id
  """
  defp sample(connection, tenants, previous, count) do
    next = observation(connection, previous)

    receive do
      :finish ->
        last = observation(connection, next)

        %{
          samples: count + 2,
          interval_ms: 100,
          tenants: Map.new(tenants, fn {id, name} -> {name, Map.fetch!(last, id)} end)
        }
    after
      100 -> sample(connection, tenants, next, count + 1)
    end
  end

  defp observation(connection, previous) do
    %{rows: rows} = Postgrex.query!(connection, @debt, [Map.keys(previous)])
    pending = Map.new(rows, fn [id, depth, age] -> {id, {depth, age}} end)

    Map.new(previous, fn {id, observed} ->
      {depth, age} = Map.get(pending, id, {0, 0})

      {id,
       %{peak: max(depth, observed.peak), oldest_us: max(age, observed.oldest_us), final: depth}}
    end)
  end
end
