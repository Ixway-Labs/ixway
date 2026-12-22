# Watch live traffic

Three views follow traffic as it happens: **Requests › Live**, the unfiltered
Organization **Overview**, and an open session page.

**Who can do this:** Live opens wherever Requests does; see
[Find a request](find-a-request.md). The Organization **Overview** needs
**Read aggregate reports** across the organization or your units. A session
page opens as in [Review a session](review-a-session.md).

**What you need first:** a client sending requests. See
[Connect your tools](connect-your-tools.md).

## Requests › Live {: #live}

1. Open **Gateway › Requests** or **Personal › Requests**.
2. Choose **Live** beside the title. The address gains `?mode=live`.
3. Send a request from your client.
4. **Check:** a row appears marked **in flight**, then settles to its
   status, tokens and cost. The scope line reads `live · N seen · streaming`
   (`mine · live · …` on Personal).

Live reads no history. It holds only what arrived since you opened it, plus
requests in flight now, up to the latest 200 rows; earlier requests are under
**History**. A ⚡ marks a streamed response, and each row opens its request.
Live has no filter bar, and the Personal page shows only your keys.

<figure class="ix-shot"><img class="ix-shot-light" src="images/requests-live-in-flight-light.webp" alt="Gateway › Requests in Live mode: the History and Live switch with the seen-count badge and the Pause button beside the title, and rows marked in flight above requests that have already settled with their status, tokens and cost." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/requests-live-in-flight-dark.webp" alt="Gateway › Requests in Live mode: the History and Live switch with the seen-count badge and the Pause button beside the title, and rows marked in flight above requests that have already settled with their status, tokens and cost." width="1440" loading="lazy"></figure>

### Elided, paused and missed {: #elided}

Live never passes off a partial list as complete:

- **N elided**: traffic outran the live feed's buffer, so N events were
  skipped rather than shown late. **History** has every settled row.
- **Pause** freezes the table. Arrivals meanwhile are counted as **N missed
  while paused**, not replayed.
- **Resume** continues from now, and drops in-flight rows that finished
  during the pause.

The count badge beside **Pause** is requests seen, not events.

> #### On a cluster {: .info}
>
> In-flight rows come from the node your browser is connected to. A request
> another node is proxying appears when it settles.

## The live Overview {: #overview}

**Organization › Overview** is live while no filter is set. The title shows
a pulse, and an **N new** badge counts requests folded in since the figures
were last checked against the ledger.

Any filter, or an absolute date range, turns the page into a query. The badge
then reads `filtered · refreshed 42s ago`, and ↻ re-reads now. If the live
figures ever disagree with the ledger, a warning says by how many requests
and that they were corrected.

## A running session {: #session}

A session page shows **Running** beside its title while any of its requests
is in flight. On **Flame graph**, an **N in flight** badge counts them; a
request joins the tree once it finishes and has been analysed. **Replay**
opens a live session at its latest moment and follows it while you stay
there. As with Live, running requests are those of the node you are
connected to.

## If it's empty {: #empty}

| You see | Meaning |
|---|---|
| "New requests appear here as they arrive." | Live is open and nothing has arrived since |
| "New requests on your keys appear here as they arrive." | Personal Live; check **Your keys** if you expected traffic |
| **No requests yet** with three setup steps | No client has sent a request yet |
| **Connect your first client** on Overview | No traffic yet on this instance |

See [Why is this page empty?](why-is-this-page-empty.md) for other pages.

## Related {: #related}

- [Find a request](find-a-request.md)
- [Review a session](review-a-session.md)
- [Gateway health](gateway-health.md)
- [Deployment and clustering](deployment-and-clustering.md#per-node)
