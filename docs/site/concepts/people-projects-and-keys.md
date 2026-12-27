# People, projects and keys

One ixway installation serves one organization: the people who use it, the
projects their work runs in and the keys their clients send. What anyone may
see or change comes from their account's current role and grants, never from
how their traffic is attributed.

## The organization {: #organization}

The organization model says who spent what:

| Part | Is |
|---|---|
| **People** | Whoever spend belongs to: a person, an agent (a harness with its own key) or a service (an application) |
| **Units** | The reporting tree, of any depth. Organization, Department, Team and Other are kinds of unit, not fixed levels |
| **Memberships** | Place a person in a unit for a period, so a move keeps old spend in the old unit |

Every key gets its own person entry when it is minted, so nothing that
carried a key is unattributed. A subagent is never a person: it is its
parent's work inside a session. Units belong to a project, so each project
has its own tree; most installations use only the default project's.

ixway attributes a request when a report is read, not when it is served. The
first match wins: the asserted user, the Claude Code account, the key, the
application, otherwise **Unattributed**. Correcting a link re-attributes
history without rewriting rows. See
[how identity resolves](organization.md#identity-resolution).

## Accounts, roles and disclosure {: #accounts}

A sign-in **account** is separate from a person in the tree. Linking the two
lets My usage show someone their own spend, and grants nothing. An account's
role sets what it may do and whose data it reads: its own, a project's, a
unit's or the organization's. Naming people, reading captured content and
each kind of export are separate disclosure grants. No preset grants captured
content, not even Owner. See [accounts and roles](access.md#accounts-and-roles).

## Projects {: #projects}

A **project** is the access boundary: keys, grants and telemetry live inside
one. Every installation has a default project for everyday use; further
projects separate other work. A disabled project's keys stop authenticating
and its rows leave every scoped read.

A project is an envelope. Organization admins set its outer limits: the
models it may use, whether its admins may build their own routing profiles,
the request-rate ceiling for its keys and the most content it may keep.
Project admins can only narrow it. See
[the project envelope](access.md#project-envelope). Two envelope switches
change what ixway does with traffic:

- [**Observe only**](access.md#observe-only) sends every request upstream as
  the client wrote it, still authenticated, limited, recorded and priced.
- [**Privacy mode**](capture-and-privacy.md#privacy-mode) stores no bodies
  and labels nothing for every key in the project.

A project does not separate anything at the provider. Projects whose requests
use one provider credential share that account's stored objects. Ixway refuses
to continue a stored OpenAI response for a project that did not create it, with
[limits](api.md#stored-state-between-projects). For real separation, give each
project a credential from a separate OpenAI project.

> #### A work project is not a project {: .info}
>
> Session pages and reports also show the repository a session's work
> concerned, read from the session itself or the `x-ixway-work-context`
> header. Reports filter it as **Work repository**. It groups work and never
> assigns a project, grants access or changes a key. Repository names count
> as content: reading them needs the content grant.

## Keys {: #keys}

ixway shows a token once and stores only its hash. Two key families exist,
and neither authenticates the other:

- An **inference key** (`ixk_`) sends model requests and calls the gateway's
  client endpoints.
- A **platform key** (`ixa_`) calls the administration and query APIs. It
  names explicit capabilities and projects, and never does more than the
  owner or operator who issued it may do now. See
  [platform keys](access.md#platform-keys).

### Inference keys {: #inference-keys}

An inference key belongs to one project and one owner, a person or a
registered app, both fixed at issue. To move a key, issue a replacement and
revoke the old one, so history stays with whoever made it. A key carries a
budget, per-minute request and token limits, a default routing profile, the
profiles it may name, a capture flag, privacy mode and an expiry. Budgets
and rate limits are soft: concurrent work and estimates can overshoot them.
See [key limits](access.md#key-limits).

Members issue their own keys under **Keys & connections**. Owners, operators
and project administrators also issue keys for others under
**Settings › Access › Credentials**. ixway's own traffic, such as labeling,
Ask and routing judges, runs on role keys and is never labeled or judged
itself, so it cannot loop.

## Where authority comes from {: #authority}

Every check reads current, stored authority. A role, grant or sign-in time
that a browser or client sends grants nothing, and each action rechecks the
caller whatever a page offered.

- **Withdrawal is immediate.** A key, even one with no expiry, stops when
  its owner's account or grant is withdrawn, and a platform key loses what
  its issuer loses.
- **A shared key acts as the key.** Routing defaults, budgets, rate limits
  and authentication follow the key and its bound person. A unit placement, a
  linked identity or `x-ixway-user` changes only whose spend it is. For a clean split, issue one key per person or
  harness.

## Related {: #related}

- [Access](access.md): roles, projects, keys and sign-in
- [Organization](organization.md): units, people and attribution
- [Routing policy](routing-policy.md#the-keys-principal): why routing follows
  the key's person
- [API keys](api-keys.md)
