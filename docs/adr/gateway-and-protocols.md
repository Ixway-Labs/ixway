# Gateway and protocols

A gateway can send a valid-looking response while quietly changing a tool
call, a signature or the outcome of a stream. These decisions establish
what the client can rely on. The [request plane](../architecture.md#request-plane)
describes how the modules cooperate.

## A bounded request path

A supervised process owns the work needed to serve a request. Resolve
authentication, key limits, routing policy and eligibility from local
snapshots. A synchronous query for each decision couples provider
availability to database queues. A local ML server on that path adds the
same dependency on model capacity. Keep both out of ordinary forwarding.

Move refresh, price synchronization, analysis and durable writes to their
own lifecycles. Local reads trade immediate consistency for bounded work.
Make stale authority expire and fail closed where admission requires
positive evidence. The availability of a cheaper model cannot compensate
for missing authority.

A relay may outlive one update to its configuration. Recheck sensitive
boundaries before dispatch and preserve the outcome of each attempt.
Bounded, explicitly selected routing calls need their own consent,
deadline and fallback. A successful relay says nothing about whether
[durable observation](observation-and-storage.md#relay-and-durable-observation)
has finished.

## Wire fidelity and translation

When client and provider speak the same dialect, preserve the original
payload on the passthrough path. A parse and re-encode cycle can change
unknown fields, signed reasoning, ordering or a cacheable prefix even if
the resulting text looks identical. Change only what an explicit policy
or upstream requirement calls for.

Cross-dialect routing needs a shared representation. Retain system
instruction order, tool identity, response items and explicit generation
controls wherever the target supports them. Report losses at the boundary
where a mapping cannot preserve a feature. A single generic chat shape
cannot be the source of truth for a native multi-turn Responses exchange.

The outbound request, the bytes received and the protected copy for
observation serve different purposes. Strip forwarding headers that belong
to an intermediary. Protect credentials in stored evidence without
rewriting the provider’s copy. See
[ADR-0002](architecture-decisions.md#adr-0002) and
[ADR-0223](architecture-decisions.md#adr-0223).

## Streams and connection ownership

An HTTP body read or stream write may advance the adapter’s connection
state. The next operation, including a refusal, rescue path or keepalive,
must use the returned connection. Retaining the one from the start of the
request can make the error handler itself fail. Close a connection when a
generic HTTP/1 fallback cannot safely reuse it.

Before response commitment, the gateway can choose an appropriate HTTP
error. Once headers reach the client, it must signal failure in the
dialect’s stream. A quiet stream can emit a keepalive. A keepalive carries
no evidence that inference progressed. Preserve a single owner for upstream
pumping and let a node drain before tearing down the dependencies of its
active requests.

A clean socket close does not prove the model finished. Recognize provider
terminal events, errors and incomplete outcomes. A buffered Responses client
needs the terminal response with its native items intact. Missing completion
or overflow fails the attempt instead of returning a plausible fragment.
See [ADR-0173](architecture-decisions.md#adr-0173) and
[ADR-0224](architecture-decisions.md#adr-0224).

## Admission and refusals

Requests per minute, usage windows and monetary budgets answer different
questions. Approximate key budgets use preflight estimates and asynchronous
spend counters. Concurrent requests can pass before their costs settle.
Where a policy requires monetary authorization, preserve that check on
each candidate and fallback.

A spent budget known at admission is a quota refusal. Model routes return
429, indicate when the window resets and ask SDKs to suppress automatic
retries. Waiting briefly cannot replenish the budget. Matching a transient
rate limit by status alone would produce needless retries. Mixed checks
after waiting for capacity or before subscription dispatch can also fail
because authority changed. Those checks retain 403 when the cause cannot
be separated.

Keep the refusal dimension in observation so older rows remain legible
after a status change. The [API guide](../api.md) owns the wire fields.
[ADR-0302](architecture-decisions.md#adr-0302) changes the budget part of
the earlier rate-limit decision.

## Discovery and protocol boundaries

A model catalog describes possible capabilities. Discovery must also
account for the authenticated caller, compatible ingress, current endpoint
and a usable credential path. Listing everything in the catalog would
advertise routes the caller could never use. Dispatch repeats eligibility
checks because the environment may have changed since discovery.

Keep provider identity separate from transport and dialect. An
OpenAI-compatible endpoint can represent a different provider and
different authorization requirements. Native Gemini ingress supports
API keys. Native Responses preserves provider-managed conversational
state. Embeddings relay vectors and usage outside conversation threading
and labeling.

A client library can therefore stay thin. A machine-facing route returns
a structured failure in its protocol even if the failure happened before
the request reached the gateway. See
[ADR-0058](architecture-decisions.md#adr-0058),
[ADR-0293](architecture-decisions.md#adr-0293) and
[ADR-0294](architecture-decisions.md#adr-0294).

## Stored state behind a shared credential

Two projects behind one credential are one caller to the provider, so
either could continue a response the other created by naming its id. Ixway knows which
project created each reply it relayed, and refuses the other.

The check reads a table in memory, because the request path may not query
Postgres. The table is bounded, filled from the ledger at start and
refreshed from it, so another node's replies arrive after a delay. An id the
table does not hold is relayed. Refusing unknown ids would break
continuations created before an upgrade, outside Ixway or past the bound,
so the record stays a safeguard and the provider's own projects remain the
real separation.

The owner is the project, not the key. Rotation and a second key in the same
project keep working, and keys issued without a project share the default
one, as they do in the ledger. The earlier request keeps an id that two
projects report. The client gets the provider's own error for an id that does
not exist, so the answer does not say that it does. This is not proof against
someone who already holds the id: response headers differ, and a native batch
is refused where an unknown id is accepted. The recorded decision keeps the
reason.

Every input item's id counts, whether or not the item carries content, because
OpenAI answers from its stored copy and ignores the content sent with the id.
A reply that says `store: false` is not recorded. Some servers store nothing and
give every caller the same item ids, which would otherwise become the property
of the first project to receive them.

The check applies when a candidate would look the ids up: a native Responses
target on a credential Ixway holds. It runs before the first candidate, so
failover cannot pass around it. A fallback that enters later is checked on its
own and passed over. Native batches bypass that path and make the same check
before each provider create.

We considered pinning a continuation to the credential that served it, and
rewriting ids so that each carries its owner. Pinning answers a different
question and turns an unavailable credential into a failed request.
Rewriting ids breaks byte-faithful relay. See
[ADR-0304](architecture-decisions.md#adr-0304).

[All architecture decisions](architecture-decisions.md)
