# Check gateway health

**Gateway overview** shows whether the gateway is healthy now, where traffic
is going and what placement is doing. Orchestrators ask `/healthz` and
`/readyz` instead.

**Who can do this:** the live view needs an Owner, Platform operator or
Security admin who also holds **Identify people in reports**.
Organization-wide readers and holders of **Configure pricing** or **Configure
the gateway** see only links to the Gateway pages they may use. See
[accounts and roles](access.md#accounts-and-roles).

**What you need first:** traffic through the gateway. See
[why a page is empty](why-is-this-page-empty.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/gateway-overview-destination-selected-light.webp" alt="Gateway overview: the Added TTFT p50, Error rate and Failovers tiles, Live load with Local in flight, Cloud in flight, Waiting to dispatch and Batch backlog, the destination map with one destination selected, and Batch inference beside that destination&#x27;s details below it." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/gateway-overview-destination-selected-dark.webp" alt="Gateway overview: the Added TTFT p50, Error rate and Failovers tiles, Live load with Local in flight, Cloud in flight, Waiting to dispatch and Batch backlog, the destination map with one destination selected, and Batch inference beside that destination&#x27;s details below it." width="1440" loading="lazy"></figure>

## Open the overview {: #open}

1. In the sidebar, choose **Gateway › Gateway overview** (`/gateway`).
2. Read **Performance**: **Added TTFT p50** (with p95 beneath it), **Error rate** and
   **Failovers** over **24h** or **7d**. Added TTFT is the time ixway spends
   before the upstream call.
3. Expand **Latency and failure details** for each provider's status.
4. **Check:** **Live load** shows numbers, and the map draws your
   providers.

## Read Live load {: #health-strip}

| Item | What it counts |
|---|---|
| **Local in flight** | Requests in flight on local destinations, across this node and fresh peers |
| **Cloud in flight** | The same for cloud destinations |
| **Waiting to dispatch** | Requests queued on this node, before the upstream call |
| **Batch backlog** | Ready, scheduled, collecting and paused durable work |

A badge such as **2 unknown execution location** means some destinations
declare no location. They are left out of both totals. No count here sees a
provider's own queue, or traffic that bypasses ixway.

## Read the destination map {: #destination-map}

The map draws each provider connection as a local or cloud destination and
refreshes every second. Filter with **All**, **Local**, **Cloud** or
**Unknown**, search by name, or switch to **List**. **Pause** freezes the
snapshot; **Resume** reloads it.

Select a destination for **In flight**, **Resource waiting here**,
**Advisory parallelism** and readiness. Below them are its last 60 seconds of
settlements: **TTFT mean**, **Duration mean**, **Settled**, **Errors /
interrupted**, **Output tokens**, **Missing token usage**, **Spend** and
**UNPRICED requests**. These live in memory and reset when the node restarts.
For history, choose **Requests**.

A subscription pool draws as one stacked destination. Its detail shows
**Mean quota** as a share used, and how many accounts were measured. Missing
quota is unknown, not zero, and percentages are plan fractions, not dollars. See
[subscription pools](subscription-pooling.md).

## What $0.00 means here {: #spend}

**Spend** is a subtotal of requests that settled with a cost; **UNPRICED
requests** counts the rest. When nothing in the window was priced, Spend
reads **Nothing priced**, never $0.00.

Requests costed by the pricing policy are labelled under Spend: **incl. $X
estimated, not billed** for estimated API equivalents, and how many requests
are **at $0.00 by pricing policy** (the default for local tokens with no
rate). See [requests without a declared price](pricing.md#undeclared-prices).

## Batch work and placement {: #batch-and-placement}

**Batch inference** counts durable work by state; **Open jobs** opens it.
See [durable work](durable-work.md). **Placement decisions & shadow
proposals** samples recent routed requests; see
[explain a placement](explain-a-routing-decision.md#placement).

## Probe from an orchestrator {: #probes}

Neither endpoint needs authentication or HTTPS.

| Endpoint | 200 means | Use it for |
|---|---|---|
| `GET /healthz` | The process is running | Liveness |
| `GET /readyz` | Credentials are fresh, a backend is routable, and the node is not draining | Readiness |
| `GET /readyz?surface=application` | The node is up and not draining, even with no backend | Setup and recovery |

A failing `/readyz` answers 503 with a `reason`, such as `node_stopping` or
`no_routable_backends`. It never calls a provider or Postgres, so a 200 does
not prove either works. Never probe liveness on `/readyz`: a draining node
fails it on purpose. See
[health checks](deployment.md#health-discovery-and-harness-bootstrap) and
[graceful shutdown](deployment.md#graceful-shutdown-and-rolling-deploys).

```sh
curl -fsS http://127.0.0.1:4000/readyz
```

## Scrape metrics {: #metrics}

`/metrics` serves Prometheus and OpenMetrics counters. The container image turns
it off (`IXWAY_METRICS_ENABLED=false`); set `IXWAY_METRICS_ENABLED=true` in the
container environment to serve it. Without a scrape token
it answers only loopback and private-range peers, so set
`IXWAY_METRICS_SCRAPE_TOKEN` behind a reverse proxy. The example env file,
`deploy/ixway.env.example`, also sets it to `false`. See [metrics](metrics.md#turning-it-on).

## If it's empty {: #if-empty}

- **Only links to Gateway pages:** you lack the live view's access.
- **No destinations to show:** add a provider under **Gateway › Providers &
  Models**, or clear the filter.
- **"Recent traffic is unavailable":** this node's collector did not answer.
  In-flight counts are still current. Restart ixway on the node if it
  persists.

## Related {: #related}

- [Explain a routing decision](explain-a-routing-decision.md)
- [Provider health and capacity](provider-health-and-capacity.md)
- [Operability: fleet traffic](operability.md#fleet-traffic)
