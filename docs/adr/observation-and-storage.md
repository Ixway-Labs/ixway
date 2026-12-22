# Observation and storage

Observation has several milestones. A client can receive a reply before
the ledger commits, and the ledger can commit before every derived view
is ready. The [storage contract](../architecture.md#observation-and-storage)
describes the evidence available at each point.

## Relay and durable observation

The gateway must keep forwarding when an analytical reader is slow. It
hands observations to an in-memory pipeline that batches writes and
schedules derivation separately. Producer watermarks can strip bodies or
drop observations under pressure. They cannot bound memory across all
mailboxes and downstream workers. Report loss and lag explicitly.

Keep costly preparation outside the serialized update to the ledger
chain. Once a writer has accepted a commit, keep its pipeline credit
until the work is accounted for. Releasing that credit at handoff would
hide the queue behind a busy writer. Notify durable derivation only when
the referenced blocks and captures are available to another process.

A request ID can connect a relay outcome to its receipt, capture and
derived work. Each is evidence of a different milestone. Recovery checks
must establish which are present before replaying work. A successful
client response alone cannot prove any of them. See
[ADR-0001](architecture-decisions.md#adr-0001) and
[ADR-0166](architecture-decisions.md#adr-0166).

## Protected identities and retention

Redact sensitive fields before computing the identity of the bytes that
settlement stores. If a later writer masks a credential again, the digest
no longer describes what a reader can verify. If redaction runs only when
capture is enabled, the same input acquires two identities depending on
the retention policy.

Keep protection independent of the decision to retain readable content.
A hash can support equality checks even when text has expired. That
ability also makes it a potentially identifying fact. It grants no
permission to disclose text or send a fingerprint elsewhere.

Storage compression can change the physical representation. Readers
must reconstruct the logical body before interpreting or validating it.
Use the common body reader across old and new records. Removing a key’s
permission to retain future bodies does not by itself erase earlier
captures. See [ADR-0076](architecture-decisions.md#adr-0076) and
[the retention guide](../configure/data-and-privacy.md#retention).

## Threads without bodies

Repeated turns often contain nearly all of the previous input. Storing a
second full sequence at each step makes a long conversation expensive
to keep and traverse. A logical sequence can refer to a base plus a suffix.
This saves space at the cost of reference tracking. Hold the reference
lock when adding dependencies and release dependent sequences before
replacing a base.

Message boundaries, ordering and block identities are sufficient to
reconstruct much of a conversation without readable text. Use the
logical sequence and thread readers for that work. Counting physical rows
would confuse chunks and suffixes with additional user input.

A session can survive a prefix break caused by compaction. Retain the
evidence for continuity without claiming to know missing text. Timing,
turn counts and a flame graph can remain available after the replay tape
has gone. See [ADR-0146](architecture-decisions.md#adr-0146) and
[ADR-0278](architecture-decisions.md#adr-0278).

## Tool evidence and lineage

A tool definition says what a client made available. An invocation says
what it tried to do. A matching result can establish an outcome. Keep all
three facts separate so a long tool list does not look like a long series
of executed calls.

Match call and result identities and preserve uncertainty where the
client omitted a link. Prefer explicit evidence for a spawned agent to
positional inference. Read supported nested program syntax without
executing it. A command in user prose, a skill definition and a detected
skill invocation also have different meanings. Telemetry may refine an
outcome when it can be correlated.

A declared MCP endpoint can remain visible by origin, transport and
authentication mode even under privacy mode. That record must exclude
credentials, paths and query values. It establishes neither a connection
nor an executed tool. Preserve declarations separately from observed
components when building an inventory. See
[ADR-0289](architecture-decisions.md#adr-0289) and
[ADR-0296](architecture-decisions.md#adr-0296).

## Storage under load

A faster dashboard does not necessarily reduce the work required to
observe a request. A mirror can improve reads while adding a second
write, more recovery state and another place to enforce retention.
Keep settlement, idempotency, chain evidence and the reference graph
under transactional authority in Postgres.

For a proposed projection or replacement, first identify the measured
work it would retire. Compare write volume, contention, backlog and
read cost on comparable traffic. Include reset, replay and crash recovery
in the evaluation. A projection must define its visibility on partial
failure and how an operator can rebuild it from authorized evidence.

Worker placement can move CPU work to another node. It cannot relax the
requirement that retries or duplicate deliveries converge on the same
logical evidence. Treat an improvement in one queue as a hypothesis until
end-to-end work decreases. See
[ADR-0268](architecture-decisions.md#adr-0268) and
[workload qualification](../workload-qualification.md).

[All architecture decisions](architecture-decisions.md)
