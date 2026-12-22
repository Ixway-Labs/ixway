defmodule Ixway.Bench.Page do
  @moduledoc """
  Renders `docs/performance.md` from the published `docs/performance.json` snapshot.

  ## Why the page is generated

  The page states measurements and their method together. It is a pure
  function of the committed
  report: `mix bench.page` regenerates it without re-running anything, and
  the diff being empty is the check that they still agree.

  The page carries no "generated file" marker: the public site indexes a
  guide's raw Markdown, comments included, and the bench tasks are maintainer
  tooling. `Ixway.Bench.PageTest` fails on a hand edit and names the command
  that regenerates the page.

  Measurements are read from the report; method and limitations describe the
  harness. Regeneration does not run a benchmark or qualify the current source.

  ## Two report files, and why

  `bench/overhead.json` is the output of *every* local run and is gitignored
  for that reason — it changes whenever anyone benchmarks anything, and
  tracking it would make every run a diff.

  `docs/performance.json` is the **published snapshot**: the one run the page
  speaks for, written only when someone passes `--page`. Committing it is
  what makes the page reproducible from a fresh clone, which is what makes
  "regenerate; the diff is empty" a check CI can run rather than a claim
  about one developer's machine. Publishing is therefore a deliberate act,
  not whatever the last local run happened to leave behind.
  """

  @snapshot_path "docs/performance.json"
  @page_path "docs/performance.md"

  @doc "Where the page is written."
  @spec page_path() :: Path.t()
  def page_path, do: @page_path

  @doc "Where the published snapshot lives — the report the page speaks for."
  @spec report_path() :: Path.t()
  def report_path, do: @snapshot_path

  @doc "Reads the published snapshot."
  @spec read_report!(Path.t()) :: map()
  # Bench-harness paths: module constants by default, overridable only so
  # the tests can point at a fixture. Nothing here is reachable from a
  # request — these run under `mix`, not under the endpoint.
  # sobelow_skip ["Traversal.FileModule"]
  def read_report!(path \\ @snapshot_path), do: path |> File.read!() |> Jason.decode!()

  @doc """
  Publishes a run: writes the snapshot and the page rendered from it.

  Both, always, in that order — a page without the snapshot it came from
  cannot be regenerated or checked, and a snapshot without its page is a
  published number nobody can read.
  """
  @spec publish!(map()) :: Path.t()
  def publish!(report) do
    write_snapshot!(report)
    write!(report)
  end

  @doc "Renders and writes the page; returns the path written."
  @spec write!(map(), Path.t()) :: Path.t()
  # Bench-harness paths: module constants by default, overridable only so
  # the tests can point at a fixture. Nothing here is reachable from a
  # request — these run under `mix`, not under the endpoint.
  # sobelow_skip ["Traversal.FileModule"]
  def write!(report, path \\ @page_path) do
    File.write!(path, render(report))
    path
  end

  defp write_snapshot!(report) do
    File.write!(@snapshot_path, Jason.encode!(report, pretty: true) <> "\n")
  end

  @doc "Renders the page for a report."
  @spec render(map()) :: iodata()
  def render(report) do
    meta = report["meta"] || %{}
    ttft = report["ttft_ms"] || %{}
    chunk = report["per_chunk_ms"] || %{}
    concurrent = report["concurrent_ttft_ms"] || %{}

    """
    # ixway performance

    Measured #{meta["measured_at"]} on OTP #{meta["otp"]} / Elixir #{meta["elixir"]}, #{meta["schedulers"]} schedulers.

    This page describes that recorded run. Regeneration preserves its numbers
    and date; it does not remeasure the current checkout. The report format
    records no source SHA, so this snapshot alone cannot qualify an exact release
    or later features.

    ## The numbers

    | Metric | p50 | p99 |
    |---|---|---|
    | **Gateway-added TTFT** | #{fmt_ms(ttft["added_p50"])} | #{fmt_ms(ttft["added_p99"])} |
    | **Gateway-added per-chunk relay latency** | #{fmt_ms(chunk["added_p50"])} | #{fmt_ms(chunk["added_p99"])} |
    | Direct-to-stub TTFT (the control arm) | #{fmt_ms(get_in(ttft, ["direct", "p50"]))} | #{fmt_ms(get_in(ttft, ["direct", "p99"]))} |
    | Through-ixway TTFT | #{fmt_ms(get_in(ttft, ["proxied", "p50"]))} | #{fmt_ms(get_in(ttft, ["proxied", "p99"]))} |

    Proxied-over-direct TTFT ratio, p50: **#{fmt_ratio(ttft["ratio_p50"])}**. Under #{meta["concurrency"]} simultaneous
    streams per path, that ratio is **#{fmt_ratio(concurrent["ratio_p50"])}** (direct #{fmt_ms(get_in(concurrent, ["direct", "p50"]))}, proxied
    #{fmt_ms(get_in(concurrent, ["proxied", "p50"]))}).

    #{sustained_section(report["sustained"])}
    ## The method, in one paragraph

    A canned SSE stream of #{meta["chunks_per_stream"]} chunks is fetched twice: **directly from a local stub
    provider**, and **through ixway fronting that same stub**, on one machine, in one
    process, with the two paths **interleaved request by request** (#{meta["iterations"]} pairs). The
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
    """
  end

  defp sustained_section(nil) do
    """
    ## Under sustained load

    Not measured in this run (`--skip-sustained`).
    """
  end

  defp sustained_section(sustained) do
    """
    ## Under sustained load

    #{sustained["offered_rps"]} requests per second offered for #{div(sustained["duration_ms"], 1000)} seconds, **open loop** — arrivals are
    scheduled, not gated on the previous request finishing, so a gateway that begins to
    starve receives the same traffic rather than politely less of it.

    | | |
    |---|---|
    | Success rate | #{fmt_rate(sustained["success_rate"])} (#{sustained["succeeded"]}/#{sustained["requests"]}) |
    | Achieved throughput | #{sustained["achieved_rps"]} rps |
    | TTFT under load | p50 #{fmt_ms(get_in(sustained, ["ttft_ms", "p50"]))}, p99 #{fmt_ms(get_in(sustained, ["ttft_ms", "p99"]))} |
    | Peak RSS | #{fmt_mb(sustained["peak_rss_mb"])} (from a #{fmt_mb(sustained["baseline_rss_mb"])} baseline, growth #{fmt_mb(sustained["rss_growth_mb"])}) |
    | Harness schedule slip | p50 #{fmt_ms(get_in(sustained, ["schedule_slip_ms", "p50"]))}, max #{fmt_ms(get_in(sustained, ["schedule_slip_ms", "max"]))} |
    | Backend behaviour | #{backend_description(sustained["stub_profile"])} |

    Schedule slip is the harness auditing itself: if the launcher could not keep to its
    own arrival schedule, the offered rate was not the rate, and every number in this
    table should be read with that in mind.
    """
  end

  defp backend_description(%{"kind" => "none"}),
    do: "instant stub (no injected latency or failures)"

  defp backend_description(%{"kind" => "profile"} = profile) do
    latency =
      case profile["latency_ms"] do
        %{"p50" => p50, "p90" => p90, "p99" => p99} ->
          "latency p50/p90/p99 #{p50}/#{p90}/#{p99}ms"

        _absent ->
          "no injected latency"
      end

    failures =
      case profile["failure_rate"] do
        rate when is_number(rate) and rate > 0 ->
          ", #{Float.round(rate * 100, 2)}% injected failures"

        _none ->
          ""
      end

    "misbehaving stub — #{latency}#{failures}"
  end

  defp backend_description(_absent), do: "unrecorded"

  defp fmt_ms(nil), do: "—"
  defp fmt_ms(value), do: "#{value}ms"

  defp fmt_mb(nil), do: "—"
  defp fmt_mb(value), do: "#{value}MB"

  defp fmt_ratio(nil), do: "—"
  defp fmt_ratio(value), do: "#{value}×"

  defp fmt_rate(nil), do: "—"
  defp fmt_rate(value), do: "#{Float.round(value * 100, 2)}%"
end
