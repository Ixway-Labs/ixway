# Deployment and clustering

ixway runs as one application against one Postgres database, either on a single host or as several nodes. Start with one host; add nodes only when you have qualified what a cluster changes.

{: diagram="deployment" alt="One host runs ixway and Postgres; a cluster runs several ixway nodes sharing one Postgres"}

## A single host {: #single-host}

On one host, a single ixway process runs everything: the gateway, the
observation pipeline, the ledger writer and the background jobs. It stores
everything in one Postgres database. A reverse proxy in front terminates
HTTPS.

This is the default, and it suits one organization with several people and
projects. One host is one failure domain: if it stops, the gateway stops. See [a small team on one always-on host](team-self-hosting.md).

## A cluster {: #cluster}

A cluster runs the same release as several nodes behind a load balancer.
Every node serves traffic and runs background jobs. The nodes share one
Postgres database and find each other through libcluster.

Each node needs a unique, routable node name and the same secret cookie.
Cookie-signing and encryption keys must match on every node. See
[clustering](deployment.md#clustering).

## What is shared, and how {: #shared}

| Through | What |
|---|---|
| Postgres | The ledger, stored content, settings, topology, accounts and keys. Durable background jobs (Oban): any node can claim one, and retries survive restarts |
| Node connections (libcluster) | Change notices, so a saved setting reaches every node. Coalesced rate, spend and load counts, shared in short intervals |
| Nothing: node-local | Session pins, advisory routing caches, each node's in-memory snapshots, and observations not yet written |

Each node writes its own ledger chain, named for the node and its boot.
Never run two live nodes under the same node name.

## Session pins are node-local {: #session-pins}

A session pin lives in memory on the node that served the session's first
request. If the load balancer sends a later request to another node, that
node has no pin, so it chooses afresh and pins its own choice. The session
can then move to a different model.

Keep a session on one node with load-balancer affinity, and test it before
you rely on it.

## Limits that count per node {: #per-node}

Several limits are enforced on each node and reconciled across the cluster
afterwards:

- **Rate limits and budgets.** Each node counts locally and shares counts in
  short intervals, so a cluster can overshoot a limit. See
  [key limits](access.md#key-limits).
- **Provider saturation.** A peer's load is an advisory signal, not a hard
  ceiling. For a hard shared limit, declare a Dispatch policy. See
  [queues and dispatch](routing-and-batches.md).
- **Background job concurrency.** Job concurrency settings apply to each node.
  See [background jobs](instance.md#background-jobs).

## Related {: #related}

- [How ixway works](how-ixway-works.md)
- [What ixway does not promise](what-ixway-does-not-promise.md)
- [Deploying ixway](deployment.md)
- [A small team on one always-on host](team-self-hosting.md)
- [Operability](operability.md)
