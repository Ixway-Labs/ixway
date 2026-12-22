# ixway performance

Measured 2026-08-07T03:03:27.462775Z on OTP 29 / Elixir 1.20.3, 14 schedulers.

This page describes that recorded run. Regeneration preserves its numbers
and date; it does not remeasure the current checkout. The report format
records no source SHA, so this snapshot alone cannot qualify an exact release
or later features.

## The numbers

| Metric | p50 | p99 |
|---|---|---|
| **Gateway-added TTFT** | 0.141ms | 0.364ms |
| **Gateway-added per-chunk relay latency** | 0.003ms | 0.003ms |
| Direct-to-stub TTFT (the control arm) | 0.116ms | 0.176ms |
| Through-ixway TTFT | 0.257ms | 0.54ms |

Proxied-over-direct TTFT ratio, p50: **2.22×**. Under 20 simultaneous
streams per path, that ratio is **3.18×** (direct 0.94ms, proxied
2.986ms).

## Under sustained load

100 requests per second offered for 10 seconds, **open loop** — arrivals are
scheduled, not gated on the previous request finishing, so a gateway that begins to
starve receives the same traffic rather than politely less of it.

| | |
|---|---|
| Success rate | 100.0% (1000/1000) |
| Achieved throughput | 100.1 rps |
| TTFT under load | p50 0.577ms, p99 0.88ms |
| Peak RSS | 188.9MB (from a 185.1MB baseline, growth 3.8MB) |
| Harness schedule slip | p50 0.0ms, max 0.001ms |
| Backend behaviour | instant stub (no injected latency or failures) |

Schedule slip is the harness auditing itself: if the launcher could not keep to its
own arrival schedule, the offered rate was not the rate, and every number in this
table should be read with that in mind.

## The method, in one paragraph

A canned SSE stream of 202 chunks is fetched twice: **directly from a local stub
provider**, and **through ixway fronting that same stub**, on one machine, in one
process, with the two paths **interleaved request by request** (200 pairs). The
shared host controls hardware differences and interleaving reduces host drift.
Added TTFT subtracts each arm's percentile; it is not a percentile of per-pair
differences. Per-chunk latency divides the total-duration percentile difference
by the fixture's chunk count. The gate is
the p50; the p99 is reported, not gated.

## What this is not

- **Not an end-to-end latency claim.** The upstream here is a local stub answering
  instantly. Real provider latency, request upload and client backpressure need
  their own measurements; these figures cannot predict them.
- **Not a throughput claim for your hardware.** The sustained lane's rate is what
  this run offered, not a discovered ceiling.
- **No competitor measurement is in this snapshot.** It establishes no
  comparative speed claim.
- **Client-side differences and server intervals differ.** The bench uses
  loopback client timings. `ixway_gateway_added_ttft_seconds` measures request
  arrival through upstream dispatch, including body reads. The relay counters
  measure time inside client chunk writes, including backpressure. See
  [metrics](metrics.md) before comparing these boundaries.

## Observing your own traffic

Inspect the server-side intervals on a running deployment:

```
curl -s localhost:4000/metrics | grep -E 'added_ttft|relay_seconds'
```

`ixway_gateway_added_ttft_seconds` and the
`ixway_gateway_relay_seconds_total` / `ixway_gateway_relay_chunks_total` pair are
useful for observing overhead and client backpressure. They are not the paired
benchmark's percentile differences and cannot reproduce this snapshot.

## Reproducing

The gateway benchmark is part of the source repository, not the release
image. From a source checkout it reruns the paired and sustained lanes and
gates each run against the ceilings committed in `bench/budget.json`; the
[testing guide](testing.md#gateway-and-routing-benchmarks) has the commands.

Those ceilings are a **ratchet against regression, not a
target** ([ADR-0014](adr/architecture-decisions.md#adr-0014)). Lowering one after
a genuine improvement is encouraged; raising one requires saying why.
