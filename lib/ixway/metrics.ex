defmodule Ixway.Metrics do
  @moduledoc """
  The metrics registry behind `/metrics` and the OTLP export — node-local
  ETS-resident counters, gauges, and histograms, fed by telemetry and by the
  ledger writer, read by exposition.

  ## Gateway overhead on actual traffic

  - `ixway_gateway_added_ttft_seconds` — what the gateway added before the
    upstream request went out, labelled passthrough vs translation.
  - `ixway_gateway_relay_seconds_per_chunk` and its exact
    `relay_seconds_total`/`relay_chunks_total` pair — ADR-0014's metric 2,
    on the operator's own traffic rather than only on our bench.

  These measure server-side intervals on actual traffic. The paired benchmark
  instead subtracts client-observed direct/proxied percentiles; its reported
  differences are not identical to these measurements.

  ## Feeds and persistence

  1. **Gateway feed** — `Ixway.Metrics.Gateway` attaches to the telemetry
     events the request path *already* fires, notably the single
     `[:ixway, :gateway, :request, :settled]` emission. Nothing new is
     emitted on the hot path; the handler runs in the request process after
     the last byte is relayed and does a bounded number of atomic
     increments. These counters are live even when Postgres is not.
  2. **Ledger feed** — `Ixway.Metrics.Ledger` is called from the observation
     writer's batch side effects with rows that are settled *and priced*.
     Tokens and spend cannot come from the first feed: usage is extracted
     from response bytes off-path and pricing happens later still.

  Each metric's `# HELP` names its feed. The consequence worth knowing: a
  spend counter can lag its request counter by the length of the ingest
  queue, and will diverge permanently if the ingest pipeline drops
  (`ixway_observe_envelope_dropped_total` is the metric that says so).

  Intel, execution and analytical-query telemetry have separate handlers. Their
  counters do not establish gateway ledger coverage or completed derivation.

  ## Node-local counters, deliberately

  Every counter here counts what *this node* did. Summing across instances in
  PromQL is therefore correct, and no cross-node coordination exists to go
  wrong. Budget counters and saturation signals have separate peer propagation
  contracts; they must not be inferred from this registry. Restarts reset these
  counters to zero, which is ordinary
  Prometheus counter semantics.

  ## Cardinality

  Series are created on first use and capped (`:max_series`, default 5,000).
  Past the cap new label sets are dropped and counted in
  `ixway_metrics_dropped_series_total` — a scrape that quietly stops
  describing the system is worse than one that says it ran out of room.
  Model and backend labels are bounded by the registry; nothing here is
  labelled by session, key, or request id.

  """

  use GenServer

  alias Ixway.Metrics.Execution, as: ExecutionFeed
  alias Ixway.Metrics.Gateway
  alias Ixway.Metrics.Intel, as: IntelFeed
  alias Ixway.Metrics.Query, as: QueryFeed
  alias Ixway.Metrics.Work, as: WorkFeed
  alias Ixway.Operator.{Secrets, Settings}

  @table :ixway_metrics
  @default_max_series 5_000

  # Latency buckets, in seconds. Three scales, because the three things
  # measured here live three orders of magnitude apart and one bucket set
  # would leave two of them in a single bucket: gateway-added latency is
  # sub-millisecond, per-chunk relay is single-digit microseconds, and
  # upstream time is seconds.
  @added_buckets [
    0.000_05,
    0.000_1,
    0.000_25,
    0.000_5,
    0.001,
    0.0025,
    0.005,
    0.01,
    0.025,
    0.05,
    0.1,
    0.25,
    0.5,
    1.0
  ]

  @chunk_buckets [
    0.000_002,
    0.000_005,
    0.000_01,
    0.000_025,
    0.000_05,
    0.000_1,
    0.000_25,
    0.000_5,
    0.001,
    0.005,
    0.05
  ]

  @upstream_buckets [0.05, 0.1, 0.25, 0.5, 1.0, 2.0, 5.0, 10.0, 30.0, 60.0, 300.0]

  @work_buckets [
    0.0001,
    0.0005,
    0.001,
    0.005,
    0.01,
    0.025,
    0.05,
    0.1,
    0.25,
    0.5,
    1.0,
    2.5,
    5.0,
    10.0,
    30.0,
    60.0,
    300.0
  ]

  @definitions %{
    "ixway_sql_queries_total" => %{
      type: :counter,
      labels: [:pool, :outcome],
      help: "Node-local Ecto queries by primary/query pool and result; no SQL or parameters."
    },
    "ixway_sql_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @work_buckets,
      labels: [:pool, :stage],
      help:
        "Ecto queue/query/total intervals; total contains the other stages and is not additive."
    },
    "ixway_sql_seconds_missing_total" => %{
      type: :counter,
      labels: [:pool, :stage],
      help: "Missing or invalid SQL timings, excluded from latency histograms."
    },
    "ixway_jobs_finished_total" => %{
      type: :counter,
      labels: [:queue, :worker, :outcome],
      help:
        "Node-local Oban execution attempts by bounded worker class; snooze is not completion."
    },
    "ixway_job_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @work_buckets,
      labels: [:queue, :worker, :stage],
      help:
        "Oban attempt execution/queue wait intervals; no arguments, identifiers or error text."
    },
    "ixway_job_seconds_missing_total" => %{
      type: :counter,
      labels: [:queue, :worker, :stage],
      help: "Missing or invalid background-work timings, excluded from latency histograms."
    },
    "ixway_derive_stage_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @work_buckets,
      labels: [:stage],
      help: "Derive stage wall time. Waiting for a predecessor can include its nested stages."
    },
    "ixway_derive_input_batch_total" => %{
      type: :counter,
      labels: [:unit],
      help: "Derive logical inputs and SQL queries served by the local batch reader."
    },
    "ixway_derive_enqueued_total" => %{
      type: :counter,
      labels: [:mode, :unit],
      help:
        "Turns and Oban jobs enqueued by the settlement Writer, before any individual retries."
    },
    "ixway_derive_claims_contended_total" => %{
      type: :counter,
      labels: [],
      help: "Derivation attempts that yielded because another worker held the request claim."
    },
    "ixway_system_one_api_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @upstream_buckets,
      help:
        "Explicit public typed inference duration: total includes body read, validation, admission and provider; provider is a subset, not additive.",
      labels: [:stage]
    },
    "ixway_gateway_routing_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @added_buckets,
      help:
        "Full router resolution duration, including incumbent and optional observer (gateway feed).",
      labels: []
    },
    "ixway_system_one_judgments_total" => %{
      type: :counter,
      help: "Completed System One evaluation claims, including exclusions (worker feed).",
      labels: [:purpose, :verdict, :source]
    },
    "ixway_system_one_stage_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @upstream_buckets,
      help:
        "Deferred judgment stage duration; source-to-judgment includes the source response and must not be added to client latency.",
      labels: [:stage, :purpose]
    },
    "ixway_system_one_decisions_total" => %{
      type: :counter,
      help:
        "Settled campaign routing decisions by assigned arm and application result (gateway feed).",
      labels: [:arm, :outcome]
    },
    # -- gateway feed ------------------------------------------------------
    "ixway_gateway_requests_total" => %{
      type: :counter,
      help:
        "Settled gateway requests, by ingress dialect, egress path, backend and outcome " <>
          "(gateway feed: counted in the request process as each request settles).",
      labels: [:ingress_dialect, :egress_path, :backend, :status]
    },
    "ixway_gateway_upstream_responses_total" => %{
      type: :counter,
      help: "Upstream HTTP status classes returned to clients, by backend (gateway feed).",
      labels: [:backend, :code]
    },
    "ixway_gateway_streams_total" => %{
      type: :counter,
      help: "Settled streaming requests, by egress path (gateway feed).",
      labels: [:egress_path]
    },
    "ixway_gateway_added_ttft_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @added_buckets,
      help:
        "Gateway-added time to first token: from the request arriving to the upstream " <>
          "request being dispatched. ADR-0014 metric 1 on live traffic. Includes reading " <>
          "the client's request body; distinct from the paired client-side bench difference — see docs/performance.md.",
      labels: [:egress_path]
    },
    "ixway_gateway_upstream_ttft_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @upstream_buckets,
      help:
        "Time from dispatch to first response body bytes on passthrough, first client write on translated streams, " <>
          "or completion on translated unary calls.",
      labels: [:egress_path]
    },
    "ixway_gateway_performance_v1_prepared_total" => %{
      type: :counter,
      help: "Gateway responses prepared by normalized settlement, including excluded samples.",
      labels: [:egress_path]
    },
    "ixway_gateway_performance_v1_prepared_streams_total" => %{
      type: :counter,
      help:
        "Streaming gateway responses prepared by normalized settlement, including excluded samples.",
      labels: [:egress_path]
    },
    "ixway_gateway_performance_v1_upstream_first_byte_seconds_total" => %{
      type: :counter,
      unit: "seconds",
      help:
        "Eligible seconds from upstream dispatch to first response body bytes at the gateway.",
      labels: [:egress_path]
    },
    "ixway_gateway_performance_v1_upstream_first_byte_samples_total" => %{
      type: :counter,
      help: "Responses contributing a measured upstream first-byte interval.",
      labels: [:egress_path]
    },
    "ixway_gateway_performance_v1_generation_output_tokens_total" => %{
      type: :counter,
      help: "Provider-reported output tokens from streams with an eligible generation interval.",
      labels: [:egress_path]
    },
    "ixway_gateway_performance_v1_generation_seconds_total" => %{
      type: :counter,
      unit: "seconds",
      help:
        "Seconds from first observed response bytes to stream relay completion for eligible streams.",
      labels: [:egress_path]
    },
    "ixway_gateway_performance_v1_generation_samples_total" => %{
      type: :counter,
      help: "Streams contributing both output tokens and a measured generation interval.",
      labels: [:egress_path]
    },
    "ixway_gateway_relay_seconds_per_chunk" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @chunk_buckets,
      help:
        "Per streamed response, the mean time the gateway spent relaying one upstream " <>
          "chunk. ADR-0014 metric 2 on actual gateway traffic. One " <>
          "observation per response, so quantiles read as 'the p99 response's average " <>
          "chunk', not 'the p99 chunk'; includes client backpressure, which a synchronous " <>
          "socket write cannot be separated from.",
      labels: [:egress_path]
    },
    "ixway_gateway_relay_seconds_total" => %{
      type: :counter,
      unit: "seconds",
      help:
        "Total seconds spent in the chunk relay loop. Divide by " <>
          "ixway_gateway_relay_chunks_total for the exact mean per-chunk relay cost.",
      labels: [:egress_path]
    },
    "ixway_gateway_relay_chunks_total" => %{
      type: :counter,
      help: "Chunk writes made by the relay loop (gateway feed).",
      labels: [:egress_path]
    },
    "ixway_gateway_request_duration_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: @upstream_buckets,
      help: "End-to-end settled request duration, arrival to completion (gateway feed).",
      labels: [:egress_path]
    },
    "ixway_gateway_stream_keepalives_total" => %{
      type: :counter,
      help:
        "SSE comment keepalives written on streamed responses whose upstream was silent " <>
          "(ADR-0175). phase=commit is the one that committed a response before any " <>
          "content — one per stream that went that long silent; phase=silence counts " <>
          "each one after it.",
      labels: [:ingress_dialect, :egress_path, :phase]
    },
    "ixway_gateway_drain_cuts_total" => %{
      type: :counter,
      help:
        "Requests a stopping node ended at its drain deadline (ADR-0196). phase=relay " <>
          "ended a response already flowing, with an in-band overloaded_error where the " <>
          "stream could take one; phase=pending was refused before any content, as a " <>
          "retryable 503/529.",
      labels: [:egress_path, :phase]
    },
    "ixway_gateway_shed_total" => %{
      type: :counter,
      help: "Requests refused by the admission valve before their body was read.",
      labels: [:reason]
    },
    "ixway_gateway_refusals_total" => %{
      type: :counter,
      help:
        "Requests the gateway refused by policy, by reason: auth (no key, or a key not " <>
          "recognised), budget, rpm, tpm, profile (the key may not use the routing " <>
          "profile), or model (the key's project does not list the model). Budget and rate refusals are also ledger rows; auth refusals are " <>
          "counted only, never recorded.",
      labels: [:reason]
    },
    "ixway_gateway_diverted_total" => %{
      type: :counter,
      help: "Routing decisions that skipped a saturated backend (ADR-0010 diversion).",
      labels: [:backend]
    },
    "ixway_gateway_body_rewrite_fallback_total" => %{
      type: :counter,
      help: "Model rewrites that lost byte fidelity and fell back to re-encoding the body.",
      labels: []
    },
    "ixway_gateway_identity_truncated_total" => %{
      type: :counter,
      help: "Client-asserted identity values truncated at the storage bound.",
      labels: []
    },
    "ixway_gateway_inflight" => %{
      type: :gauge,
      help:
        "Requests in flight to each backend right now, read from ETS at scrape time " <>
          "(node-local view; peers are mirrored separately by FleetDepth).",
      labels: [:backend]
    },
    "ixway_egress_copy_truncated_total" => %{
      type: :counter,
      help: "Responses whose observation copy hit its byte cap. The relay is never capped.",
      labels: []
    },
    "ixway_egress_translation_loss_total" => %{
      type: :counter,
      help: "Content the translation path could not represent in the ingress dialect.",
      labels: [:dropped]
    },
    "ixway_shape_retrieve_total" => %{
      type: :counter,
      help:
        "ixway_retrieve tool calls against the retrieval channel, by outcome (gateway " <>
          "feed). The hit series is what says the channel is usable at all — it proves the " <>
          "agent could redeem what a lossy family dropped. Rising misses mean markers " <>
          "expiring, or reaching a node that cannot read them through.",
      labels: [:outcome]
    },
    "ixway_shape_lossy_rejected_total" => %{
      type: :counter,
      help:
        "Lossy folds refused for want of a redeemable marker, by family and reason " <>
          "(gateway feed). Each one forwarded the client's original bytes instead, so " <>
          "this counts savings not taken, never content lost.",
      labels: [:family, :reason]
    },
    "ixway_observe_writer_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: [0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0],
      help:
        "Time the ledger writer spends per commit batch, by stage: `batch` is the whole " <>
          "commit, `ledger` the chain-stamped inserts, `storage` the wall time of storing " <>
          "blocks and captures across connections, `blocks` and `raw_capture` that work " <>
          "summed over its connections, and every other stage one side effect. The writer " <>
          "is one process per node, so its busy fraction is that node's settlement ceiling.",
      labels: [:stage]
    },
    "ixway_observe_envelope_dropped_total" => %{
      type: :counter,
      help:
        "Settled requests the observation plane failed to record. Non-zero means the " <>
          "ledger and the gateway counters have permanently diverged.",
      labels: [:reason]
    },
    "ixway_observe_block_token_coverage" => %{
      type: :gauge,
      help:
        "Share of content-bearing blocks carrying a local token count, set by the hourly " <>
          "TokenizeWorker. A property of the database rather than of this node, so every " <>
          "instance publishes the same value — aggregate with max or avg, never sum. " <>
          "Blocks whose content was never stored are excluded from both halves, since they " <>
          "can never be counted. Falling coverage is how a dead tokenizer becomes visible: " <>
          "the tier is on by default (ADR-0071) and degrades to the character estimate " <>
          "silently, so nothing else says it stopped.",
      labels: []
    },
    "ixway_observe_tokenizer_reloads_total" => %{
      type: :counter,
      help:
        "Times the hourly pass dropped a memoized tokenizer failure to retry it. Non-zero " <>
          "means a configured tokenizer would not load at least once; sustained growth " <>
          "means it still will not.",
      labels: [:reason]
    },
    "ixway_observe_envelope_degraded_total" => %{
      type: :counter,
      help: "Envelopes that shed their bodies under ingest backpressure.",
      labels: []
    },
    "ixway_extract_ephemeral_turns_total" => %{
      type: :counter,
      help:
        "Closed turns the ephemeral retention tier offered, by outcome (labeled, memo_hit, " <>
          "dropped, missed, failed). This tier stores no turns, so label coverage is only " <>
          "knowable here — `labeled + memo_hit` over the total is the coverage ADR-0031 " <>
          "says to report rather than pretend completeness about.",
      labels: [:outcome]
    },
    "ixway_extract_ephemeral_calls_total" => %{
      type: :counter,
      help:
        "Finished tool calls the ephemeral tier labeled from memory, by outcome (labeled, " <>
          "memo_hit, missed, failed). A call already paired is not counted again.",
      labels: [:outcome]
    },
    "ixway_execution_spans_total" => %{
      type: :counter,
      help: "Application spans handled by the execution writer, by immutable-delivery outcome.",
      labels: [:event]
    },
    "ixway_execution_sampling_total" => %{
      type: :counter,
      help:
        "Application spans retained structurally, with detail, or with content under the project policy.",
      labels: [:retention, :content, :reason]
    },
    "ixway_execution_ingest_batches_total" => %{
      type: :counter,
      help: "External execution-telemetry batches admitted or refused, by bounded outcome.",
      labels: [:outcome]
    },
    "ixway_execution_exports_total" => %{
      type: :counter,
      help: "Asynchronous structural trace-export events, by outcome.",
      labels: [:outcome]
    },

    # -- ledger feed -------------------------------------------------------
    "ixway_ledger_rows_total" => %{
      type: :counter,
      help: "Rows this node wrote to the request ledger (ledger feed: settled and priced).",
      labels: []
    },
    "ixway_tokens_total" => %{
      type: :counter,
      help:
        "Provider-reported tokens, by kind (ledger feed, ADR-0006: provider usage is " <>
          "authoritative; nothing here is tokenized by us).",
      labels: [:model, :backend, :kind]
    },
    "ixway_spend_usd_total" => %{
      type: :counter,
      unit: "usd",
      help: "Computed spend in USD (ledger feed). Excludes UNPRICED requests by construction.",
      labels: [:model, :backend]
    },
    "ixway_savings_usd_total" => %{
      type: :counter,
      unit: "usd",
      help: "Counterfactual savings against the declared baseline (ledger feed, ADR-0009).",
      labels: [:model, :backend]
    },
    "ixway_unpriced_requests_total" => %{
      type: :counter,
      help:
        "Settled requests with no applicable price row. First-class, not a silent zero " <>
          "(ADR-0005) — a rising rate here means the price table has a hole.",
      labels: [:model, :backend]
    },

    # -- intel feed ----------------------------------------------
    "ixway_intel_inference_total" => %{
      type: :counter,
      help:
        "Embedding inference attempts through the named serving (intel feed: counted " <>
          "before dispatch, so an unreachable serving still counts — the iron-rule " <>
          "test's tripwire event, exported).",
      labels: []
    },
    "ixway_intel_inference_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: [0.005, 0.02, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0],
      help:
        "Completed embedding batch round-trips, local or via a cluster peer " <>
          "(intel feed). Includes Nx.Serving batching delay.",
      labels: []
    },
    "ixway_intel_fingerprints_total" => %{
      type: :counter,
      help: "Fingerprints derived on this node (intel feed). Memo hits are not derives.",
      labels: []
    },
    "ixway_intel_ladder_total" => %{
      type: :counter,
      help:
        "Classification ladder decisions by rung and tier (intel feed). The local/" <>
          "escalated ratio is what the ladder is saving.",
      labels: [:rung, :tier]
    },
    "ixway_intel_contributions_total" => %{
      type: :counter,
      help:
        "Fingerprint contribution attempts to the configured sidecar, by outcome (intel feed).",
      labels: [:outcome]
    },
    "ixway_intel_serving_events_total" => %{
      type: :counter,
      help:
        "Serving lifecycle events from the keeper (intel feed): up, and failed-with-" <>
          "retry-scheduled. Repeated failures mean weights cannot load on this node.",
      labels: [:event]
    },

    # -- query feed (ADR-0068) --------------------------------------------
    "ixway_query_runs_total" => %{
      type: :counter,
      help:
        "Runs of the query surface by entity and outcome — ok, timeout, busy, error " <>
          "(query feed: counted as each run settles on Ixway.QueryRepo).",
      labels: [:entity, :outcome]
    },
    "ixway_query_run_seconds" => %{
      type: :histogram,
      unit: "seconds",
      buckets: [0.01, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0],
      help:
        "Completed query runs — ok, timeout or error — from acquiring the per-user slot " <>
          "to the last row (query feed). A busy refusal is not observed.",
      labels: []
    },
    "ixway_query_rows_total" => %{
      type: :counter,
      help: "Rows the query surface returned, by entity (query feed).",
      labels: [:entity]
    },

    # -- registry self-observation ----------------------------------------
    "ixway_metrics_dropped_series_total" => %{
      type: :counter,
      help:
        "Label sets refused because the series cap was reached. Non-zero means this " <>
          "scrape no longer describes the whole system.",
      labels: []
    },
    "ixway_metrics_otlp_exports_total" => %{
      type: :counter,
      help:
        "OTLP export attempts by outcome. Exposed on /metrics so a broken push is visible on the pull.",
      labels: [:outcome]
    },
    "ixway_build_info" => %{
      type: :gauge,
      help: "Always 1; the labels carry the build.",
      labels: [:version, :otp, :elixir]
    }
  }

  # USD and seconds are carried as integers in `:counters` and scaled at
  # render. A float counter would need a lock or a CAS loop; an integer
  # micro-unit needs neither and costs one atomic add.
  @micro 1_000_000

  @doc "The metric definitions, keyed by name — the exposition's schema."
  @spec definitions() :: %{String.t() => map()}
  def definitions, do: @definitions

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    # Public and write-concurrent: increments happen in request processes,
    # never through this GenServer, which owns the table and nothing else.
    # Routing a per-request counter through a single mailbox is the
    # bottleneck this design exists to avoid.
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    Gateway.attach()
    ExecutionFeed.attach()
    IntelFeed.attach()
    QueryFeed.attach()
    WorkFeed.attach()

    set(
      "ixway_build_info",
      [version: version(), otp: System.otp_release(), elixir: System.version()],
      1
    )

    {:ok, %{max_series: Keyword.get(opts, :max_series, config(:max_series, @default_max_series))}}
  end

  @doc "Adds `by` to a counter series."
  @spec inc(String.t(), keyword(), integer()) :: :ok
  def inc(name, labels \\ [], by \\ 1) do
    case instrument(name, labels) do
      nil -> :ok
      ref -> :counters.add(ref, 1, by)
    end
  end

  @doc """
  Adds a fractional amount to a counter carried in millionths.

  Used for seconds and USD, both of which are integers underneath — see the
  `@micro` note above for why a float counter is not on offer.
  """
  @spec add_micro(String.t(), keyword(), number()) :: :ok
  def add_micro(name, labels, amount) do
    inc(name, labels, round(amount * @micro))
  end

  @doc "Sets a gauge series."
  @spec set(String.t(), keyword(), number()) :: :ok
  def set(name, labels, value) do
    case instrument(name, labels) do
      nil -> :ok
      ref -> :counters.put(ref, 1, round(value * @micro))
    end
  end

  @doc """
  Records one observation on a histogram series. `value` is in the metric's
  own unit (seconds for every histogram defined here).
  """
  @spec observe(String.t(), keyword(), number()) :: :ok
  def observe(name, labels, value) do
    case instrument(name, labels) do
      nil ->
        :ok

      ref ->
        buckets = @definitions |> Map.fetch!(name) |> Map.fetch!(:buckets)
        count = length(buckets)

        :counters.add(ref, bucket_index(buckets, value), 1)
        :counters.add(ref, count + 2, 1)
        :counters.add(ref, count + 3, round(value * @micro))
    end
  end

  @doc """
  Every series currently held, as render-ready maps.

  Sorted by name then labels, so exposition output is deterministic and can
  be golden-tested.
  """
  @spec snapshot() :: [map()]
  def snapshot do
    @table
    |> :ets.tab2list()
    |> Enum.map(fn {{name, labels}, ref} -> read(name, labels, ref) end)
    |> Enum.sort_by(&{&1.name, &1.labels})
  rescue
    ArgumentError -> []
  end

  @doc "Drops every series. Test support; never called at runtime."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)

    set(
      "ixway_build_info",
      [version: version(), otp: System.otp_release(), elixir: System.version()],
      1
    )
  end

  ## Internals

  defp read(name, labels, ref) do
    definition = Map.fetch!(@definitions, name)

    base = %{
      name: name,
      labels: labels,
      type: definition.type,
      help: definition.help,
      unit: definition[:unit]
    }

    case definition.type do
      :histogram ->
        buckets = definition.buckets
        count = length(buckets)
        counts = for i <- 1..count, do: :counters.get(ref, i)

        Map.merge(base, %{
          buckets: Enum.zip(buckets, cumulative(counts)),
          count: :counters.get(ref, count + 2),
          sum: :counters.get(ref, count + 3) / @micro
        })

      :gauge ->
        Map.put(base, :value, :counters.get(ref, 1) / @micro)

      :counter ->
        value = :counters.get(ref, 1)

        Map.put(
          base,
          :value,
          if(definition[:unit] in ["seconds", "usd"], do: value / @micro, else: value)
        )
    end
  end

  defp cumulative(counts), do: Enum.scan(counts, &(&1 + &2))

  # Slot layout, once, here: 1..n are the declared buckets, n+1 is the
  # `+Inf` overflow, n+2 the observation count, n+3 the sum. Overflow gets
  # its own slot rather than being inferred, because a histogram that
  # silently loses the observations past its last bound loses exactly the
  # outliers it was added to catch. `_count` is the authority on the `+Inf`
  # line at render.
  defp bucket_index(buckets, value) do
    case Enum.find_index(buckets, &(value <= &1)) do
      nil -> length(buckets) + 1
      index -> index + 1
    end
  end

  defp instrument(name, labels) do
    labels = Enum.sort(labels)
    key = {name, labels}

    case :ets.lookup(@table, key) do
      [{^key, ref}] -> ref
      [] -> create(key, name, labels)
    end
  rescue
    # The table does not exist: the registry is not started (a unit test that
    # boots no application, a release still coming up). Metrics are not worth
    # crashing a request over.
    ArgumentError -> nil
  end

  # The cap does not apply to the metric that reports the cap. It has no
  # labels, so it is exactly one series, and letting the cap suppress it is
  # how a registry stops describing the system *and* stops saying that it
  # stopped.
  @uncapped "ixway_metrics_dropped_series_total"

  defp create(key, name, _labels) do
    if name != @uncapped and :ets.info(@table, :size) >= max_series() do
      count_drop(name)
      nil
    else
      ref = @definitions |> Map.fetch!(name) |> slots() |> :counters.new([:write_concurrency])

      case :ets.insert_new(@table, {key, ref}) do
        true -> ref
        # Lost a race with another process creating the same series; theirs
        # wins, and both increments land on it.
        false -> :ets.lookup_element(@table, key, 2)
      end
    end
  end

  defp count_drop(@uncapped), do: :ok
  defp count_drop(_name), do: inc(@uncapped)

  # buckets + `+Inf` + count + sum
  defp slots(%{type: :histogram, buckets: buckets}), do: length(buckets) + 3
  defp slots(_definition), do: 1

  defp max_series, do: config(:max_series, @default_max_series)

  defp version do
    case :application.get_key(:ixway, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      :undefined -> "unknown"
    end
  end

  @doc false
  def config(:enabled, _default), do: Settings.value!("metrics.enabled")
  def config(:max_series, _default), do: Settings.value!("metrics.max_series")

  def config(:scrape_token, default) do
    configured = :ixway |> Application.get_env(__MODULE__, []) |> Keyword.get(:scrape_token)

    cond do
      is_binary(configured) and configured != "" ->
        configured

      secret = Settings.value!("metrics.scrape_token_secret") ->
        case Secrets.fetch(secret) do
          {:ok, value} -> value
          :error -> default
        end

      true ->
        default
    end
  end

  def config(key, default) do
    :ixway |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end
end
