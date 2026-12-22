# Routing and capacity

A route answers two questions in order. Which models may serve this
request? Which available resource can serve one of those models under
the current policy? The [routing contract](../architecture.md#routing-placement-and-authority)
describes the checks on each attempt.

## Eligibility before placement

Apply caller authority, project limits, model declarations, dialect
compatibility and the requested quality floor before comparing machines.
A second endpoint for an ineligible model cannot make it eligible.
A project’s model list bounds direct model and alias requests as well
as profiles built within the project. Organization profiles retain the
targets their administrator chose. That distinction applies even if a
default or mapping selected the authorized organization profile.

A default can come from the credential or an enclosing scope. An explicit
override takes precedence over an ordinary preference. Keep the source of
the choice in the decision record. This lets an operator explain why the
same client request began taking a different path after a policy change.

An observe-only project lets the operator establish a baseline before
applying transformations. It suppresses inherited routing and shaping.
An explicitly named profile still has to resolve to a real destination.
Observe-only traffic continues to need admission, authorization and
usable credentials. See [ADR-0269](architecture-decisions.md#adr-0269)
and [ADR-0271](architecture-decisions.md#adr-0271).

## Ranking and fallback

A strategy receives a list that policy has already filtered. It may
reorder the list, never introduce a destination. Running a new strategy
in shadow exposes the ranking it would have chosen without changing the
request. Enforcing it is a separate operator decision.

The requested tier normally sets a floor. An explicitly enforced strategy
can treat the tier as a hint only within that policy. If a forecast is
missing or the strategy declines, restore the floor before falling back.
Otherwise a broken classifier could quietly downgrade the client.

Reserve fallback models for explicit events. A safety refusal and a
provider availability failure have different implications for sending
content elsewhere. A paid attempt can remain chargeable when a later
one succeeds. Check disclosure and monetary authority again and respect
the point after which the stream is committed. The
[profile guide](../configure/routing-profiles.md) covers configuration.
See [ADR-0088](architecture-decisions.md#adr-0088) and
[ADR-0266](architecture-decisions.md#adr-0266).

## Judgment under uncertainty

A deferred judge keeps inference latency out of the current decision.
The cost is a cold first request. Record that absence explicitly and use
the declared fallback. A later verdict can influence subsequent eligible
work. A decision to wait for a first-request judgment needs explicit
configuration, bounded time and a path for unavailability.

Pin each judgment to its input, rubric and revision. A model description
provided by an operator, a generated capability card and a measured
outcome have different evidentiary value. Preserve their origins when
comparing strategies. Only compare percentile scores in a compatible
cohort. A score may describe suitability without proving quality on this
particular workload.

Escalation acts on an observed completed answer. Keep the latch within
its scope and avoid evicting a live commitment to make room for a new
one. When capacity is exhausted, make the missing judgment observable.
See [ADR-0092](architecture-decisions.md#adr-0092) and
[ADR-0287](architecture-decisions.md#adr-0287).

## Local capacity and custody

A URL identifies a way to reach an engine. Several URLs can lead to the
same accelerator. Track the resource and its incarnation so aliases cannot
multiply capacity and a late completion cannot release a reservation held
by a replacement engine.

Distinguish preferences that divert traffic from hard admission controls.
A model’s in-flight threshold can favor another candidate even though
other models on the same backend remain available. If every candidate
is busy, a preference can still allow an attempt. A resource grant or
monetary constraint cannot be waived that way.

A timeout establishes that the gateway stopped waiting. The engine may
still be computing. Preserve custody until a matching completion or
reconciliation establishes that the work ended. Hardware reports and
health probes inform placement without granting authority to send project
data. The [device contract](../architecture.md#inference-device-control-boundary)
defines the boundary for future consumers. See
[ADR-0290](architecture-decisions.md#adr-0290).

## Pools and deferred work

Accounts in a subscription pool may share an allowance. Count independent
owners and treat stale or missing quota signals as uncertain. Ranking
several routes to one account as additional allowance would make a pool
appear to have capacity it cannot deliver. A cooldown expresses preference,
while a required account check must complete.

For deferred work, a favorable tariff window describes when execution may
be economical. It cannot reserve a future machine by itself. Record who
owns the work, recheck authorization at dispatch and keep collection
bounded. A client polling for results must prove its current project access.

Distinguish waiting locally from submitting a batch to the provider.
Once another system has accepted the work, losing a response does not
return ownership to the gateway. Preserve evidence of the transfer
before considering another dispatch. See [routing and batches](../routing-and-batches.md)
and [ADR-0265](architecture-decisions.md#adr-0265).

[All architecture decisions](architecture-decisions.md)
