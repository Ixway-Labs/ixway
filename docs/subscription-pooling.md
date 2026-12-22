# Subscription pools

Use one Ixway routing profile to spread requests across independent subscription
accounts. Choose round robin or the most remaining allowance among provider/model
pairs that meet the profile's quality and capability requirements. This works
with API-key inference providers through existing native or translated transports;
Codex OAuth accounts can participate through their existing managed lifecycle.

Pools are for subscriptions you are entitled to use, such as several accounts
you hold yourself. Each provider's terms decide who may use a subscription and
whether it may be used through a gateway, and many prohibit sharing an account
or credential with other people. You are responsible for checking that your
pool complies; Ixway does not verify it.

## Connect a subscription

From **Personal → Overview → Connect a provider**, choose **Subscription**. You can also open
**Gateway → Providers & Models → Subscription Management → Add subscription**.

| Subscription | Credential and connection |
| --- | --- |
| ChatGPT | Choose **ChatGPT subscription** to connect your account through the existing Codex sign-in. |
| Ollama Cloud | Use your Ollama account API key. Ixway connects directly to Ollama Cloud. [Ollama Cloud API](https://docs.ollama.com/cloud/api) |
| Z.AI GLM Coding Plan | Use your Coding Plan key with a supported tool. This connection uses the dedicated coding endpoint and requires a fresh quota reading. [Coding endpoint](https://docs.z.ai/devpack/tool/others) · [Plan usage](https://docs.z.ai/devpack/faq) |
| MiniMax M Plan | Select the **Subscription Key** in your MiniMax account. A standard API key draws on your API balance. [MiniMax M Plan](https://platform.minimax.io/subscribe/coding-plan) |
| OpenCode Go | Use an API key from a subscribed workspace. Check **Extra Usage** in the Go console if you want requests to stop when your allowance runs out. [OpenCode Go](https://opencode.ai/docs/console/go/) |

Each API-key preset starts with one suggested chat model. Review the provider's list
and select models your plan covers. If the list is unavailable, enter exact model IDs.
Ixway saves your selection and records usage against that subscription. Remaining quota
for Ollama Cloud, MiniMax and OpenCode stays unknown until an observation arrives.
Use **All fields** to configure another compatible plan or change the quota policy.

## Compare workflow usage

The **Spend → Prompt cache → Subscription API equivalent** panel reprices successful
subscription requests at the installed API catalog token rates for their resolved model.
It groups by application, workflow, workflow version, backend and model, and
shows both the total and the amount per priceable request. Filter by workflow,
version, key or time window to compare agent changes; open a request to inspect
its own illustrative figure. Send `workflow_name` and `workflow_version` through
the [request attribution contract](api.md) so separate versions do not collapse
into unlabeled traffic.

The amount is a reference API token charge for the **reported** input, output and cache
tokens, not what the subscription charged or what Ixway saved. Inclusive input
subtracts reported cache reads and writes before using the uncached input
rate; reads and each write lifetime use their own rate. The estimate excludes
separate API tool and storage fees. Managed Codex uses the OpenAI API catalog,
Z.AI Coding Plan uses the ordinary Z.AI API catalog, and a generic subscription
uses its declared provider's API catalog. The panel reports how
many requests have complete usage and model rates, plus how many reported any
cache field. Missing usage or a required catalog rate leaves the estimate
unknown. A missing cache field is not evidence of zero cache activity. The
comparison uses the installed catalog for the selected period, so past
displayed amounts can change after a catalog update. Compare versions with
similar request mix, cache coverage and outcomes before crediting a workflow
change with an improvement. Subscription `cost_usd` stays unallocated unless
the **Subscription requests** [pricing policy](configure/pricing.md#undeclared-prices) records $0.00 or an estimate.

## Set up in Settings

A coding harness connected to the [control MCP](configure/coding-harness-mcp.md#subscription-pools)
can discover pools, quota policies and owner choices, then propose these same
configuration changes for you to review and approve in Ixway.

1. Apply migrations and restart Ixway. In **Gateway › Providers & Models**, add one
   provider per independent subscription account, with its encrypted API key
   and inference endpoint. In **All fields**, new subscriptions default to **All available models**,
   including new models found by background discovery every fifteen minutes.
   Choose **Selected models** to keep an explicit list. Existing explicit
   selections are retained. An automatic connection without initial model IDs stays unavailable until
   its first successful model list; an empty list never means the provider catalogue. Multiple keys on one subscription
   share its allowance; do not represent them as separate quota owners. Use
   **Discover models** and review capabilities and quality. A model-list response
   or catalogue suggestion is not a guarantee of account entitlement.
2. Expand **Subscription allowance** on the connection. Choose **require fresh
   quota** when a feed exists, or explicitly **allow unknown quota** when it does
   not. The latter permits round robin without fabricating remaining usage. Set
   the foreground reserve and choose a quota source. Saving does not send inference.
3. Inspect **Subscription allowances** below the models table. It reports
   availability, remaining fraction, source and each reported reset. **Refresh
   provider quota** polls once; enabled pollers also run each minute. **Pause
   subscription requests** in the connection editor stops new dispatches through
   the existing topology coherence mechanism.
4. In **Gateway › Providers & Models › Subscription pools**, choose **Create
   pool**. Name its `ixway/…` routing profile, choose its subscription type and
   organization, team or person ownership, then pick accounts. New pools default
   to **All models shared by every member**, including future discoveries.
   Choose **Selected models** for a reviewed model list.
   A pool contains one provider/subscription type; different plans of that type
   may participate. The same connection may join several pools. Membership lists
   identify the reviewed connections. Only model IDs available on **every member**
   can be used by the pool. A mixed Pro/Plus pool cannot use a Pro-only model.
   Automatic pools include newly shared IDs without another pool edit; selected
   pools require approval on every member. Plan names do not establish entitlement.
   Managed Codex pools additionally require successful model discovery from the
   last fifteen minutes. Unknown or stale managed discovery cannot establish
   shared access. Existing selected pools retain their lists. New models do not
   receive an invented quality class: a pool's minimum quality, project model
   envelopes and key restrictions still apply. Set round robin or most remaining
   allowance, quota window, session affinity and Enforced or Shadow mode. Stage
   the pool, review the page's changes and Save. Existing mixed-provider routing
   profiles remain ordinary profiles; they are not silently converted into pools.
5. Open **Routing › Routing Policy** to assign the pool's profile as a default
   for a key, person, team, project or the organization. For example, place X and
   Y in Security and assign `ixway/security-codex` to that team's routing default.
   The existing default/override precedence applies. A **person-scoped pool** is
   automatically discoverable by that person's personal Ixway keys, within their
   existing key and project limits. Other users, service keys and system keys
   cannot discover or request it, even if an allowlist or routing default names
   it. Caller-supplied user/team metadata and an administrator's own inference
   key cannot impersonate the person. Personal scope does not automatically make
   the pool a routing default.
   Organization and team scope records ownership; use credential profile
   allowlists and project model envelopes to control their access. The pool's
   profile can also be selected explicitly as the request's `model`.
   Administrators can manage pool configuration. Their own inference keys must
   follow the same personal-pool ownership checks.
6. In **Subscription owners & reserves**, assign each connection to its actual
   Ixway account owner. Optionally keep a percentage of a named quota window
   remaining for that owner (`limiting` protects the limiting window). Stage and
   Save through the same review. Only authenticated **personal** keys owned by
   that account may consume the reserve; a service key's custodian, a display
   label, and caller-supplied attribution do not establish ownership.

If a connection/model is published only through personal pools, direct model
names and aliases cannot bypass their owners. If it also belongs to an explicitly
shared profile, keys authorized for that shared profile can continue using the
shared connection. This does not reveal or grant the person's private pool.
Discovery, subscription usage and dispatch use the same boundary, including
scope or sharing changes made while a request waits for capacity.

Ownership and reserve policy live once per connection and apply through every
pool, ordinary routing profile and direct model route. A 25% reserve on `weekly`
stops sharing when that window has 25% or less remaining. Unknown, stale,
reset-passed or missing protected windows refuse sharing while a reserve is set,
even if ordinary quota admission explicitly permits unknown quota. The owner's
requests still obey all normal entitlement, quota, key, quality and budget checks.
This is an admission threshold, **not a guaranteed weekly allocation**: work
already running or sent outside Ixway can cross it. A threshold does not reserve
an exact number of tokens or reconcile external consumption.

If a member loses an approved model, that model stops routing through the entire
pool, including after a capacity wait. An empty intersection makes the pool
unavailable and removes it from model discovery. Exhausted, paused or busy
members do not widen the model set. To expose special access separately, create
a pool containing only subscriptions that share that access and choose automatic access or approve the model on each. Ordinary routing profiles keep their existing model choices.

## Inspect pools on Traffic

**Gateway overview** represents each named pool as one stacked destination.
Select it for average remaining allowance, measurement coverage, member activity
and a paged account list. Local engines and unpooled providers retain their
individual destinations; the map and list remain paged. Manage pools from the
link to Settings.

The remaining average counts independent allowance identities once and includes
only fresh measured limiting-window fractions. Missing readings stay unknown;
the measured/total account count is always shown. Percentages compare plan
fractions, not absolute tokens or dollars. Multiple keys or connection aliases
for the same generic allowance must declare the same subscription `owner_id`;
the reserve's Ixway user owner is a separate identity. Conflicting alias readings
use the lowest remaining fraction, and an unknown alias keeps that account
unknown. The client subscription-usage API keeps its existing comparable
provider/product/plan cohorts; it does not expose operators' pool names or scope.
Map account counts use these independent allowance identities; the pool editor's
**Connections** column counts the configured connections, including aliases.

Traffic's pool counters describe **member activity through all routes**. A member
shared by two pools appears in both pools' views; those figures must not be added
as disjoint pool traffic. Page health totals count each physical connection and
resource once. Latency means are weighted by measured samples. The view does not
invent traffic attribution, quota reservations or provider queue telemetry.

A pinned session retains its selected account while usable. Unavailable accounts
can fail over before response delivery. Capacity limits and bounded foreground/
batch queues remain in `routing.dispatch`; configure those per account when
needed. Dynamic allocation provides the existing fleet capacity boundary.

## Provider examples and limits

| Provider | Connection and quota source |
|---|---|
| Z.AI Coding Plan | Configure its Coding Plan inference endpoint, API key and exact models; choose **Z.AI Coding Plan** quota. The poller calls `/api/monitor/usage/quota/limit` on `api.z.ai` or `open.bigmodel.cn`, preserves all token allowance windows and excludes separate MCP-call limits. A missing reset remains “Not reported.” |
| Ollama Cloud | Configure an Ollama inference connection at `https://ollama.com` with an API key and exact cloud model IDs. Existing discovery uses its model metadata. Use an authorized external quota feed or explicitly allow unknown quota for round robin; no undocumented allowance endpoint is assumed. |
| Codex | Import via the [Codex account workflow](codex-pooling.md), then select its canonical backends in a Pool profile. OAuth refresh, exact model/key scope and required fresh Codex quota remain enforced. Window names are `codex_0`, `codex_1`, etc., in returned order. |
| Other keyed inference subscriptions | Configure the provider/dialect/endpoint normally; attach a normalized quota feed or same-origin JSON quota endpoint. There is no provider-name allowlist for pooling. |
| Cursor | When this guide was written, its documented key APIs operated agents rather than exposing a general model-inference stream. A key alone is insufficient for direct pooling. A compatible, authorized inference transport and allowance source would use the generic contract; no Cursor transport or quota data is fabricated. |

These distinctions follow the [Ollama Cloud documentation](https://docs.ollama.com/cloud)
and [Z.AI's published query](https://github.com/zai-org/zai-coding-plugins/blob/main/plugins/glm-plan-usage/skills/usage-query-skill/scripts/query-usage.mjs).
Cursor's agent API documentation has since moved, so check its current API
before relying on the Cursor row.

## Quota feed

Instance-admin authentication is required. Inference keys cannot submit quota.
`GET /api/admin/subscriptions` returns sanitized policy/status and an `identity`
that binds observations to the current connection and resolved credential.

Submit `PUT /api/admin/subscriptions/<connection-id>/quota` with:

```json
{
  "identity": "<identity from the current list response>",
  "observation": {
    "observed_at": 1789406400,
    "source": "provider_account_api",
    "allowed": true,
    "windows": [
      {"name": "five_hour", "used_percent": 35, "reset_at": 1789410000},
      {"name": "weekly", "used_percent": 72, "reset_at": null}
    ]
  }
}
```

Replace illustrative timestamps with actual provider observations in Unix seconds.
The observation must be newer than the last accepted one, no more than 120 seconds
old and not in the future. Supply every applicable inference allowance window,
with unique names and used percentages in 0–100. `reset_at` may be null if the
provider does not report it; no timer invents a refill. At most 32 windows are
accepted. Old credential identities, malformed and out-of-order observations are
refused. Raw provider bodies and credentials are not stored in the quota table.

The **Normalized JSON endpoint** source expects just the `observation` object
above. Its configured path is relative to the connection's HTTPS origin and uses
that connection's authentication headers. No redirects, retries, cross-origin
credential forwarding or inference calls are made. Polling has an 8-second total
timeout and a 64-KiB response limit. A collector requiring a different credential
or origin should use the authenticated push API instead.

Advanced topology stores the connection policy as:

```json
"subscription": {
  "quota": "required",
  "adapter": "push",
  "quota_path": null,
  "foreground_reserve_percent": 20,
  "paused": false
}
```

And the profile strategy as:

```json
"strategy": {
  "module": "Ixway.Gateway.Routing.Pool",
  "opts": {"objective": "remaining_quota", "window": "limiting"}
},
"mode": "enforce",
"pin": false
```

## What the routing numbers mean

`limiting` ranks the smallest remaining percentage across the account's windows.
A named window changes ranking, but **every window still constrains admission**.
Percentages compare fractions of each plan, not absolute tokens or dollars. A
large plan with 20% left may contain more work than a small plan with 80% left.
Unknown or stale quota, or an absent selected window, ranks behind known quota.
Equal scores rotate; round robin distributes eligible targets evenly per gateway,
with independent offsets across nodes. It is not a global request sequence.

Required-quota connections decline stale observations, exhausted allowance and
passed known resets. Optional-quota connections explicitly permit unknown/stale
quota; fresh exhaustion and configured reserves still apply. Batch-priority
requests decline at the foreground threshold. Already-running work can cross a
threshold: snapshots are not exact quota reservations.

Quota and credentials are checked again after waiting for capacity. Pre-delivery
401/403/429 and selected upstream 5xx/529 responses put the connection into a
60-second cooldown, broadcast to peers and persisted in the background. Retrying
after cooldown does not prove provider recovery. Observations expire after two
minutes, cache projections after 90 seconds; a 30-second sweep repairs missed
notifications. Partitions do not provide instantaneous global state.

Provider usage is preserved. By default subscription spend is nullable, unpriced
and `subscription_unallocated`; the **Subscription requests** [pricing policy](configure/pricing.md#undeclared-prices)
can record $0.00 or an estimated API equivalent instead, and neither is the
subscription's charge. API catalogue rates and zero marginal declarations
do not allocate a subscription fee. Hard per-token price ceilings exclude these
accounts; cost strategies decline missing subscription cost facts. Native provider
batch execution is unavailable on these connections. Gateway batches can target
ordinary pool profiles and recheck quota at execution; fixed-fee
allocation remains separate work.

### Plan batch work around a reported refill

A keyed subscription can participate in an Economic profile when an operator
declares `marginal_usd_per_request` in its subscription policy. Use the advanced
topology or the control MCP's provider policy. An explicit zero is valid. An
omitted cost stays unknown, even if the model has a catalog API price. Optionally
set `scarcity_usd_per_request` to the additional planning cost at full usage.
For example, with a $0.25 marginal cost and a $2 scarcity cost, a limiting
window at 50% usage gives a $1.25 planning estimate per request.

A quota feed can add `"refill_on_reset": true` to a window when the provider
confirms a full refill at its reported `reset_at`. The batch planner can then
consider a start after that reset. It keeps the usage of other windows, the
batch foreground reserve, the owner's protected allowance and provider denials
in its decision. A reset timestamp by itself supplies no refill forecast.
The scheduling record includes the observation revision used in the estimate.
Dispatch still requires the current quota and the caller's ordinary access.
Settled subscription spend stays unallocated unless the pricing policy says otherwise.

Run explicitly owned canaries before making a pool your default: verify model
access, text/tool loops, stream cancellation and errors, reset-window observations,
credential rotation, queue waiting, sustained mixed-priority traffic and peer
restart/partition. Run the [real-traffic audit](operability.md) against recorded
traffic. Automated fixtures cannot close provider entitlement or live usage gates.
See [ADR-0106](adr/architecture-decisions.md#adr-0106) and the [roadmap](roadmap.md).
