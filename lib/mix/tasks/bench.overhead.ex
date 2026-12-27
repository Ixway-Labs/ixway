defmodule Mix.Tasks.Bench.Overhead do
  @shortdoc "Measures gateway overhead: added TTFT, per-chunk relay latency, concurrency"

  @moduledoc """
  The overhead benchmark: a paired run measuring the same canned SSE
  stream fetched **directly from a local stub provider** and **through the
  gateway fronting that stub**, on the same machine in the same process, with
  the two paths **interleaved request by request** so that both see the same
  instantaneous host load. The paired design cancels host speed and the
  interleaving cancels host *drift*, which is what makes the reported deltas
  and ratios comparable across machines — and what lets CI gate on them.

  Three metrics: added TTFT, added per-chunk relay latency (the
  sneaky one), and behavior under concurrent streams. Results print as a
  table and are written to `bench/overhead.json`.

  ## The sustained lane

  A fourth measurement runs beside the paired ones:
  `Ixway.Bench.Sustained` offers a fixed arrival rate for a fixed duration
  and gates on **success rate** and **peak RSS**, which are absolute rather
  than paired — nothing meaningful is "direct peak RSS". This is the
  ADR-0015 lesson (defects that surface only under sustained traffic) turned
  into CI, and an axis that comparable gateway harnesses, such as Bifrost's,
  already measure. It can be given a misbehaving backend
  (`--stub-profile loaded_local`) so the sustained numbers are measured
  against something that behaves like a provider.

  For a fixed-RPS single point rather than a paired ratio, `mix
  bench.capacity` runs the sustained lane as a ramp instead — see its
  moduledoc.

  ## The shaped lane

  Request shaping is a body mutation on the hot path, so its cost is
  measured on a lane of its own. A second paired run fetches a real
  tool_result-heavy fixture turn (`Ixway.Bench.Rig.shaped_body!/0`, ~400KB)
  three ways, interleaved: directly from the stub, through the gateway as
  passthrough, and through the gateway **asking for shaping** via the
  bench's shaping policy. The `shaped_*` ceilings gate the shaped arm
  against the direct one with the same added/ratio definitions as the
  passthrough lanes; the shaped-minus-passthrough difference is reported
  beside them as the isolated cost of shaping. The passthrough lanes above
  never request shaping, so their ceilings cannot absorb its cost.

  The lane arms the lossy `extractive_text` family
  (`Ixway.Bench.Rig`), so it folds rather than only scanning: five of the
  fixture's six `tool_result` blocks are replaced. The fold is cold once
  per run and the verdict memo serves every request after it, which is what
  the shipped hot path does too — so the report prints what the fold did
  (`shaped lane folds: …`, measured once outside the lane by
  `Rig.shaped_fold!/1`, and carried in the report's `shaped.fold`) rather
  than leaving the reader to assume from the lane's name. Read
  `shaping_p50` with care: the fixture's `metadata.user_id` names a session,
  so the "unshaped" arm resolves a metadata-source session and shapes too —
  the ungated shaped-minus-unshaped delta is ~0 by construction, and only
  the gated shaped-vs-direct comparison means anything. `bench/budget.json`
  says the same where the ceilings are.

  ## The routed lane

  ADR-0081's strategies reorder an intent's candidates on the request path,
  and decision 7 asks for the enforced ones to be measured on a `routed_*`
  lane with its own ceiling and a watched red run. A third paired run sends
  the same heavy fixture turn (`Ixway.Bench.Rig.routed_body!/0`) three ways,
  interleaved: directly from the stub, through the gateway naming an
  **explicit model**, and through the gateway naming an **`auto` intent**
  whose two class-declared tiers are ranked by
  `Ixway.Gateway.Routing.Stage` in `mode: :enforce` with the session pin off.
  `routed_ttft_added_p50_ms` gates routed-against-direct with the passthrough
  lanes' definitions, and `routed_concurrent_ttft_ratio_p50` gates the same
  pair under 20 simultaneous streams — the regression class a sequential p50
  cannot see is a strategy serialized behind a process, which is why every
  other lane here carries a concurrent ceiling too. `routing_p50` (routed minus the
  explicit-model arm) rides alongside as the isolated cost of the decision,
  reported and not gated, as does the lane's per-chunk figure: routing is a
  pre-dispatch decision that never touches the relay. Both gateway arms carry
  a `shape: false` policy, so this lane is not quietly re-measuring the
  shaped one.

  The run prints what the strategy decided (`routed lane decides: …`,
  measured once outside the lane by `Ixway.Bench.Rig.routed_decision!/0` and
  carried in the report's `routed.decision`) for the reason the shaped lane
  prints its fold: a lane named for ranking that had stopped ranking would
  produce numbers just as confidently.

  ## The routed_external lane

  ADR-0082 decision 7: `Ixway.Gateway.Routing.External` in `call: :inline`
  makes a **synchronous HTTP call inside `rank/3`**, which is known to fail
  the passthrough ceiling outright — so it is priced on a lane of its own,
  against a stub Switchyard with a fixed, documented latency rather than a
  live one CI could not depend on. A fourth paired run sends the same
  heavy fixture turn (`Ixway.Bench.Rig.routed_external_body!/0`) three ways,
  interleaved: direct from the stub, through the gateway naming an explicit
  model, and through the gateway naming the bench's `ixway/bench-external`
  intent — two class-declared tiers, ranked by `External` through the real
  `Client.HTTP` against `Ixway.Bench.Switchyard` (2ms per decision, or 50ms
  under `--regression external_stall`).

  `routed_external_ttft_added_p50_ms` gates routed_external-against-direct;
  `external_routing_p50` (routed_external minus the explicit-model arm) is
  the isolated cost of the hop, reported and not gated, as is the lane's
  concurrent ratio. Read this lane **beside** the routed one, not against a
  ceiling: the difference between them is the price of leaving the VM, which
  is the finding decision 7 asked for.

  The run prints what the strategy decided *and how many times the stub was
  hit* (`routed_external lane decides: …`). The hit count is not decoration:
  every way inline mode can fail to make its call — an unset `base_url`, a
  refused connection, a body the codec rejects, a target key matching no
  candidate — is a well-formed declared-order fallback with a full table of
  numbers behind it.

  ## The classified lane

  ADR-0089 decision 5: `Ixway.Gateway.Routing.Classifier` in `call: :blocking`
  makes a **synchronous judge call inside `rank/3`**, and decision 5 asks for
  it to be priced on its own lane with its own ceiling and a watched red run,
  "so the passthrough lanes never absorb its cost". A fifth paired run sends
  the same heavy fixture turn (`Ixway.Bench.Rig.classified_body!/0`) three
  ways, interleaved: direct from the stub, through the gateway naming an
  explicit model, and through the gateway naming the bench's
  `ixway/bench-classified` intent — two class-declared tiers ranked by the
  Classifier through the shipped `Client.Loopback`. That client authenticates
  with an ETS-only `role: routing` key, traverses the bench gateway, and sends
  an explicit judge model to the local StubProvider, which answers a fixed
  `p_solve` of 0.9 after 2ms (50ms under `--regression classifier_stall`).

  Two things make this lane different from the four above it, and both are
  ADR-0089 decision 4:

    * **Every request carries a session id of its own.** Blocking classifies
      a session *once* — the verdict is cached and every later turn of that
      session is the memory read `:deferred` does — so a lane with one fixed
      session would pay the judge on request one and measure an ETS lookup
      two hundred times after it. What is gated here is a session's *first*
      request, which is the only request that costs anything.
    * **The run prints the judge-call count**, and it should equal the
      classified requests the lane made. A count of one is the lane above,
      silently.

  `classified_ttft_added_p50_ms` gates classified-against-direct;
  `classifier_routing_p50` (classified minus the explicit-model arm) is the
  isolated cost of the classification, reported and not gated, as is the
  lane's concurrent ratio. The 2ms is the *judge's* share and is a constant,
  not a claim: an operator's own judge is a model call, and ADR-0089 §Context
  puts an independent read of one near 700ms per turn. What the ceiling
  prices is the whole shipped loopback path around that deterministic model
  response: encode, internal auth, gateway dispatch, decode and cache write.

  Consent is armed through the environment (`IXWAY_ROUTING_CLASSIFIER_ON_PATH`,
  set by `Ixway.Bench.Rig`) the way the shaped lane arms shaping, because
  `call: :blocking` is refused at intent load without it. A run that could not
  arm it aborts at `Rig.start!/2` rather than measuring a declined strategy.

  ## The stored lane

  A Responses request can continue state the provider stored. Ixway looks up
  who created every id it names before it dispatches, then records the
  reply's own id. A sixth paired run fetches a Responses stream
  (`Ixway.Bench.StoredLane`) directly and through the gateway: one parent
  response and fifty item references per request, all owned by the bench
  key's project. `stored_*` holds it to the passthrough lane's ceilings.

  The lookup shows in TTFT; the write follows the last byte and shows in the
  per-chunk figure. The run prints how many replies were recorded, which
  should equal the proxied requests the lane made.

  ## Proving the gates can fail

  `--regression leak|postgres_touch|starve|shape_stall|trace_stall|economic_admission_stall|router_stall|external_stall|classifier_stall|stored_stall`
  arms a deliberate
  hot-path regression in the bench harness (never in the endpoint) so a red
  run can be produced on demand and re-produced later. See
  `Ixway.Bench.Regression`.

  ## What this measures — the relay hot path, in isolation

  The observation pipeline's telemetry handler is detached for the duration
  of the run (and re-attached after) by `Ixway.Bench.Rig`, shared with `mix
  bench.capacity`: the pipeline needs a database, and its cost is measured by
  its own telemetry, not by this ratchet — what's gated here is the relay
  itself. The detach is *verified*: if the handler id the producer exports is
  not attached, the bench aborts rather than measure the wrong thing. It did
  exactly that silently for a while — the bench detached a stale
  handler id, ignored the `{:error, :not_found}`, and every "hot path" number
  quietly included the full observation pipeline plus a Writer error storm
  from a bench key that exists only in ETS. A no-op handler
  stays attached so telemetry *dispatch* cost remains in the measurement.

      mix bench.overhead
      mix bench.overhead --iterations 100 --concurrency 10
      mix bench.overhead --check
      mix bench.overhead --check --profile ci
      mix bench.overhead --rps 200 --duration 20 --stub-profile healthy
      mix bench.overhead --skip-sustained --page
      mix bench.overhead --regression leak --rps 60 --duration 5
      mix bench.overhead --check --regression external_stall
      mix bench.overhead --check --regression classifier_stall

  `--check` is the armed ratchet: it compares the run against the ceilings in
  `bench/budget.json` and exits non-zero when one is exceeded. Those ceilings
  guard against work returning to the request path, not against microseconds —
  see the rationale recorded in the budget file itself.

  `--page` **publishes** the run: it writes `docs/performance.json` (the
  snapshot the page speaks for) and renders `docs/performance.md` from it.
  Both are committed, so `mix bench.page` reproduces the page byte for byte
  from a fresh clone without re-running anything. `bench/overhead.json` is
  the output of every run and stays gitignored — publishing is a deliberate
  act, not whatever the last local run left behind.

  `--profile ci` selects the looser `ci_ceilings` set. The paired design
  cancels host speed but not host *contention*, and a shared runner degrades
  the gateway's extra hops more than the stub's single hop, so a single ceiling
  would have to be loose enough to leave a development machine effectively
  ungated.
  """

  use Mix.Task

  alias Ixway.Bench.{Budget, Page, Rig, StoredLane, StubProvider, Sustained}

  @requirements ["app.start"]

  @default_iterations 200
  @default_concurrency 20
  @default_rps 100
  @default_duration_s 10
  @concurrent_rounds 5
  @warmup 20

  @impl Mix.Task
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args,
        strict: [
          iterations: :integer,
          concurrency: :integer,
          check: :boolean,
          profile: :string,
          rps: :integer,
          duration: :integer,
          stub_profile: :string,
          skip_sustained: :boolean,
          regression: :string,
          page: :boolean
        ]
      )

    iterations = opts[:iterations] || @default_iterations
    concurrency = opts[:concurrency] || @default_concurrency
    regression = Rig.parse_regression!(opts[:regression])
    stub_profile = Rig.parse_stub_profile!(opts[:stub_profile])

    rig = Rig.start!(regression, stub_profile)

    try do
      run_bench(rig, iterations, concurrency, stub_profile, opts)
    after
      Rig.stop!(regression, rig.keepalive)
    end
  end

  defp run_bench(rig, iterations, concurrency, stub_profile, opts) do
    %{stub_url: stub_url, gateway_url: gateway_url, token: token} = rig

    body =
      Jason.encode!(%{
        "model" => Rig.model(),
        "max_tokens" => 256,
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "bench"}]
      })

    direct = fn -> timed_stream(stub_url <> "/v1/messages", Rig.stub_headers(), body) end

    proxied = fn ->
      timed_stream(gateway_url <> "/v1/messages", Rig.gateway_headers(token), body)
    end

    Mix.shell().info("passthrough lanes:")
    arms = interleaved([direct: direct, proxied: proxied], iterations, concurrency)
    report = build_report(arms, iterations, concurrency)

    report = Map.put(report, "shaped", shaped_lane(rig, iterations, concurrency))

    report = Map.put(report, "routed", routed_lane(rig, iterations, concurrency))

    report =
      Map.put(report, "routed_external", routed_external_lane(rig, iterations, concurrency))

    report = Map.put(report, "classified", classified_lane(rig, iterations, concurrency))

    report = Map.put(report, "stored", stored_lane(rig, iterations, concurrency))

    report = Map.put(report, "sustained", sustained(gateway_url, token, body, stub_profile, opts))

    File.mkdir_p!("bench")
    File.write!("bench/overhead.json", Jason.encode!(report, pretty: true))

    print(report)
    Mix.shell().info("\nwritten to bench/overhead.json")

    if opts[:page] do
      path = Page.publish!(report)
      Mix.shell().info("published #{Page.report_path()} and #{path}")
    end

    if opts[:check], do: check!(report, opts[:profile] || "local")
  end

  # Every arm of a paired lane, **interleaved** rather than phase-by-phase:
  # running every direct request and then every proxied one lets host-load
  # drift between the phases masquerade as gateway overhead, which on a shared
  # runner showed up as 2.5x run-to-run swings on identical code. Alternating
  # puts every arm under the same instantaneous load, so what survives the
  # subtraction is the gateway and not the weather.
  defp interleaved(arms, iterations, concurrency) do
    names = Keyword.keys(arms)
    empty = Map.new(names, &{&1, []})

    Mix.shell().info("  warming up (#{@warmup} requests per arm)...")
    for {_name, run} <- arms, _ <- 1..@warmup, do: run.()

    Mix.shell().info("  sequential: #{iterations} interleaved #{Enum.join(names, "/")}...")

    seq =
      Enum.reduce(1..iterations, empty, fn _i, acc ->
        Enum.reduce(arms, acc, fn {name, run}, acc -> Map.update!(acc, name, &[run.() | &1]) end)
      end)

    # The same interleaving argument applies here, at batch granularity: a
    # whole batch has to run at once for the numbers to mean "under
    # concurrency", so the alternation grain is the batch, not the request.
    # The original design ran ALL direct batches then ALL proxied ones, which
    # reinstated exactly the phase-drift artifact the sequential loop above
    # exists to cancel. Several rounds rather than one so the
    # ratcheted p50 stands on rounds x concurrency samples per arm (100 at
    # the defaults) instead of a single batch.
    Mix.shell().info(
      "  concurrent: #{@concurrent_rounds} alternating rounds of " <>
        "#{concurrency} simultaneous streams per arm..."
    )

    conc =
      Enum.reduce(1..@concurrent_rounds, empty, fn _round, acc ->
        Enum.reduce(arms, acc, fn {name, run}, acc ->
          Map.update!(acc, name, &(concurrent(run, concurrency) ++ &1))
        end)
      end)

    Map.new(names, &{&1, %{seq: seq[&1], conc: conc[&1]}})
  end

  # The shaped lane: the heavy fixture body fetched direct, through the
  # gateway as passthrough, and through the gateway asking for shaping. Gated
  # on shaped-vs-direct with the passthrough lanes' definitions; the
  # shaped-minus-passthrough delta rides alongside as the isolated cost of
  # shaping, reported and not gated.
  defp shaped_lane(rig, iterations, concurrency) do
    %{stub_url: stub_url, gateway_url: gateway_url, token: token} = rig
    %{bytes: body, fixture: fixture, tool_result_blocks: blocks} = Rig.shaped_body!()

    Mix.shell().info(
      "shaped lane: #{fixture} (#{byte_size(body)} bytes, #{blocks} tool_result blocks)"
    )

    fold = Rig.shaped_fold!(rig.key_id)

    direct = fn -> timed_stream(stub_url <> "/v1/messages", Rig.stub_headers(), body) end

    unshaped = fn ->
      timed_stream(gateway_url <> "/v1/messages", Rig.gateway_headers(token), body)
    end

    shaped = fn ->
      timed_stream(gateway_url <> "/v1/messages", Rig.shaped_headers(token), body)
    end

    arms =
      interleaved([direct: direct, unshaped: unshaped, shaped: shaped], iterations, concurrency)

    unshaped_ttft = percentiles(arms.unshaped.seq, :ttft_us)
    shaped_ttft = percentiles(arms.shaped.seq, :ttft_us)

    arms
    |> paired_metrics(:direct, :shaped)
    |> put_in(["ttft_ms", "unshaped"], to_ms(unshaped_ttft))
    |> put_in(["ttft_ms", "shaping_p50"], ms(shaped_ttft.p50 - unshaped_ttft.p50))
    |> put_in(
      ["concurrent_ttft_ms", "unshaped"],
      to_ms(percentiles(arms.unshaped.conc, :ttft_us))
    )
    |> Map.merge(%{
      "fixture" => fixture,
      "body_bytes" => byte_size(body),
      "tool_result_blocks" => blocks,
      "fold" => Map.new(fold, fn {key, value} -> {to_string(key), stringify(value)} end)
    })
  end

  # The routed lane: the same heavy body fetched direct, through the gateway
  # naming an explicit model, and through the gateway naming the bench's
  # `auto` intent — which is the only arm a strategy runs for. Gated on
  # routed-vs-direct with the passthrough lanes' definitions; the
  # routed-minus-explicit difference rides alongside as the isolated cost of
  # the decision, reported and not gated.
  defp routed_lane(rig, iterations, concurrency) do
    %{stub_url: stub_url, gateway_url: gateway_url, token: token} = rig
    %{bytes: routed_body, fixture: fixture} = Rig.routed_body!()
    %{bytes: explicit_body} = Rig.shaped_body!()

    Mix.shell().info(
      "routed lane: #{fixture} (#{byte_size(routed_body)} bytes) as #{Rig.routed_intent()}"
    )

    decision = Rig.routed_decision!()

    direct = fn -> timed_stream(stub_url <> "/v1/messages", Rig.stub_headers(), explicit_body) end

    unrouted = fn ->
      timed_stream(gateway_url <> "/v1/messages", Rig.unrouted_headers(token), explicit_body)
    end

    routed = fn ->
      timed_stream(gateway_url <> "/v1/messages", Rig.routed_headers(token), routed_body)
    end

    arms =
      interleaved([direct: direct, unrouted: unrouted, routed: routed], iterations, concurrency)

    unrouted_ttft = percentiles(arms.unrouted.seq, :ttft_us)
    routed_ttft = percentiles(arms.routed.seq, :ttft_us)

    arms
    |> paired_metrics(:direct, :routed)
    |> put_in(["ttft_ms", "unrouted"], to_ms(unrouted_ttft))
    |> put_in(["ttft_ms", "routing_p50"], ms(routed_ttft.p50 - unrouted_ttft.p50))
    |> put_in(
      ["concurrent_ttft_ms", "unrouted"],
      to_ms(percentiles(arms.unrouted.conc, :ttft_us))
    )
    |> Map.merge(%{
      "fixture" => fixture,
      "body_bytes" => byte_size(routed_body),
      "intent" => Rig.routed_intent(),
      "decision" => Map.new(decision, fn {key, value} -> {to_string(key), stringify(value)} end)
    })
  end

  # Direct, through an explicit model, and through the bench's External intent
  # — the only arm making a synchronous call out of `rank/3`. Gated against
  # direct; minus-explicit rides alongside as the isolated hop cost, reported
  # and not gated.
  #
  # The control arm is the routed lane's own, deliberately: sharing it is what
  # makes `external_routing_p50` and `routing_p50` comparable, which is the
  # whole reason both lanes exist.
  defp routed_external_lane(rig, iterations, concurrency) do
    %{stub_url: stub_url, gateway_url: gateway_url, token: token} = rig
    %{bytes: external_body, fixture: fixture} = Rig.routed_external_body!()
    %{bytes: explicit_body} = Rig.shaped_body!()

    Mix.shell().info(
      "routed_external lane: #{fixture} (#{byte_size(external_body)} bytes) as " <>
        "#{Rig.routed_external_intent()} -> #{rig.switchyard_url} (stub Switchyard, " <>
        "#{rig.switchyard_latency_ms}ms per decision)"
    )

    decision = Rig.routed_external_decision!()

    direct = fn -> timed_stream(stub_url <> "/v1/messages", Rig.stub_headers(), explicit_body) end

    unrouted = fn ->
      timed_stream(gateway_url <> "/v1/messages", Rig.unrouted_headers(token), explicit_body)
    end

    routed_external = fn ->
      timed_stream(
        gateway_url <> "/v1/messages",
        Rig.routed_external_headers(token),
        external_body
      )
    end

    arms =
      interleaved(
        [direct: direct, unrouted: unrouted, routed_external: routed_external],
        iterations,
        concurrency
      )

    unrouted_ttft = percentiles(arms.unrouted.seq, :ttft_us)
    external_ttft = percentiles(arms.routed_external.seq, :ttft_us)

    arms
    |> paired_metrics(:direct, :routed_external)
    |> put_in(["ttft_ms", "unrouted"], to_ms(unrouted_ttft))
    |> put_in(["ttft_ms", "external_routing_p50"], ms(external_ttft.p50 - unrouted_ttft.p50))
    |> put_in(
      ["concurrent_ttft_ms", "unrouted"],
      to_ms(percentiles(arms.unrouted.conc, :ttft_us))
    )
    |> Map.merge(%{
      "fixture" => fixture,
      "body_bytes" => byte_size(external_body),
      "intent" => Rig.routed_external_intent(),
      "route_id" => Rig.routed_external_route_id(),
      "switchyard_url" => rig.switchyard_url,
      "switchyard_latency_ms" => rig.switchyard_latency_ms,
      # Read AFTER the lane has run, so it is the total for the whole run
      # rather than for the decision probe alone. A full table with a hit
      # count of one is a lane that fell back on every measured request.
      "switchyard_hits" => Rig.switchyard_hits(),
      "decision" => Map.new(decision, fn {key, value} -> {to_string(key), stringify(value)} end)
    })
  end

  # As `routed_external_lane/3`, with a judge call out of `rank/3` instead of
  # a socket, and sharing the same control arm for the same reason — three
  # routing decisions over one body through one gateway.
  #
  # What is *not* shared is the treatment arm's session id, which
  # `Rig.classified_headers/1` regenerates per request; every other arm here
  # asserts one fixed id. Without that the lane measures a cache hit.
  defp classified_lane(rig, iterations, concurrency) do
    %{stub_url: stub_url, gateway_url: gateway_url, token: token} = rig
    %{bytes: classified_body, fixture: fixture} = Rig.classified_body!()
    %{bytes: explicit_body} = Rig.shaped_body!()

    Mix.shell().info(
      "classified lane: #{fixture} (#{byte_size(classified_body)} bytes) as " <>
        "#{Rig.classified_intent()} -> #{inspect(Rig.classified_strategy_opts()[:client])} " <>
        "(Loopback to deterministic judge model, p_solve #{Rig.classified_p_solve()} " <>
        "after #{rig.judge_latency_ms}ms)"
    )

    decision = Rig.classified_decision!()

    direct = fn -> timed_stream(stub_url <> "/v1/messages", Rig.stub_headers(), explicit_body) end

    unrouted = fn ->
      timed_stream(gateway_url <> "/v1/messages", Rig.unrouted_headers(token), explicit_body)
    end

    classified = fn ->
      timed_stream(gateway_url <> "/v1/messages", Rig.classified_headers(token), classified_body)
    end

    arms =
      interleaved(
        [direct: direct, unrouted: unrouted, classified: classified],
        iterations,
        concurrency
      )

    unrouted_ttft = percentiles(arms.unrouted.seq, :ttft_us)
    classified_ttft = percentiles(arms.classified.seq, :ttft_us)

    arms
    |> paired_metrics(:direct, :classified)
    |> put_in(["ttft_ms", "unrouted"], to_ms(unrouted_ttft))
    |> put_in(
      ["ttft_ms", "classifier_routing_p50"],
      ms(classified_ttft.p50 - unrouted_ttft.p50)
    )
    |> put_in(
      ["concurrent_ttft_ms", "unrouted"],
      to_ms(percentiles(arms.unrouted.conc, :ttft_us))
    )
    |> Map.merge(%{
      "fixture" => fixture,
      "body_bytes" => byte_size(classified_body),
      "intent" => Rig.classified_intent(),
      "judge_latency_ms" => rig.judge_latency_ms,
      "judge_p_solve" => Rig.classified_p_solve(),
      # Read AFTER the lane has run, so it is the total for the whole run.
      # A full table with a judge-call count of one is a lane whose sessions
      # collided and which measured a cache read (ADR-0089 decision 4).
      "judge_calls" => Rig.judge_calls(),
      "decision" => Map.new(decision, fn {key, value} -> {to_string(key), stringify(value)} end)
    })
  end

  # A Responses continuation, direct and through the gateway. Gated on the
  # passthrough lane's definitions and ceilings, because looking up an owner
  # and recording one are memory operations and must cost no more than that.
  defp stored_lane(rig, iterations, concurrency) do
    body = StoredLane.body()
    before = StoredLane.evidence()
    Mix.shell().info("stored lane: #{before.references} stored ids named per request")

    direct = fn -> timed_stream(rig.stub_url <> "/v1/responses", Rig.stub_headers(), body) end

    proxied = fn ->
      timed_stream(rig.gateway_url <> "/v1/responses", Rig.gateway_headers(rig.token), body)
    end

    [direct: direct, proxied: proxied]
    |> interleaved(iterations, concurrency)
    |> paired_metrics(:direct, :proxied)
    |> Map.merge(%{
      "references" => before.references,
      "recorded" => StoredLane.evidence().recorded - before.recorded,
      "proxied_requests" => @warmup + iterations + @concurrent_rounds * concurrency
    })
  end

  defp stringify(value) when is_atom(value) and not is_boolean(value) and not is_nil(value),
    do: to_string(value)

  defp stringify(value), do: value

  # What the lane's strategy actually decided, measured once outside the
  # measured path (`Ixway.Bench.Rig.routed_decision!/0`). Printed for the
  # reason the fold line above it is printed: "routed lane" says nothing
  # about whether a ranking happened, and a strategy that fell back to
  # declared order would still fill the table.
  defp decision_line(%{"strategy" => nil} = decision) do
    "routed lane decides: nothing — the strategy fell back " <>
      "(#{inspect(decision["fallback"])}); the lane is measuring intent resolution only"
  end

  defp decision_line(decision) do
    "routed lane decides: #{decision["verdict"]} via #{decision["decision_source"]} " <>
      "(confidence #{decision["confidence"]}, threshold #{decision["threshold"]}, " <>
      "#{decision["tool_results_seen"]} tool results) -> #{decision["selected"]}; " <>
      "#{decision["capable_candidates"]} capable / #{decision["efficient_candidates"]} " <>
      "efficient, #{decision["mode"]}, reason #{decision["reason"]}"
  end

  # What the lane's arm actually does to the body, measured once outside the
  # measured path (`Ixway.Bench.Rig.shaped_fold!/1`). Printed because
  # "shaped lane" once said nothing about whether a fold happened, and the
  # ceilings were read as gating one.
  defp fold_line(%{"outcome" => "shaped"} = fold, candidates) do
    "shaped lane folds: #{fold["folded_blocks"]}/#{candidates} blocks, " <>
      "#{delimit(fold["bytes_before"])} -> #{delimit(fold["bytes_after"])} bytes " <>
      "(#{Enum.join(fold["families"], ", ")}) — #{fold["elapsed_ms"]}ms cold, once per run"
  end

  defp fold_line(fold, candidates) do
    "shaped lane folds: none — #{fold["outcome"]} over #{candidates} candidate blocks; " <>
      "the lane is measuring the scan, the memo and the dispatch only"
  end

  defp delimit(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  # The sustained lane runs last on purpose: it is the one lane that leaves
  # the VM materially different from how it found it (peak RSS, warmed
  # allocators, a long-tail of ETS growth), and letting it run first would
  # feed the paired lanes a machine that the numbers do not describe.
  defp sustained(gateway_url, token, body, stub_profile, opts) do
    if opts[:skip_sustained] do
      Mix.shell().info("sustained lane skipped (--skip-sustained)")
      nil
    else
      rps = opts[:rps] || @default_rps
      duration_ms = (opts[:duration] || @default_duration_s) * 1000

      Mix.shell().info("sustained: #{rps} rps for #{div(duration_ms, 1000)}s (open loop)...")

      Sustained.run_isolated(
        url: gateway_url <> "/v1/messages",
        headers: Rig.gateway_headers(token),
        body: body,
        rps: rps,
        duration_ms: duration_ms,
        profile: stub_profile
      )
    end
  end

  # The armed ratchet: printing and the exit code, with the comparison
  # itself in `Ixway.Bench.Budget` where it can be unit-tested. Every metric
  # is printed with its ceiling whether it passed or not, because a check that
  # only speaks on failure says nothing about remaining headroom.
  #
  # Profiles exist because the paired design cancels host speed but not host
  # contention: a shared runner degrades the gateway's extra hops more than the
  # stub's one hop, so a single ceiling would have to be loose enough to leave
  # a development machine effectively ungated.
  defp check!(report, profile) do
    ceilings =
      case Budget.ceilings(profile) do
        {:ok, ceilings} -> ceilings
        {:error, message} -> Mix.raise(message)
      end

    Mix.shell().info("profile: #{profile}")
    Mix.shell().info("ratchet (#{Budget.path()}):")

    outcome = Budget.check(report, ceilings)
    results = elem(outcome, 1)

    for %{metric: metric, measured: measured, ceiling: ceiling, ok?: ok?} <- results do
      Mix.shell().info(
        "  #{if ok?, do: "ok  ", else: "FAIL"}  #{metric}: #{inspect(measured)} <= #{ceiling}"
      )
    end

    case outcome do
      {:ok, _results} ->
        Mix.shell().info("\nratchet OK")

      {:error, results} ->
        Mix.raise(
          "hot-path ratchet exceeded: " <>
            (results
             |> Enum.reject(& &1.ok?)
             |> Enum.map_join("; ", fn %{metric: m, measured: v, ceiling: c} ->
               "#{m} #{inspect(v)} > #{c}"
             end))
        )
    end
  end

  defp timed_stream(url, headers, body) do
    t0 = System.monotonic_time(:microsecond)
    request = Finch.build(:post, url, headers, body)

    {:ok, acc} =
      Finch.stream_while(
        request,
        Ixway.Finch,
        %{first_us: nil, chunks: 0, status: nil},
        fn
          {:status, status}, acc -> {:cont, %{acc | status: status}}
          {:headers, _headers}, acc -> {:cont, acc}
          {:trailers, _trailers}, acc -> {:cont, acc}
          {:data, _data}, acc -> {:cont, on_data(acc)}
        end,
        receive_timeout: 60_000
      )

    if acc.status != 200, do: Mix.raise("bench request failed with status #{acc.status}")

    %{ttft_us: acc.first_us - t0, total_us: System.monotonic_time(:microsecond) - t0}
  end

  defp on_data(%{first_us: nil} = acc) do
    %{acc | first_us: System.monotonic_time(:microsecond), chunks: acc.chunks + 1}
  end

  defp on_data(acc), do: %{acc | chunks: acc.chunks + 1}

  defp concurrent(fun, concurrency) do
    1..concurrency
    |> Task.async_stream(fn _i -> fun.() end,
      max_concurrency: concurrency,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp build_report(arms, iterations, concurrency) do
    meta = %{
      "meta" => %{
        "measured_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "iterations" => iterations,
        "concurrency" => concurrency,
        "concurrent_rounds" => @concurrent_rounds,
        "chunks_per_stream" => length(StubProvider.bench_stream_chunks()),
        "otp" => System.otp_release(),
        "elixir" => System.version(),
        "schedulers" => System.schedulers_online()
      }
    }

    Map.merge(meta, paired_metrics(arms, :direct, :proxied))
  end

  # The three paired metrics for one control/treatment pair of arms, keyed by
  # the arms' names — "direct"/"proxied" for the passthrough lanes, which
  # `Ixway.Bench.Page` and the published snapshot read by those names.
  defp paired_metrics(arms, control, treatment) do
    c_ttft = percentiles(arms[control].seq, :ttft_us)
    t_ttft = percentiles(arms[treatment].seq, :ttft_us)
    c_total = percentiles(arms[control].seq, :total_us)
    t_total = percentiles(arms[treatment].seq, :total_us)
    c_conc = percentiles(arms[control].conc, :ttft_us)
    t_conc = percentiles(arms[treatment].conc, :ttft_us)

    # From the stream's own definition, not a hand-maintained constant — the
    # two disagreed (204 vs 202) for as long as the constant existed. The
    # receive-side count is no substitute: TCP coalescing can merge frames,
    # and the denominator must be identical across both paths.
    bench_chunks = length(StubProvider.bench_stream_chunks())

    %{
      "ttft_ms" => %{
        to_string(control) => to_ms(c_ttft),
        to_string(treatment) => to_ms(t_ttft),
        "added_p50" => ms(t_ttft.p50 - c_ttft.p50),
        "added_p99" => ms(t_ttft.p99 - c_ttft.p99),
        "ratio_p50" => ratio(t_ttft.p50, c_ttft.p50)
      },
      "per_chunk_ms" => %{
        "added_p50" => ms((t_total.p50 - c_total.p50) / bench_chunks),
        "added_p99" => ms((t_total.p99 - c_total.p99) / bench_chunks)
      },
      "concurrent_ttft_ms" => %{
        to_string(control) => to_ms(c_conc),
        to_string(treatment) => to_ms(t_conc),
        "ratio_p50" => ratio(t_conc.p50, c_conc.p50)
      }
    }
  end

  defp percentiles(results, key) do
    sorted = results |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sort()
    count = length(sorted)

    %{
      p50: Enum.at(sorted, div(count * 50, 100)),
      p99: Enum.at(sorted, min(div(count * 99, 100), count - 1))
    }
  end

  defp to_ms(%{p50: p50, p99: p99}), do: %{"p50" => ms(p50), "p99" => ms(p99)}
  defp ms(us), do: Float.round(us / 1000, 3)
  defp ratio(_proxied, direct) when direct <= 0, do: nil
  defp ratio(proxied, direct), do: Float.round(proxied / direct, 2)

  defp print(report) do
    ttft = report["ttft_ms"]
    chunk = report["per_chunk_ms"]
    conc = report["concurrent_ttft_ms"]

    Mix.shell().info("""

    gateway overhead (paired run, local stub — measures ixway, not the internet)

      TTFT p50            direct #{ttft["direct"]["p50"]}ms  proxied #{ttft["proxied"]["p50"]}ms  added #{ttft["added_p50"]}ms (#{ttft["ratio_p50"]}x)
      TTFT p99            direct #{ttft["direct"]["p99"]}ms  proxied #{ttft["proxied"]["p99"]}ms  added #{ttft["added_p99"]}ms
      per-chunk added     p50 #{chunk["added_p50"]}ms  p99 #{chunk["added_p99"]}ms
      concurrent TTFT p50 direct #{conc["direct"]["p50"]}ms  proxied #{conc["proxied"]["p50"]}ms  (#{conc["ratio_p50"]}x)
      concurrent TTFT p99 direct #{conc["direct"]["p99"]}ms  proxied #{conc["proxied"]["p99"]}ms
    """)

    print_shaped(report["shaped"])
    print_routed(report["routed"])
    print_routed_external(report["routed_external"])
    print_classified(report["classified"])
    print_stored(report["stored"])
    print_sustained(report["sustained"])
  end

  # What the Classifier decided, and the two fields no other lane has: how
  # many times the deterministic judge model was asked, and *where the forecast came from*.
  # `blocking_forecast` is a judge call inside `rank/3`, which is what this
  # lane exists to price; `cached_forecast` is the memory read every turn
  # after a session's first, which is what the lane silently becomes if its
  # per-request session ids ever stop being distinct (ADR-0089 decision 4).
  defp decision_classified_line(%{"strategy" => nil} = decision) do
    "classified lane decides: nothing — the strategy fell back " <>
      "(#{inspect(decision["fallback"])}) after #{decision["judge_calls"]} judge call(s); " <>
      "the lane is measuring intent resolution only"
  end

  defp decision_classified_line(%{"verdict" => nil} = decision) do
    "classified lane decides: FALLBACK (#{inspect(decision["fallback"])}) in " <>
      "#{decision["call"]} mode after #{decision["judge_calls"]} judge call(s) -> " <>
      "#{decision["selected"]}; the lane is measuring declared order, not a forecast"
  end

  defp decision_classified_line(decision) do
    "classified lane decides: #{decision["verdict"]} in #{decision["call"]} mode from " <>
      "#{decision["decision_source"]} (p_solve #{decision["p_solve"]}, threshold " <>
      "#{decision["threshold"]}) -> #{decision["selected"]}; " <>
      "#{decision["capable_candidates"]} capable / #{decision["efficient_candidates"]} " <>
      "efficient, #{decision["mode"]}, reason #{decision["reason"]}, " <>
      "#{decision["judge_calls"]} judge call in the probe"
  end

  defp print_classified(classified) do
    ttft = classified["ttft_ms"]
    chunk = classified["per_chunk_ms"]
    conc = classified["concurrent_ttft_ms"]

    Mix.shell().info("""
    classified lane (paired run over #{classified["body_bytes"]} bytes addressed to #{classified["intent"]} — gated classified vs direct)

      #{decision_classified_line(classified["decision"])}
      deterministic judge model answered #{classified["judge_calls"]} forecasts this run, p_solve #{classified["judge_p_solve"]} after #{classified["judge_latency_ms"]}ms each — one per request, because every request is a new session
      prompt #{classified["decision"]["prompt_revision"]}, card #{classified["decision"]["card_revision"]}

      TTFT p50            direct #{ttft["direct"]["p50"]}ms  unrouted #{ttft["unrouted"]["p50"]}ms  classified #{ttft["classified"]["p50"]}ms  added #{ttft["added_p50"]}ms (#{ttft["ratio_p50"]}x)
      TTFT p99            direct #{ttft["direct"]["p99"]}ms  unrouted #{ttft["unrouted"]["p99"]}ms  classified #{ttft["classified"]["p99"]}ms  added #{ttft["added_p99"]}ms
      classification      p50 #{ttft["classifier_routing_p50"]}ms (classified minus explicit model, not gated)
      per-chunk added     p50 #{chunk["added_p50"]}ms  p99 #{chunk["added_p99"]}ms
      concurrent TTFT p50 direct #{conc["direct"]["p50"]}ms  unrouted #{conc["unrouted"]["p50"]}ms  classified #{conc["classified"]["p50"]}ms  (#{conc["ratio_p50"]}x, not gated)
    """)
  end

  # What the External strategy decided, and — the field with no analogue on
  # any other lane — how many times the stub Switchyard was actually called.
  # Every way inline mode can fail to make its hop lands in `:fallback` with
  # a complete table behind it, so the count is the discriminator.
  defp decision_external_line(%{"strategy" => nil} = decision) do
    "routed_external lane decides: nothing — the strategy fell back " <>
      "(#{inspect(decision["fallback"])}) after #{decision["switchyard_hits"]} stub call(s); " <>
      "the lane is measuring intent resolution only"
  end

  defp decision_external_line(%{"verdict" => "fallback"} = decision) do
    "routed_external lane decides: FALLBACK (#{inspect(decision["fallback"])}) in " <>
      "#{decision["call"]} mode after #{decision["switchyard_hits"]} stub call(s) -> " <>
      "#{decision["selected"]}; the lane is measuring declared order, not a join"
  end

  defp decision_external_line(decision) do
    "routed_external lane decides: #{decision["verdict"]} in #{decision["call"]} mode via " <>
      "#{decision["route_id"]} -> #{decision["selected"]} (target key " <>
      "#{decision["selected_key"]}); #{decision["switchyard_hits"]} stub call in the probe, " <>
      "#{decision["mode"]}, reason #{decision["reason"]}"
  end

  defp print_routed_external(external) do
    ttft = external["ttft_ms"]
    chunk = external["per_chunk_ms"]
    conc = external["concurrent_ttft_ms"]

    Mix.shell().info("""
    routed_external lane (paired run over #{external["body_bytes"]} bytes addressed to #{external["intent"]} — gated routed_external vs direct)

      #{decision_external_line(external["decision"])}
      stub Switchyard #{external["switchyard_url"]} answered #{external["switchyard_hits"]} decisions this run at #{external["switchyard_latency_ms"]}ms each

      TTFT p50            direct #{ttft["direct"]["p50"]}ms  unrouted #{ttft["unrouted"]["p50"]}ms  routed_external #{ttft["routed_external"]["p50"]}ms  added #{ttft["added_p50"]}ms (#{ttft["ratio_p50"]}x)
      TTFT p99            direct #{ttft["direct"]["p99"]}ms  unrouted #{ttft["unrouted"]["p99"]}ms  routed_external #{ttft["routed_external"]["p99"]}ms  added #{ttft["added_p99"]}ms
      external routing    p50 #{ttft["external_routing_p50"]}ms (routed_external minus explicit model, not gated)
      per-chunk added     p50 #{chunk["added_p50"]}ms  p99 #{chunk["added_p99"]}ms
      concurrent TTFT p50 direct #{conc["direct"]["p50"]}ms  unrouted #{conc["unrouted"]["p50"]}ms  routed_external #{conc["routed_external"]["p50"]}ms  (#{conc["ratio_p50"]}x, not gated)
    """)
  end

  defp print_routed(routed) do
    ttft = routed["ttft_ms"]
    chunk = routed["per_chunk_ms"]
    conc = routed["concurrent_ttft_ms"]

    Mix.shell().info("""
    routed lane (paired run over #{routed["body_bytes"]} bytes addressed to #{routed["intent"]} — gated routed vs direct)

      #{decision_line(routed["decision"])}

      TTFT p50            direct #{ttft["direct"]["p50"]}ms  unrouted #{ttft["unrouted"]["p50"]}ms  routed #{ttft["routed"]["p50"]}ms  added #{ttft["added_p50"]}ms (#{ttft["ratio_p50"]}x)
      TTFT p99            direct #{ttft["direct"]["p99"]}ms  unrouted #{ttft["unrouted"]["p99"]}ms  routed #{ttft["routed"]["p99"]}ms  added #{ttft["added_p99"]}ms
      routing only        p50 #{ttft["routing_p50"]}ms (routed minus explicit model, not gated)
      per-chunk added     p50 #{chunk["added_p50"]}ms  p99 #{chunk["added_p99"]}ms
      concurrent TTFT p50 direct #{conc["direct"]["p50"]}ms  unrouted #{conc["unrouted"]["p50"]}ms  routed #{conc["routed"]["p50"]}ms  (#{conc["ratio_p50"]}x)
    """)
  end

  defp print_shaped(shaped) do
    ttft = shaped["ttft_ms"]
    chunk = shaped["per_chunk_ms"]
    conc = shaped["concurrent_ttft_ms"]

    Mix.shell().info("""
    shaped lane (paired run over #{shaped["body_bytes"]} bytes, #{shaped["tool_result_blocks"]} tool_result blocks — gated shaped vs direct)

      #{fold_line(shaped["fold"], shaped["tool_result_blocks"])}

      TTFT p50            direct #{ttft["direct"]["p50"]}ms  unshaped #{ttft["unshaped"]["p50"]}ms  shaped #{ttft["shaped"]["p50"]}ms  added #{ttft["added_p50"]}ms (#{ttft["ratio_p50"]}x)
      TTFT p99            direct #{ttft["direct"]["p99"]}ms  unshaped #{ttft["unshaped"]["p99"]}ms  shaped #{ttft["shaped"]["p99"]}ms  added #{ttft["added_p99"]}ms
      shaping only        p50 #{ttft["shaping_p50"]}ms (shaped minus unshaped, not gated)
      per-chunk added     p50 #{chunk["added_p50"]}ms  p99 #{chunk["added_p99"]}ms
      concurrent TTFT p50 direct #{conc["direct"]["p50"]}ms  unshaped #{conc["unshaped"]["p50"]}ms  shaped #{conc["shaped"]["p50"]}ms  (#{conc["ratio_p50"]}x)
    """)
  end

  defp print_stored(stored) do
    ttft = stored["ttft_ms"]
    chunk = stored["per_chunk_ms"]
    conc = stored["concurrent_ttft_ms"]

    Mix.shell().info("""
    stored lane (paired run of a Responses continuation naming #{stored["references"]} stored ids — gated proxied vs direct)

      recorded #{stored["recorded"]} replies over #{stored["proxied_requests"]} proxied requests

      TTFT p50            direct #{ttft["direct"]["p50"]}ms  proxied #{ttft["proxied"]["p50"]}ms  added #{ttft["added_p50"]}ms (#{ttft["ratio_p50"]}x)
      TTFT p99            direct #{ttft["direct"]["p99"]}ms  proxied #{ttft["proxied"]["p99"]}ms  added #{ttft["added_p99"]}ms
      per-chunk added     p50 #{chunk["added_p50"]}ms  p99 #{chunk["added_p99"]}ms
      concurrent TTFT p50 direct #{conc["direct"]["p50"]}ms  proxied #{conc["proxied"]["p50"]}ms  (#{conc["ratio_p50"]}x)
    """)
  end

  defp print_sustained(nil), do: :ok

  defp print_sustained(sustained) do
    slip = sustained["schedule_slip_ms"]

    Mix.shell().info("""
    sustained lane (open loop, absolute gates — not paired)

      offered             #{sustained["offered_rps"]} rps for #{div(sustained["duration_ms"], 1000)}s (#{sustained["requests"]} requests)
      success             #{sustained["succeeded"]}/#{sustained["requests"]} (#{sustained["success_rate"]})  achieved #{sustained["achieved_rps"]} rps
      TTFT                p50 #{sustained["ttft_ms"]["p50"]}ms  p99 #{sustained["ttft_ms"]["p99"]}ms
      RSS                 baseline #{sustained["baseline_rss_mb"]}MB  peak #{sustained["peak_rss_mb"]}MB  growth #{sustained["rss_growth_mb"]}MB
      schedule slip       p50 #{slip["p50"]}ms  max #{slip["max"]}ms  (launcher max #{slip["max_launcher_slip_ms"]}ms)
      worst arrival       ##{slip["worst_arrival"]}, #{slip["worst_arrival_launcher_ms"]}ms until launcher woke + #{slip["worst_arrival_dispatch_ms"]}ms until request started (#{slip["late_requests"]} requests late by a full interval)
      backend             #{sustained["stub_profile"]["kind"]}#{failures_note(sustained["failures"])}
    """)
  end

  defp failures_note(failures) when map_size(failures) == 0, do: ""

  defp failures_note(failures) do
    "\n      failures            " <>
      Enum.map_join(failures, ", ", fn {reason, count} -> "#{reason} x#{count}" end)
  end
end
