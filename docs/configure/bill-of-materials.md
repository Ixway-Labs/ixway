# Bill of materials

The AI bill of materials, under Organization › Observe › Agents, lists what
the organization's AI traffic used: models, backends, clients, tools, MCP
servers, skills and destinations, read from traffic ixway already observed.
Some of what an auditor or customer asks for cannot be seen in traffic: who
answers for the bill, what system it describes, where a supplier hosts the
service, how long it keeps the data and whether it trains on it. Settings ›
Data & Privacy › **Bill of materials** is where you state those things.

Every fact a bill takes from these declarations has the basis **Declared**: your
statement about a third party, which ixway neither uses nor checks. Routing,
capture and retention never read them. **Configured** keeps meaning a gateway
setting ixway acts on.

On this page:

- [Author and subject](#author-and-subject)
- [Distribution marking](#distribution-marking)
- [Supplier terms](#supplier-terms)
- [Evidence and staleness](#evidence-and-staleness)
- [Declaration conflicts](#declaration-conflicts)
- [The gateway component](#gateway-component)
- [Definition hashes](#definition-hashes)
- [Who may change this](#authority)

## Author and subject {: #author-and-subject}
<!-- doc: summary="The organization that answers for the bill and the system it describes: names an organization, never a person." keys="aibom.document" keywords="author organization manufacturer supplier subject system intended use description version application licence sbom aibom cyclonedx" access="configure_privacy" -->

**Author and subject** (`aibom.document`) holds four things:

- **Organization**: the name, and optionally an `https` address, of the
  organization that answers for the bill. It is an entity, never a person or
  a contact: anything shaped like an email address is refused anywhere in the
  document.
- **Subject system**: the system the bill describes, with an optional
  version, intended use and description. A bill has one subject. Without
  one, it describes the traffic it observed.
- **Default sharing marking**: see [below](#distribution-marking).
- **Applications**: keyed by the application name your requests assert, an
  application's supplier and licence. The editor keeps entries the document
  already holds; the settings API writes them.

In the CycloneDX export the organization is the document's
`metadata.manufacturer` (with the reference `ixway:org`), its
`metadata.supplier` and the subject's manufacturer. `metadata.authors` is never
written, because that field means people. The subject is `metadata.component`,
and its intended use is the property `ixway:subject:intended_use`. Without an
organization, the bill lists its author as needing a declaration; without a
subject, it lists the subject system the same way.

The organization is also the operator of the ixway component, so it becomes
that component's provider (see [the gateway component](#gateway-component)).

## Distribution marking {: #distribution-marking}
<!-- doc: summary="Every exported file carries a TLP sharing marking: the exporter's choice, else the declared default, else AMBER." keywords="tlp traffic light protocol sharing marking distribution amber green red clear strict export" access="configure_privacy" -->

Every export carries a Traffic Light Protocol marking that says who the
file may be shared with: **CLEAR**, **GREEN**, **AMBER**, **AMBER+STRICT** or
**RED**. The Export chooser on the bill's page has a **Sharing marking**
choice. It starts at the default you declared, or AMBER when none is declared,
and a file never leaves unmarked.

The CycloneDX document writes it as
`metadata.distributionConstraints.tlp`. Every file, the three CSV tables
included, carries it in the `x-ixway-tlp` response header, as the period and
the filter travel. The security audit records the marking each export left
with. A link that names another value is refused.

## Supplier terms {: #supplier-terms}
<!-- doc: summary="Per backend: hosting region, retention, training use, data classification, a self-hosted supplier and its terms or licence." keys="aibom.suppliers" keywords="supplier terms retention training use region classification licence license backend self-hosted contract data processing" access="configure_privacy" -->

**Supplier declarations** (`aibom.suppliers`) are keyed by backend id. Each
may hold:

| Field | What it states | In the bill |
|---|---|---|
| Hosting region | A region name such as `eu-west-1` | `declared_region` |
| Data retention | A short summary, with optional days | `data_retention`, `data_retention_days` |
| Training use | No training, opt-out, may train or unknown, with a note | `training_use`, `training_use_note` |
| Data classification | Public, internal, confidential, restricted or your own word | `data_classification`, and a CycloneDX data flow |
| Supplier | The organization running a self-hosted backend | the backend's and its models' supplier |
| Terms or licence | A name and an `https` address | `supplier_terms`, and each model's licence |

A declared field answers the unknown the bill would otherwise list for it.
A model's licence is its per-model override in the terms, else the terms
themselves; per-model overrides are written through the settings API, and
the editor keeps them. A hosted backend keeps its configured provider as its
supplier, and a declared supplier is a fact beside it. A backend with a
declared classification carries one CycloneDX data flow, `bi-directional`,
named "Model requests and responses".

Saving a declaration records the backend's provider and endpoint as
configured at that moment (its binding), so a later bill can tell a
declaration made before the backend changed. Deleting a backend keeps its
declaration: the bill still applies it to that backend's history, and the
editor lists it as **No longer configured** with **Remove**.

Declarations sit apart from the gateway topology on purpose. Editing the
topology replaces the whole registry and needs the gateway capability, and
the bill's declarations need neither.

## Evidence and staleness {: #evidence-and-staleness}
<!-- doc: summary="Each declared field can cite an https address or a document id and the date it speaks for; over a year old reads as stale." keywords="evidence reference document date as of stale citation contract url" access="configure_privacy" -->

Each supplier field, and each application entry, can carry evidence: a
reference, the date it speaks for, or both. A reference is an `https`
address, without user information or a credential-named query parameter,
or a document id such as `MSA-2026-04`. The date may not be in the future.

The bill shows a declared fact as **Declared** with its date and reference in
the row's facts. Evidence dated more than twelve months before the bill is
**stale**: it reads as "Declared 2025-06-01 (over a year ago)", stays listed,
and still answers for its field. The exports carry the reference, the date
and the staleness as the properties `ixway:fact:<field>:evidence`, `:as_of`
and `:stale`, and in the components CSV's `facts` cell.

When an organization is declared, the CycloneDX document also lists a
citation for each native field a declaration filled (the manufacturer, the
subject's name, a licence, a supplier, a data flow's classification),
attributed to `ixway:org`, dated by its evidence and with the reference as its
note.

An address on a loopback or private host is withheld from exported files like
any other host an operator typed, unless the exporter includes private host
names.

## Declaration conflicts {: #declaration-conflicts}
<!-- doc: summary="A declaration that disagrees with the configuration keeps both values and is listed as Declaration disagrees with configuration." keywords="conflict disagree region binding out of date provider endpoint changed" access="configure_privacy" -->

Two disagreements are recognised. A declared region that differs from the
region the configuration states or the backend's host implies keeps both
values: the configured or inferred `region` and the declared one. A binding
that no longer matches the backend's provider or endpoint marks every field
of that declaration as possibly out of date.

Either way the declared facts are marked as conflicting, the unknowns they
would have answered stay, and the bill lists **Declaration disagrees with
configuration** (`declaration_conflict`), naming both providers or both
regions. It never names the endpoint, so a private host cannot leak through
the explanation. Saving the declaration again binds it to the backend as it is
now.

## The gateway component {: #gateway-component}
<!-- doc: summary="ixway itself is a component of every bill with requests: its version, licence, repository, source revision and the controls it applied." keywords="gateway ixway component controls version licence repository source revision commit data handling retention" access="configure_privacy" -->

Every bill with requests lists ixway itself as the component `gateway:ixway`:
the version of the node that assembled the bill (during a rolling upgrade, not
necessarily the node that carried a given request), its AGPL-3.0-only licence,
its source repository and the commit its image was built from. A custom build
that does not record its commit lists the source revision as unknown. Each
client uses it, and it dispatches to each backend in the bill.

Its facts are the controls it applied, read from the settings and code that
enforce them as of the bill's date: caller authentication, client credential
passthrough, model eligibility, budgets and rate limits (approximate preflight
estimates, never a hard ceiling), privacy mode, raw capture and retention,
credential redaction, the ledger's hash chain, export auditing, host
withholding and what ixway itself does with traffic. Per-key controls are
counted over the keys that carried the filtered traffic; a bill narrowed to
one person or one key says so instead of counting.

In CycloneDX it is a service with one data flow per storage tier ixway keeps
(ledger metadata, and stored blocks and raw bodies while capture is on), each
named with its retention. It never lists an endpoint: this installation's own
address does not leave.

## Definition hashes {: #definition-hashes}
<!-- doc: summary="Tool and skill definitions are identified by hash so a bill can show when one changed underneath you." keywords="definition hash tool skill drift version changed" access="" -->

A tool or a skill carries no version on the wire, so the bill names each
definition it saw by hash instead. A tool lists the hash of every definition
requests carried in the period, with how many requests carried each, and the
row says how many distinct definitions it had: **2 definitions** means the
tool changed underneath you. A skill lists the hash of each body it was
activated with, after the line naming its directory is dropped and the
directory is replaced by `<skill-dir>`, so the hash never carries anyone's
home path. A body whose text was not kept is counted as not hashed.

These are configuration, not content: every reader of the bill sees them,
every export carries them, and privacy mode does not withhold them. They
are properties under the schemes `ixway-block-v1-sha256` and
`ixway-skill-body-v1-sha256`, not CycloneDX hashes or versions, because no one
holding the schema or the skill file could reproduce them. Compare two bills
of the same filter to see what changed. A bill reads at most 2,000 distinct
tool sets, the most used first, and says how many it left unread.

## Who may change this {: #authority}
<!-- doc: summary="Bill of materials declarations need the privacy capability: owners and security admins." keywords="permission owner security admin capability audit history" access="configure_privacy" -->

The declarations sit on Data & Privacy and are written under
`configure_privacy`, which the owner and the security admin hold (see
[data and privacy](data-and-privacy.md#authority)). Edits stage in the page's
review and save together. Each save is checked against the revision it was
staged on, so two people cannot overwrite each other unseen, and each is kept
in the setting's history.

The documents name organizations, never people: they hold no account,
email address or contact. On a managed install they belong to the customer.
