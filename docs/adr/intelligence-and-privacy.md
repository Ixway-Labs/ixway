# Intelligence and privacy

The gateway can account for a request, reconstruct its structure, store
its content, label the work or contribute an artifact. These operations
have different inputs and permissions. The [privacy guide](../configure/data-and-privacy.md)
owns the available controls and retention periods.

## Capture and privacy

**Turning capture off stops new readable body storage.** A configured
analysis backend may still label eligible work from bytes in memory.
Making capture a prerequisite would force operators to retain text just
to obtain a label. Treating it as the only privacy control would obscure
when a model may still receive a projection.

Use key or project privacy mode to exclude traffic from new body capture
and insight labeling. Recheck eligibility before pending tasks read
offers or attach reused labels. A stored copy from a different key cannot
override the privacy choice for this occurrence. A session summary must
respect the privacy of contributing requests. Efficiency detection skips
private keys and projects as well.

Accounting, routing facts, block identities and structural tool evidence
can remain. That includes the origin of an MCP server declared to a
provider. Disabling future capture cannot erase past evidence by itself.
Contribution, external analysis and disclosure each require their own
checks. See [ADR-0278](architecture-decisions.md#adr-0278) through
[ADR-0280](architecture-decisions.md#adr-0280).

## Labels and their anchors

Two turns can contain the same text while belonging to different people
or projects. Labeling identical content repeatedly wastes work. Attaching
one label to just the first matching turn instead would make later
occurrences disappear. Separate a versioned label from each authorized
anchor that connects it to a turn, session, call or request.

The last message seen so far may be an intermediate tool result. Wait
for the signal that closes the relevant unit of work. A quiet turn, an
observed call result and a stable session have different clocks. A
summary can become stale if new work arrives. Keep that limitation
visible when showing it.

Deterministic evidence identifies concrete outputs. A label can name
or describe a detected result without inventing one. Distinguish a
historical label surviving ordinary retention from evidence that still
permits inspection of its source. See
[ADR-0033](architecture-decisions.md#adr-0033) and
[ADR-0067](architecture-decisions.md#adr-0067).

## Projections and judgments

Reading all deferred judgments from storage prevented useful routing
when capture was disabled. Project the necessary input while the
request is available, then hand it off in bounded memory after ledger
identity is established. A durable job containing the text would amount
to another content store with a different retention policy.

Exclude private traffic from that handoff and check current privacy again
when consuming it. If a projection expires or a node restarts, use
permitted stored evidence where available. Otherwise record unavailability
and follow the profile’s fallback. Rejudging an old request offline still
requires suitable retained content. Separately configured inline strategies
have their own request-time behavior.

Version the evidence used for classification. Adding a key to a new-style
classification round changes coverage without invalidating other keys’
answers. Preserve the previous generation and listed-key scope of stored
policies that predate explicit scope. See
[ADR-0273](architecture-decisions.md#adr-0273) and
[ADR-0283](architecture-decisions.md#adr-0283).

## Queries and Ask

A chart, a saved query and a tool call can ask the same question. Give
them one structured representation over declared dimensions, measures and
joins. Plan it against published read-only views with current scope,
bounded cost and bound values. Free-form SQL from a model would bypass
those constraints. A text grammar must reach the same checked plan.

Ask receives page context the server can substantiate. It can build a
chart from results it already holds. A request for stored content needs a
permitted row and content disclosure in addition to query access. An
identifier in a prompt grants neither. Treat returned prose as untrusted
data and retain audit evidence for the question and its model usage.

The same checks apply when reopening a saved query, exporting a result
or following an aggregate to its inputs. A query link conveys a question,
never the original reader’s access. See [ADR-0068](architecture-decisions.md#adr-0068)
and the [Ask guide](../ask.md).

## Evidence for improvement

A repeated block might be a required instruction. A repeated tool call
might follow a failed attempt. Surface the evidence, occurrence identity
and detector version so a reviewer can tell those cases apart. Bound
any proposed monetary opportunity by recorded cost and state where
coverage is incomplete.

Keep suggestions, reviewer dispositions and applied changes separate.
Accepting a finding cannot prove that someone changed the harness or that
the next task cost less. Compare equivalent work with independent outcome
evidence before attributing an improvement. An evaluation that computes
its expected answer through the same query it tests can repeat the same
mistake on both sides.

Keep basic findings usable with external services absent. Pin model
revisions when comparing fingerprints. A hash or vector can still reveal
relationships between inputs, so generating one locally gives no automatic
permission to export it. See [ADR-0079](architecture-decisions.md#adr-0079)
and [ADR-0193](architecture-decisions.md#adr-0193).

## Who detection works for

A scan once ran with the grants of the person who enabled it. When that
person left, the organization's findings stopped. The scan also obeyed
the settings that protect people from being singled out, so a group floor
meant for managers hid a person's own findings from that person.

Separate the two questions. Whether Ixway may analyze a project belongs
to the organization: a setting, the project's own choice and privacy mode.
Who may see a result belongs to each reader and is decided again on every
read. The alternative, filtering during detection, stores one person's
disclosure rules in the results. A later policy change would then miss
some findings or expose others.

The price is that a finding about someone can exist before anyone may
read it. One custody filter must therefore stand behind every list,
detail, prompt, export and count. Detection's identity labels audit
entries and grants no access, so losing the filter cannot be excused by a
powerful service account.

An organization still needs to know that a problem is common. A roll-up
answers that for organization-wide readers with banded counts over a
minimum number of people. It names nobody and says nothing about groups
it left out, because a mentioned remainder can be subtracted. "Nearly
everybody" is withheld too, since it names each colleague of whoever is
unaffected, and people whose projects are not analyzed cannot stand in
for the unaffected. New work moves rows once a day, so one person's
session cannot be watched moving a count.
See [ADR-0305](architecture-decisions.md#adr-0305).

[All architecture decisions](architecture-decisions.md)
