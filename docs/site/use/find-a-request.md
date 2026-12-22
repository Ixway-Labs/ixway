# Find a request

Every request ixway settles leaves a ledger row: where it went, its usage,
its cost or that the cost is unknown, and how it ended. What was asked is
there too when capture stored it. The Requests pages find a request, and its
own page shows everything recorded about it.

**Who can do this:** anyone, on **Personal › Requests**, for requests on keys
they own. **Gateway › Requests** lists every request and needs
organization-wide **Read aggregate reports**, **Identify people in reports**
and **Read operator data**. A request's own page opens for the owner of the
key that sent it, for owners and operators who read every project with
every disclosure, and for a leader whose scope covers it: any request for an
organization-wide leader, and for a unit-scoped one a request attributed to
someone in their units.

**What you need first:** traffic. See
[Why is this page empty?](why-is-this-page-empty.md).

## History and Live {: #modes}

Switch with **History** and **Live** beside the title.

- **History**, the default, is the settled ledger, newest first, 25 to 200
  rows per page. Page one takes in new matching rows as they settle.
- **Live** follows arrivals only; see [Watch live traffic](watch-live-traffic.md).

## Filter {: #filter}

1. Choose a window: a preset up to **All**, or a **Custom range** in UTC.
2. Set the first filters: **Model**, **Backend**, **Status** and
   **Outcome**, plus **Person** and **Unit** on Gateway › Requests.
3. Add others as needed, such as **Key**, **Class**, **Cost** or
   **Session id**.
4. **Check:** the scope line reads the window, the count and the order,
   such as `in the last seven days · 42 requests · newest first`.

**Outcome** tells the ways a request can end apart:

| Outcome | Meaning |
|---|---|
| **ok** | Served |
| **failed** | The backend errored or its response ended early (**Backend error**), or ixway could not serve it (**Gateway error**) |
| **refused** | ixway turned it away because the key hit its rate limit or budget. Nothing was sent to a backend |
| **cancelled** | The client disconnected first |

Under **Cost**, choose **unpriced** to list requests with no price; unpriced
means unknown, never $0. Rows show requested → served model @ backend, then
status, timings, tokens, cost and session.

<figure class="ix-shot"><img class="ix-shot-light" src="images/requests-history-refused-interrupted-light.webp" alt="Gateway › Requests in History mode: the filter bar with the Outcome filter set, and the request table with Time, Model, Status, TTFT, Duration, In → out, Cost and Session, including a Refused row and a row marked cut because its stream was interrupted." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/requests-history-refused-interrupted-dark.webp" alt="Gateway › Requests in History mode: the filter bar with the Outcome filter set, and the request table with Time, Model, Status, TTFT, Duration, In → out, Cost and Session, including a Refused row and a row marked cut because its stream was interrupted." width="1440" loading="lazy"></figure>

## Read a request {: #detail}

The title is the requested model, with a status badge. The route strip shows
the requested model, the served model and the backend it ran **on**; **every
request it served** lists that backend's traffic. **Cost**, **Tokens in →
out**, **TTFT** and **Duration** follow.

**Whole session** opens the conversation once analysis has placed the
request. Until then, **Session requests** opens Gateway › Requests filtered
to the same session id, or **Personal › Requests** for a reader without
Gateway access.

| Tab | Shows |
|---|---|
| **Overview** | **Routing** (ingress dialect, egress path, streamed), **Prefix graph** (what this prompt added to the one before), **Usage**, **Prompt cache** and **Accounting** (cost, provenance, basis, baseline and saving) |
| **Response** | The **Reassembled response**, block by block, flagged when the stream ended without a stop |
| **Routing** | The **Routing decision**: how the route was chosen, **Attempts, in order**, the eligible candidates and what was **Excluded before ranking**. **Raw decision** holds the JSON |
| **Raw capture** | **Request headers**, with credential values stored as fingerprints, then **Request body** and **Response body** |

**Basis** under **Accounting** says how the cost was set. An estimate or a
$0.00 set by pricing policy is an operator's costing choice, not a provider
invoice; see [How ixway computes cost](how-ixway-computes-cost.md). For the
**Routing** tab, see [Explain a routing decision](explain-a-routing-decision.md).

### Refusals {: #refusals}

A refused request leads with the limit, for example "Refused by this
gateway: RPM limit … Nothing was sent to a backend." Below it, "The client
was told: …" quotes the message your client received. Repeated refusals of
one key for one limit are recorded as one row per minute on each node.
Limits are set per key; see [per-key limits](access.md#key-limits).

## Capture and retention {: #capture}

**Response** and **Raw capture** need stored bodies.

- **Store request and response bodies** is on by default on a new
  installation; an upgraded one keeps the policy it had. While it is off no
  key stores bodies, whatever the key's own capture setting says. New client
  keys capture unless **New key capture** says otherwise. A key or project in
  privacy mode stores none.
- **Raw body retention** deletes bodies after 30 days by default. A body over
  the **Capture limit** (4 MiB by default) keeps metadata only.
- The ledger row, routing decision and cost remain after the bodies go.

See [body capture](data-and-privacy.md#capture) and
[capture, privacy and insight](capture-and-privacy.md).

## If it's empty {: #empty}

| You see | Meaning |
|---|---|
| **Content not disclosed** | Your access shows this request's metadata only |
| **Nothing to replay** or **No raw capture for this request** with "Instance capture is off" | No request stores bodies until **Store request and response bodies** is turned on |
| **Nothing to replay** or **No raw capture for this request** | When the request ran, instance or key capture was off, privacy mode applied, or the body was over the size cap; or the body expired |
| **Response could not be replayed** | A body was stored, but not as a response this page can read. **Raw capture** shows the bytes |
| **Not analysed yet** with **Analysis pending** | The prefix graph fills in within seconds. If not, choose **Re-run analysis** and use scope "request" with this id |
| **No routing decision recorded** | Nothing was routed, for example a refused request |
| **No requests match these filters** | Nothing in the window matches. Widen the window or remove a chip. If no client has sent traffic yet, see [Connect your tools](connect-your-tools.md) |

## Related {: #related}

- [Review a session](review-a-session.md)
- [Life of a request](life-of-a-request.md)
- [Fix unpriced requests](fix-unpriced-requests.md)
- [Why is this page empty?](why-is-this-page-empty.md)
