# Capture, privacy and insight

For every request it settles, ixway records who sent it, where it went, its
usage, and its cost or that the cost is unknown.
Capture adds the content of requests and responses, which most insight
features read directly or through labels.

## What ixway always keeps {: #always-kept}

Every settled request leaves a record that does not depend on capture:

- **The ledger row:** one tamper-evident row with the provider's usage and
  the price, or **UNPRICED** when no price applies.
- **Routing:** the routing decision, the candidates excluded and why, and
  what the provider reported serving.
- **Attribution:** the key, account, asserted user and application.
- **Structure:** a hash, length, position and role for each content block,
  and each tool block's name and outcome. Threads, turns and sessions are
  built from this.

Recognized credentials are redacted before anything is hashed or stored, in
every configuration. Pattern-based redaction cannot guarantee a prompt holds
no secrets.

## What capture adds {: #capture}

**Capture** stores the content itself, in two forms:

| Record | Holds |
|---|---|
| **Stored blocks** | The text of each content block, stored once however many requests repeat it |
| **Raw bodies** | Protected copies of the request and response bodies, with stream timings |

A request is captured only when two switches allow it: the instance's
**Store request and response bodies** setting, on for new installations, and
the key's own capture flag. New client keys capture by default and their
creator can untick the box. An admin can lock it on or off for every new key
with **New key capture**. ixway's own keys, for labeling, Ask and routing
judges, start with capture off.

With capture on, the request page can replay the exact exchange, and Outputs
can name the commits, pull requests and files the work produced. See
[body capture](data-and-privacy.md#capture).

## Capture off and privacy mode {: #privacy-mode}

Two ways keep content out. They differ in what still reaches a model.

| | Capture on | Capture off | Privacy mode |
|---|---|---|---|
| Ledger, routing, attribution | Yes | Yes | Yes |
| Threads, turns, flame graph, replay timing | Yes | Yes | Yes |
| Stored text and bodies | Yes | No | No |
| Turn and session labels | From stored text | From the bytes in memory, unless you turn that off | None |
| Routing judges read the traffic | Yes | From memory | No; declared order is used |

**Capture off** stops storage, not analysis. While **Analyze without stored
bodies** is on, labels still come from the bytes in memory. Only the labels
are kept, with subagent titles and briefs and web calls' masked queries and
URLs, until the content window closes. Turn it off if a summary counts as
content for you. See [when capture is off](data-and-privacy.md#capture-off).

**Privacy mode** is the full opt-out. Set it on one key, or on a project for
every key in it. Its traffic stores no bodies and gets no labels or outputs.
No routing judge or router service reads it, in the background or while the
client waits, so its routing uses declared order. Turning privacy mode off
labels new traffic only. See
[privacy mode](data-and-privacy.md#privacy-mode).

## Retention {: #retention}

Three independent windows decide how long content and history last:

- **Raw bodies** are deleted after their window. The exact replay goes with
  them; ledger figures and derived data stay.
- **Stored block text** is blanked after its window. The block's identity
  stays, so charts, threads and existing labels are unaffected.
- **Billing history** prunes old ledger rows and what hangs off them, while
  the ledger chain stays verifiable.

A blank window never deletes. The windows and their defaults are on
[retention windows](data-and-privacy.md#retention).

## What insight needs {: #prerequisites}

Many pages stay empty until a background feature has what it needs. This
table answers "why is this page empty?".

| Feature | Needs | Off by default? |
|---|---|---|
| Turn and tool-call labels, Purpose | A **Labeling backend** chosen under **Settings › Intelligence**, plus stored text or **Analyze without stored bodies** | Yes, until you choose a backend |
| Session summaries | Labeling, **Allow session summaries**, at least one labeled turn, and a session that has gone quiet | No, once labeling is on |
| Findings | [Efficiency detection](data-and-privacy.md#efficiency-detection) on for the project | No on a new installation. An upgraded one analyzes only projects somebody turned on |
| Ask | **Enable Ask**, an **Ask model**, an active key with the `ask` role, queries turned on, and a model that can call tools in tools mode | Yes |
| Outputs | Captured content for the turns that produced them | No, while capture is on |
| Bodies on a request page | Capture allowed for that key, and the raw body within its window and size limit | No |

Labeling sends real prompt and tool-result text to the labeling model, even a
remote one, whether or not you capture. Through ixway it is gateway traffic,
priced and ledgered like any other request. Ask reads stored prompts only
with the separate **Let Ask read stored content** consent. See [labeling tiers](intelligence.md#labeling-tiers),
[content consents](intelligence.md#content-consents) and
[Ask](intelligence.md#ask).

## Related {: #related}

- [Data and privacy](data-and-privacy.md)
- [Intelligence](intelligence.md)
- [Sessions, turns and threads](sessions-turns-and-threads.md)
- [People, projects and keys](people-projects-and-keys.md)
- [Glossary](glossary.md#data-terms)
