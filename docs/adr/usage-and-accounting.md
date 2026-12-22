# Usage and accounting

A request can have a measured quantity, an unknown total cost and a useful
comparison price at the same time. Preserve those distinctions from
settlement through reports. The [economics guide](../route-economics.md)
explains how operators inspect the evidence.

## Authority for usage

Use provider-reported usage to price an attempt. Providers can include
cached tokens in the input count or report them separately. Record the
convention explicitly so normalization never counts the same quantity
twice. If an interrupted stream lacks a final meter, preserve the known
components and mark missing quantities unknown.

Provider usage describes the whole request. An operator may also want to
know how much of it came from a system instruction, a tool definition or a
repeated prefix. Use local token estimates to weight the division of the
provider total. A better weight can change which block receives a share
without rewriting the amount charged. This conservation property is the
reason to keep pricing and allocation independent.

Distinguish the model requested, the target selected and the identity a
provider reports serving. Absence of the last field is meaningful,
especially on older rows. See [ADR-0006](architecture-decisions.md#adr-0006)
and [ADR-0295](architecture-decisions.md#adr-0295).

## Prices with provenance

A catalog can change between request and review. Import eligible prices
with effective dates and provenance so settlement uses an identifiable
rate. Retain the basis of a quote and refuse to treat it as binding when
its inputs no longer match. The receipt describes what actually ran.

Rejecting every model with a conditional price discards usable standard
rates. Taking the first listed price instead can undercharge a special
mode. Represent conditions only when the gateway has the evidence to
evaluate them. A standard token rate, a reported cache lifetime and a
measured search count can each support a specific component.

A service fee with no reliable count can leave a priced floor alongside
an unknown total. Include the known portion in budget accounting and keep
the coverage gap visible. A sum of known amounts must carry its unpriced
count. See the amendment to [ADR-0125](architecture-decisions.md#adr-0125)
in [ADR-0277](architecture-decisions.md#adr-0277).

## Subscription and local costs

A local engine can have a real operating cost without a declared token
rate. A subscription can have a real periodic charge without a meaningful
per-request allocation. Guessing a rate erases the difference between an
operator’s convention and a measured expense.

Apply declared rates first. For the specific undeclared local and
subscription cases, record whether the operator left the amount unpriced,
assigned policy zero or requested an estimated API equivalent. If a usable
reference is missing or ambiguous the estimate remains unavailable.
Neither an unrelated missing meter nor a failed attempt becomes free
because the operator chose a policy for another class of work.

Include an estimated amount in ordinary key budget counters. An unpriced
request adds no known amount. The choice cannot furnish a missing price
for route selection, a quote or a maximum-cost authorization check.

Keep the chosen basis on the settled evidence. Changing the setting
affects new settlements. A subscription comparison assumes a standard API
request and cannot establish a per-request charge on the subscription
invoice. See [ADR-0276](architecture-decisions.md#adr-0276) and
[ADR-0300](architecture-decisions.md#adr-0300).

## Savings and comparison

The default comparison asks what the request would have cost on the
model the client named. A declared model supplies a fallback or, by
explicit choice, a common baseline. A single expensive comparison model
applied to every request can make ordinary traffic look like a saving
even when routing changed nothing.

Calculate the difference once over comparable work. Mechanism-level
breakdowns explain it. Adding a cache estimate to a routing estimate can
count the same avoided tokens twice. Keep unpriced requests, policy zeros
and estimated equivalents outside the covered savings calculation and
explain their coverage separately.

A monetary comparison alone cannot establish that a task was completed,
that quality held or that an optimization caused the change. Those
claims require matched outcomes and evidence about retries and overhead.
See [ADR-0270](architecture-decisions.md#adr-0270).

## Financial history

A ledger row records what the gateway settled using the information
available then. Repricing rows in place would leave a reviewer unable to
verify the old chain or explain a changed report. Preserve originals
and use linked revisions for corrections. Bind financial read, proposal,
approval and activation to current authority within the relevant scope.

Route price approvals remain useful for a self-hosted installation.
Creating new savings-share agreements, statements or adjustments is
retired. Removing their storage and verification code would strand
existing records. Retain read, retirement and verification paths, the
calculation used for historical statements and the effect of existing
active agreements on covered requests.

An approval history can outlive the account that approved a document.
Keep the retention boundary explicit when reviewing account exports and
offboarding. See [ADR-0303](architecture-decisions.md#adr-0303) and
[account export](../configure/data-and-privacy.md#account-export).

[All architecture decisions](architecture-decisions.md)
