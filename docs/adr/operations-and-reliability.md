# Operations and reliability

A release needs evidence about failure and recovery as well as a working
request. These decisions explain which guarantees can be exercised
locally and which require a deployment. The [testing guide](../testing.md)
owns the commands.

## Restart and coordination

A single installation can use several BEAM nodes. Coalesce updates to
request-facing snapshots so adding a peer does not add one message to
every request. A node that misses an update must be able to refresh its
view. Expired authority cannot be extended by a network partition.

Discovery connects peers. Durable job identity, claims and retry state
live in Postgres. Treat a notification as a prompt to look for work. A
missed notification, duplicate delivery or worker crash must not create
a second logical settlement. A singleton needs an explicit rule for what
happens when nodes disagree about ownership.

Order shutdown around the work that still needs the endpoint, upstream
connection and observation services. Stop admitting new requests, drain
existing work and preserve a bounded deadline. An abrupt process loss
may leave less evidence than a graceful stop. See
[ADR-0142](architecture-decisions.md#adr-0142) and
[ADR-0176](architecture-decisions.md#adr-0176).

## Upgrades and recovery

Version changes can affect on-disk formats, native libraries and what
older readers can decode. Pin image inputs and build native dependencies
for the runtime environment. A build passing on a developer machine
does not qualify the packaged image. Smoke-test what will actually run.

PostgreSQL 19 is the bundled major. An externally operated PostgreSQL 18
database and a retained 18 volume for rollback have different lifecycles.
Restoring into a fresh volume preserves a known return point. An old
volume does not include writes made after cutover. Preserve the matching
keyring and identify that gap before treating rollback as recovery.

For rolling changes, ensure all readers understand a representation
before enabling writers. Exercise upgrades against populated data, where
references and old defaults matter. The
[deployment guide](../deployment.md#upgrading-the-bundled-postgres) owns
the sequence. See [ADR-0292](architecture-decisions.md#adr-0292).

## Metrics and audit

A counter can answer how often a command was attempted. An investigation
may need to establish who was authorized, which change committed and what
the caller could see. Keep the durable security journal separate from
aggregate platform usage. Routing all analytics through an audit log
would couple their identity exposure, retention and availability.

An authorization receipt establishes a transaction boundary. It cannot
certify every later effect of a browser action. Record outcomes where
the owning operation can establish them. Keep telemetry delivery
independent of the decision to admit traffic.

Fixtures exercise known edge cases. An audit of authorized observations
can reveal combinations missing from fixtures. Report the covered period
and gaps without copying the underlying content. A successful sample
cannot prove the absence of failures elsewhere. See
[ADR-0267](architecture-decisions.md#adr-0267) and [metrics](../metrics.md).

## Performance evidence

A slow upstream can hide expensive gateway work inside an apparently
small percentage. A very fast stub can exaggerate ratios. Compare paired
direct and gateway runs under controlled conditions and use separate
absolute ceilings for sustained traffic. Each answers a different
question about regressions.

Schedule arrivals independently of completions. Otherwise a struggling
system receives fewer requests, masking precisely the queueing a load
test should expose. Check that the generator met its schedule before
drawing conclusions. A deliberately slowed control should demonstrate
that the chosen threshold can detect a real regression.

Measure the stage that owns the delay. Distinguish time waiting for a
provider, gateway scheduling, durable writer work and background
derivation. A faster handler is a poor trade if it merely transfers an
unbounded queue to another stage. See [ADR-0014](architecture-decisions.md#adr-0014)
and [performance](../performance.md).

## Reproducible qualification

A demonstration should be reproducible without access to a real
installation. Isolate synthetic data, credentials and organization
identity. Keep a wire rehearsal separate from a fresh restore so the
second exercise cannot inherit state that made the first one succeed.

A performance claim needs enough information to repeat the comparison,
including workload, revision, environment, measurement method and
exclusions. Publish safe evidence for the claim. A reference to an
inaccessible harness or an old deployment is insufficient. A model judged
on a small task suite may perform differently on a different workload.

Keep diagnostic reruns distinguishable from qualification. Investigate
a failure with bounded probes and retain its original result. A fixture,
a live provider test and a recovery drill each support a different claim.
See [ADR-0022](architecture-decisions.md#adr-0022) and
[workload qualification](../workload-qualification.md).

[All architecture decisions](architecture-decisions.md)
