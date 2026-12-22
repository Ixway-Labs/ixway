# Provider health and capacity

**Gateway › Providers** (`/fleet`) shows each provider connection's live load
and what the router believes about it. It only reads; you add and edit
providers in **Gateway › Providers & Models**.

**Who can do this:** an Owner, Platform operator or Security admin who also
holds **Identify people in reports**. See [accounts and roles](access.md#accounts-and-roles).

**What you need first:** a [provider](connect-a-provider.md) and some
traffic. See [why a page is empty](why-is-this-page-empty.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/fleet-backend-health-light.webp" alt="Gateway › Providers on the Provider health tab: the header line &#x27;live · N backends · updated&#x27;, the Backend health table with each backend&#x27;s name, its Engine · location chip, State, In flight meter and Errors." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/fleet-backend-health-dark.webp" alt="Gateway › Providers on the Provider health tab: the header line &#x27;live · N backends · updated&#x27;, the Backend health table with each backend&#x27;s name, its Engine · location chip, State, In flight meter and Errors." width="1440" loading="lazy"></figure>

## Check live health {: #health}

1. In the sidebar, choose **Gateway › Providers**. The **Provider health** tab
   opens.
2. Read **Backend health**. Each row has a **State**, an **In flight** meter
   against the declared limit, and an **Errors** sparkline for the last 60
   seconds.
3. Select a backend name to jump to its card under **Backend detail**.
4. **Check:** the header line reads "live · N backends · updated" with the
   current time.

**State** shows the backend's lifecycle, and each of the others that applies:

| State | Meaning |
|---|---|
| `ready` | Accepts new work |
| `draining` or `disabled` | Not ready; takes no new work |
| **diverting** | [Latched](#latch) |
| **unavailable** | In-flight counts could not be read, which is not idle |
| **Last request failed** | The latest request ended in an error, with its time |

Load is the **In flight** meter, not a state: it reads used of the declared
limit, warns at 80.0% and reads over at 100.0%.

The declared limit is advisory. In flight counts this node and fresh peers;
the error sparkline counts this node only.

## Read a backend card {: #backend-card}

Each card names the engine, provider, dialect, lifecycle and location, then:

- **Last request** or **Last error:** when the backend last answered and
  how. There is no test button, because a test would spend provider budget.
- **Oldest in flight** and **Estimated wait, now**. In flight against the
  declared limit is the meter in the table above. A dash
  means not enough samples.
- **Request occupancy:** upstream request-seconds per second. It can pass
  100% and is not GPU utilization.
- **Cost basis:** see [cost panels](#cost).
- **Shared resource**, **Equivalent replicas** and **Models**.

### The latch {: #latch}

At its declared concurrency limit a backend **latches**: new requests prefer
another candidate until depth falls and a short dwell expires. The card shows
**diverting**. In [Routing](explain-a-routing-decision.md#decisions) the
attempt reads **Diverted** and the candidate **Latched**.

### The learned latency gate {: #latency-gate}

A learned wait model replaces the analytic estimate for a backend only after
beating it on held-out samples. **Learned latency gate** lists each evaluation
as **active** or **rejected**, with both error rates and the **Holdout**
size.

## Capabilities and aliases {: #capabilities-and-aliases}

**Capabilities in effect** lists what routing assumes each model supports on
each backend, and the **Source** of that belief. A model with no row is not
restricted: unknown never means unsupported. Declare capabilities in
**Gateway › Providers & Models**, or run **Probe local capabilities** from
**Settings › Instance › Operations**.

**Aliases** lists each alias with its ordered **Targets**, **Effort**,
**Residency** and **Latency SLO**. Select an alias to see its requests.

## Cost panels and their limits {: #cost}

These panels estimate. None is an invoice, and none reads a power meter.

| Panel | What it shows | Read it as |
|---|---|---|
| **Diversion cost** | Requests diverted off a local backend, their spend per month, and the cost of one more node | An upper bound. Diverted spend is what the fallback charged; serving locally is not free. **cannot tell** means no hardware cost is declared |
| **Displacement** | Wait added by contention over the last 7 days | Signed: an uncontended backend nets near zero. A dash means not measured, not zero |
| **Observed resource windows** | Declared power and capital cost, allocated once across upstream intervals | An estimate. GPU utilization and measured energy stay unknown |

A backend card's **Cost basis** reads "Hardware cost: UNPRICED" until
exclusive use of the hardware is proven. Without it, a local request is
priced from declared token rates. With no rate, the local pricing policy
decides: $0.00 by policy (the default), unpriced, or an estimated API
equivalent. The card's **About the cost basis** note names the policy in
force. See
[requests without a declared price](pricing.md#undeclared-prices).

The cost panels need declared hardware facts: idle and peak power, electricity
rate, capital cost and amortization period. See
[interpret cost and utilization](local-inference-fleet.md#interpret-cost-and-utilization).

## If it's empty {: #if-empty}

- **No backends declared:** add a provider under **Gateway › Providers &
  Models**.
- **Nothing diverted in this window:** no local backend hit its limit.
- **Nothing measurable yet** under Displacement: no request has reached an
  empty queue, so there is no baseline.
- **Allocation unavailable** under resource windows: intervals are incomplete,
  or the resource's power and capital facts are missing or inconsistent.

## Related {: #related}

- [Check gateway health](gateway-health.md)
- [Explain a routing decision](explain-a-routing-decision.md)
- [Local inference fleets](local-inference-fleet.md)
- [Local inference: engines, calibration and model classes](local-inference.md)
- [Health, cooldown and lifecycle](providers-and-models.md#health-and-lifecycle)
