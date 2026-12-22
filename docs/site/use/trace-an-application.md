# Trace an application

Send OpenTelemetry traces from your application or agent and ixway joins
each run to the exact gateway requests it made. You see a run's waterfall,
where its time went and what its model calls cost.

**Who can do this:** the **Project catalog** and **Telemetry credentials**
are for owners and operators who read every project with every disclosure;
minting and revoking also need a recent sign-in. **My applications** lists
applications on service keys you are custodian of. A run's page opens for
either reader.

**What you need first:** an application that sends model traffic through
ixway, and an OpenTelemetry SDK or collector. See
[why is this page empty?](why-is-this-page-empty.md#analysis).

Tracing is optional. Uninstrumented traffic still shows on Requests and
Sessions with full cost and routing.

## Get a telemetry credential {: #credential}

A telemetry credential (`ixt_…`) sends traces and outcomes for one
project. It cannot send model traffic or administer the gateway.

1. Open **Organization › Observe › Agents › Applications**
   (`/applications`).
2. Choose the **Telemetry project** and select **Open project**.
3. In **Telemetry credentials**, enter a **Credential name**, such as
   `production-collector`.
4. Tick **traces**. Tick **annotations** too if the app will report
   outcomes, feedback or artifacts.
5. Select **Mint credential**.
6. Copy the token now. It is shown once; only its hash is stored. Select
   **Done**.
7. **Check:** the credential is listed with the status **active**.

[Connect a harness](connect-your-tools.md#connect-a-harness) also issues
one with the inference key. **Revoke** stops a credential at once.

## Send traces {: #send}

ixway accepts standard OTLP at `POST /v1/traces`, as protobuf or JSON.
Point an OpenTelemetry Collector at your ixway origin:

```yaml
exporters:
  otlphttp/ixway:
    endpoint: https://ixway.example.com
    headers:
      authorization: Bearer ${env:IXWAY_TELEMETRY_TOKEN}
    compression: gzip

service:
  pipelines:
    traces:
      receivers: [otlp]
      exporters: [otlphttp/ixway]
```

`IXWAY_TELEMETRY_TOKEN` holds the `ixt_…` token. Set `service.name` on the
resource, and usually `service.namespace`, `service.version` and
`deployment.environment.name`.

## Correlate model calls {: #correlate}

Correlation is what joins a span to the gateway's ledger.

1. Propagate the active W3C `traceparent` into each model request you send
   through ixway.
2. Read `x-ixway-request-id` from each gateway response.
3. Set it as the `ixway.request.id` attribute on the span for that call.

Optional headers such as `x-ixway-application`, `x-ixway-release` and
`x-ixway-workflow` label the run. The full list, framework adapters and
Claude Code tracing are in
[execution observability](execution-observability.md).

**Check:** the **Runs** tile on Applications shows a correlated share
above zero.

## Read the catalog {: #catalog}

<figure class="ix-shot"><img class="ix-shot-light" src="images/applications-catalog-light.webp" alt="Applications: the Telemetry project picker, the Runs, Spans, Retained, Outcomes and Conflicts tiles, and the catalog listing one application with its Runs, Sampling, Outcomes, Spend and Last activity." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/applications-catalog-dark.webp" alt="Applications: the Telemetry project picker, the Runs, Spans, Retained, Outcomes and Conflicts tiles, and the catalog listing one application with its Runs, Sampling, Outcomes, Spend and Last activity." width="1440" loading="lazy"></figure>

The tiles summarize the project's telemetry quality:

| Tile | Shows |
|---|---|
| **Runs** | Traces received, and the share correlated to gateway requests |
| **Spans** | Spans received, and how many are orphaned |
| **Retained** | Detail and content coverage under the project's sampling |
| **Outcomes** | Named outcomes, and the share of runs that reported one |
| **Conflicts** | Spans redelivered with different content |

The table lists each **Application** with its **Runs**, **Sampling**,
**Outcomes**, **Gateway cost** and **Last seen**. Select one to open its
runs.

**Gateway cost** adds up only correlated ledger rows. Your SDK's own token
estimates never replace them. One unpriced correlated request makes the
total **UNPRICED**, not a partial sum; see [pricing](pricing.md).

## Read an application's runs {: #runs}

The runs page filters by environment, release, workflow version,
experiment, cohort, path, node and outcome, and by window: **1h**, **24h**,
**7d** or **30d**. Its panels:

- **Release outcome comparison**, **Workflow versions**, **Experiments** and
  **Cohorts** compare runs by named outcome.
- **Observed workflow paths** groups runs by topology.
- **Efficiency findings** and **Inference-debt candidates** point to
  recurring model or agent nodes.
- The runs table lists **Run**, **Workflow**, **Release**, **Spans**,
  **Requests**, **Outcomes**, **Elapsed** and **Spend**.

Comparisons never blend different outcome rubrics. There is no universal
agent score.

## Read one run {: #run}

Select a run. The top tiles give **End to end**, **Causal path** (exclusive
work on the longest chain), **Spans** and **Gateway calls**.

1. Read the **Execution waterfall**. Nested and parallel spans share
   wall-clock space; durations are never summed.
2. Read **Time decomposition** for time by stage.
3. In **Correlated model traffic**, each row is a real gateway request with
   its model, backend, status and cost.
4. Select a row to open the request, or its session cell to open the
   session.

**Named outcomes**, **Feedback** and **Artifacts** list what the app
reported with the annotations scope.

## If it's empty {: #empty}

| You see | Why | Do this |
|---|---|---|
| `No application traces yet` | Nothing has arrived at `/v1/traces` | Check the endpoint and the `ixt_` token |
| **Runs** shows 0% correlated | Spans carry no `ixway.request.id` or trace context | [Correlate model calls](#correlate) |
| `You own no applications` on **My applications** | None of your service keys has traced runs | Use the **Project catalog**, if you have it |
| `429` or `413` from the collector | Project rate or size limits | See [execution observability](execution-observability.md) |

## Related {: #related}

- [Execution observability](execution-observability.md)
- [Find a request](find-a-request.md)
- [Get a key](get-a-key.md)
- [Why is this page empty?](why-is-this-page-empty.md)
