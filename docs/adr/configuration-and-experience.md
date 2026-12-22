# Configuration and experience

A configuration screen can describe a change, stage it and request a
commit. The domain that owns the change must decide whether it is still
permitted. The [configuration guide](../configure/how-ixway-is-configured.md)
owns setting names, defaults and operating instructions.

## Settings and review

Resolve environment overrides, stored configuration and defaults in a
predictable order. Show which layer controls the effective value. A saved
value obscured by a deployment override can otherwise appear to have taken
effect. Display managed settings with their ownership so a customer can
understand a constraint even when they cannot edit it.

Group related typed edits into a review. A change to an endpoint can
alter where credentials and future requests go. Committing each intermediate
field as the user types can briefly create a configuration they never meant
to save. Show the proposed consequences and validate the entire change
against current authority and revisions.

Return a visible refusal if another edit or a policy change intervened.
After a verification interruption, make it possible to review the intended
change again. An expired session still requires a fresh sign-in. See
[ADR-0248](architecture-decisions.md#adr-0248).

## Views and navigation

Readers investigate different questions using the same underlying
objects. Keep an entity’s identity independent of the dashboard space
that led to it. Carry relevant filters, time windows and a return path
through a drill-down. When a destination cannot express a condition, make
that limitation visible. Silently dropping a filter can turn a project
figure into an installation total.

Represent a saved view by the address of a reproducible question.
Persisting the original result as a substitute would freeze permissions
and data at the instant it was shared. Run the question again under the
current viewer’s scope. Mark whether an interval follows the clock or
remains attached to calendar boundaries.

Refresh independent panels without replacing reader-owned state. A live
update should leave an expanded explanation available while the reader
checks a value. See [ADR-0064](architecture-decisions.md#adr-0064) and
[ADR-0217](architecture-decisions.md#adr-0217).

## Readable evidence

A person looking at a graph first needs to know what moved, over which
period and in what unit. Show the measured quantity prominently and keep
its definition, denominator, source and limits accessible next to it.
Missing observations should stay distinguishable from measured zeros
and estimates.

Use the same conventions for the same measure in cards, tables, charts
and detail pages. An estimated cost associated with a session can help a
reader investigate a change. It cannot establish how much of that session
belonged to a particular pull request. Keep the distinction visible at the
point of comparison.

Shared components make these conventions testable across themes, screen
sizes and keyboard interaction. Keep visual specifications in the
[design system](../design-system.md) so a change in type or color need not
rewrite the decision history. See [ADR-0208](architecture-decisions.md#adr-0208).

## Provider and routing editors

A model discovered at an endpoint may be unusable for a particular
dialect, credential or deployment. Let an operator inspect the source and
capabilities before incorporating it into a managed profile. A model card
is a versioned description. Its contents can help explain a choice without
authorizing a request or proving the model performs as described.

The flow view draws the routing path from the same draft the editor
validates. A free-form graph editor could express paths the gateway has
no way to execute. Moving a node changes its position. A typed operation
can instead stage a supported change to the profile, subject to review.

Keep observed activity for the saved profile separate from a replay of
the draft. A historical request can reveal a changed selection, while the
outcome on a different model remains unknown. See
[ADR-0249](architecture-decisions.md#adr-0249) and
[ADR-0288](architecture-decisions.md#adr-0288).

## Control and discovery

A harness should be able to discover a usable configuration without
learning a provider secret. Expose scoped reads and a narrow set of
operations that can be proposed as a plan. Put secret entry and the
one-time reveal of issued keys in the signed-in browser. This reduces
what a transcript can accidentally retain.

The control endpoint, optional retrieval channel and a report of MCP
servers declared by a client serve different purposes. Issuing an
inference key cannot grant control access. Signing in to a connector
cannot approve a pending change. A declaration observed in a request
does not register a service the gateway should call.

Use the same underlying checks when an operation is initiated from a
page or an authorized plan. In particular a request for capture off
cannot silently change a project’s privacy policy. See
[ADR-0281](architecture-decisions.md#adr-0281) and the
[control guide](../configure/coding-harness-mcp.md).

[All architecture decisions](architecture-decisions.md)
