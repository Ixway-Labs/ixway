# Core and authority

A request carries many identities. Only some of them authorize a read, a
change or a dispatch. The [architecture inventory](../architecture.md#tenant-boundary-inventory)
identifies the checks each boundary owns.

## One organization per installation

One standalone installation serves one organization, even across several
nodes. This keeps setup, administration, recovery and reporting usable
without a provisioning service. The operator owns the installation. A
project partitions work inside it and can delegate administration within
limits set by the organization.

Duplicating enforcement in each application that embeds the gateway
would make a new query or background job a potential gap. Core therefore
owns the checks on data, work and lifecycle operations. A trusted,
compiled deployment adapter may own provisioning, organization selection
and placement. A setting supplied by a customer cannot install one.

This division supersedes part of [ADR-0148](architecture-decisions.md#adr-0148).
It says where enforcement belongs. **Full shared application admission
remains closed.** Processes in one BEAM instance and trusted peers share
a failure and trust domain. A deployment requiring independent containment
needs isolation beyond a scope check. See [ADR-0291](architecture-decisions.md#adr-0291).

## Current grants and disclosure

A finance reader may need to reconcile a project total without learning
who wrote a prompt. A team leader may follow a session to a detail page
without being entitled to read its content. One role check cannot express
both cases. Resolve three questions independently.

- **Capability** determines which action the account can perform.
- **Scope** limits the population and projects the action can reach.
- **Disclosure** limits the identities, metadata and content the result
  can reveal.

Apply these checks to aggregates, drill-downs, saved views, downloads
and asynchronous results. A link to an object carries its address only.
A project filter can narrow an authorized result. Removing it cannot
enlarge the reader’s grants. Disabled projects remain in historical totals
for readers entitled to those totals.

Role presets simplify grants. The checked domain operation has the final
say after navigation, revocation or a change in scope. A permission checked
only on mount would let a long-lived page outlast its authority. See
[ADR-0214](architecture-decisions.md#adr-0214) and
[ADR-0301](architecture-decisions.md#adr-0301).

## Identity and attribution

An inference key identifies the credential admitted for one project.
The person doing the work can be different from the key’s custodian.
Record supplied user, agent, repository and trace identifiers with their
source. They help attribute costs and correlate work, but never authorize
a request or select another person’s budget.

Resolve principals, memberships and organizational units through the
installation’s own directory. Treat sign-in evidence and directory import
as distinct operations. Otherwise a claim arriving with a login could
silently change who appears in a manager’s reports. Preview imports as
changes to the checked directory and reject them if the assumed state has
moved.

A repository inferred from traffic is a work project. A topic inferred
from content may change within that repository. Neither can replace the
access project attached to the request. This distinction also applies when
joining execution telemetry to the ledger. See
[ADR-0065](architecture-decisions.md#adr-0065) and
[ADR-0299](architecture-decisions.md#adr-0299).

## Assurance and credentials

Knowing who signed in, knowing what they may do and knowing how recently
they verified a protected action are separate facts. A person reading
settings need not repeatedly prove a factor just to browse. On a sensitive
write, evaluate current grants and the required assurance again. If
verification interrupts a change, return to review it against current
state.

Browser activity can keep a session alive within its maximum lifetime.
Background refresh cannot establish a person’s presence. A provider
deadline or revocation can end access sooner. The earlier reauthentication
window design is historical. The [access guide](../configure/access.md#sliding-and-fixed)
owns session lifetimes and verification requirements.

Keep inference, management and internal role credentials bound to their
purpose and destination. A relocated service must have credentials the
destination accepts. Falling back to a local bootstrap assertion would
disclose a credential outside its trust domain. This is why a separate
labeling gateway needs explicit configuration under
[ADR-0274](architecture-decisions.md#adr-0274).

## Plans and delegated control

A coding harness can assemble a change with enough context to describe its
effects. A bearer token held by that harness should never substitute for the
person’s review of those effects. Restrict each read and proposal to the
intersection of account permissions, token scopes and project limits.

The plan records what the person would approve, including destinations,
changes to authority and credentials to be issued. Browser approval is
required for every plan. Rebuild its operations in order against current
configuration, check the token and person again, and refuse a changed
proposal. Apply the approved operations together. A failure must leave
no half-created endpoint and key.

This costs an extra interaction and occasionally a second review. It also
keeps provider credentials and newly issued inference keys out of the
harness transcript. A connector sign-in changes how the harness receives
delegated access. It cannot bypass the approval step. See the
[plan workflow](../configure/coding-harness-mcp.md#plans) and
[ADR-0281](architecture-decisions.md#adr-0281).

[All architecture decisions](architecture-decisions.md)
