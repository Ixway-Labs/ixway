# Ixway Intelligence

Choose how ixway labels activity, answers questions, evaluates routing decisions
and finds similar work. Open **Settings → Intelligence**. **Features** is a
table of each available feature: its status, the model or connection it
uses, and a **Settings** button. Its **Extraction** rows group the features
that share the labeling pipeline. Self-hosted operators use
**Connections** to configure inference for ixway's own work. **Advanced** holds session and classification settings.
Client connections have their own editor under **Gateway → Providers & Models**.

The first-request checklist can be completed with Intelligence off. After
the first successful client request, **Maybe later** dismisses the optional
invitation for your account. You can return to Intelligence at any time.

## Readiness {: #readiness}
<!-- doc: summary="Review what powers each Intelligence feature and find the setting it needs." keywords="overview readiness checklist labels ask judge fingerprinting setup" access="configure_intelligence" -->

Each row shows **Ready**, **Needs setup** or **Off**. A row that needs
setup says what is missing beneath its name; select the (i) beside any
status to see why. **Off** means the feature is inactive. A missing
route, key, input or worker can keep a configured feature from running.
Select **Settings** or the row to open the feature, and follow its setup
action. Other destinations, such as **Choose connection**, are in the row's
**⋯** menu. Data Explorer can run queries without a model.

**Extraction** holds turn and tool-call labels, session summaries and
categories. One background worker produces all three from the same turns,
and summaries and categories wait on labels. Extraction is **Ready** when
all three are, **Partly ready** when some are, and otherwise **Needs setup**
or **Off**. Its **Settings** opens labeling, which holds the connection and
model all three use.

- **Labeling** describes turns and tool calls. Session summaries and analysis
  of in-memory content have their own permissions.
- **Ask** answers questions about permitted usage data and the configuration
  guide. Tool mode needs a model that can call tools.
- **Routing** can use a chat classifier or a typed System One judge. Routing
  owns the profile, shadow evaluations, budgets and enforcement.
- **Local fingerprinting** uses pinned embedding weights on this node or a
  serving peer to find similar work. It runs in background jobs.

A configured model, a successful compatibility check and an observed result
provide different information. Check the selected feature and destination
before enabling it for traffic. Under **Connections → Use connection**, choose
**Prepare compatibility checks** once and review the dedicated internal key.
Saving the key allows up to six checks per minute with raw capture off. Choose a
check to send a fixed synthetic example through the gateway. Ixway validates
the response and receipt on the gateway node serving this page. When an
engine is reached on loopback, check it from each node that runs the feature.
The recent activity line looks for successful feature requests in projects
you can read.

## Intelligence connections {: #connections}
<!-- doc: summary="Choose dedicated inference or a gateway connection for ixway's own features." keys="intelligence.connections" keywords="connections dedicated provider key private inference ollama vllm gpu local pod compose vm host" access="configure_intelligence" -->

Use an existing gateway model when you want to share its upstream account and
capacity. For dedicated inference, add a connection, select its model and
review the change. Saving the connection leaves features idle until you assign
it. A dedicated source is for internal inference. Client exposure is a separate
decision under Providers & Models.

:::standalone
For a dedicated hosted API, choose an OpenAI-compatible or Anthropic messages
endpoint and a provider-purpose credential from the vault. To reuse a gateway
provider with its existing authentication, select **Existing gateway provider**. For an engine on your network, enter its address from the
ixway worker's network. For a GPU attached to the gateway host, run the engine
as a host service, a Compose sibling service, or a sidecar in the same
Kubernetes pod. The local inference fleet guide contains deployment recipes.
In Compose, a sibling is reached by service name. Inside a Kubernetes pod a
sidecar can be reached by loopback. Each worker that uses a loopback address
needs its own local engine or explicit placement on a serving node.
:::

Pick the feature that may use the connection and review its effective
destination, content permissions and limits. A small local model can label
activity while a separate model answers Ask questions. Typed judges and the
fingerprint embedder have their own interfaces. An OpenAI-compatible chat
endpoint alone establishes neither capability.

## Labeling backend {: #labeling-backends}
<!-- doc: summary="Labeling through ixway, direct to a provider, from local fingerprints first, or off; the fields each way shows." keys="extract.backend extract.model extract.base_url extract.api_key_secret extract.gateway_url extract.gateway_key_secret extract.thinking extract.escalation extract.classification_key_secret intel.ladder_threshold" keywords="backend route self direct provider openai anthropic ladder model endpoint credential gateway address remote reasoning thinking escalation" access="configure_intelligence" -->

**Labeling backend** (`extract.backend`) is available under
**Features → Turn & tool-call labels → Settings**. Only the fields the chosen way uses are shown.

| Choice | Value | Fields |
|---|---|---|
| Through ixway | `self` | **Labeling route**, and a folded "Use a different ixway gateway" |
| Direct to a provider | `openai` or `anthropic` | provider, **Provider endpoint**, model, **Provider credential** |
| Local fingerprints first | `ladder` | **Escalate to**, then the fields of the way it escalates |
| Off | `off` or unset | none |

**Through ixway** is the metered path. Each labeling call is a gateway request
on a key with the `extraction` role, routed, priced and settled like a
client's, and classed `ixway_extraction` so it is never labeled itself. Its
spend is netted from savings. The **Labeling route** (`extract.model`) is any
assigned Intelligence connection or a model, alias or routing profile this gateway serves.
Connection setup offers to create the key when none is active.

Under "Use a different ixway gateway", **Gateway address**
(`extract.gateway_url`, `IXWAY_EXTRACT_GATEWAY_URL`, unset) sends labeling
to another ixway gateway instead of this node, and **Gateway credential**
(`extract.gateway_key_secret`) names a virtual key with the `extraction` role
on it. That gateway never accepts this node's own role key, so with an address
and no credential labeling stays off and the readiness checklist says so. The
address applies to labeling and to escalations from local fingerprints, never
to Ask, which always asks this node. The fold opens by itself while an address
is set. A credential without an address is presented to this node instead of
its role key.

**Direct to a provider** sends the digest to an OpenAI-compatible or an
Anthropic endpoint. **Provider endpoint** (`extract.base_url`) lists each
backend's base URL plus local Ollama (`http://localhost:11434/v1`). The model
is sent as listed, so pair it with an endpoint that serves it. **Provider
credential** (`extract.api_key_secret`) names the API key. The endpoint is
probed first, and a transport error keeps labeling off. A direct provider
records only a model id; its spend does not reach the ledger.

Both credentials name a vault entry, never a value; see [access](access.md).
The entry must be stored for the **provider** purpose; an export or webhook
entry is refused when saved and ignored when read. A credential is sent only
over https, or over http to this machine (`localhost`, `127.0.0.1`, `::1`);
saving an `http://` endpoint to another host while a stored credential is set
is refused, and a stored credential already set for one is withheld. An
endpoint with no credential may use `http://` anywhere, so a local or LAN
engine keeps working. Keys supplied by the deployment environment
(`IXWAY_EXTRACT_API_KEY`, `IXWAY_EXTRACTION_KEY`) are not part of that rule and
keep going to the endpoint the deployment names, `http://` included. They are
not sent to an endpoint that was instead changed here to something other than
the deployment's own; name a stored credential for that endpoint. Pairing a
credential with an endpoint, or changing the endpoint a credential is paired
with, also needs the gateway configuration capability, as it does for providers.
**Other…** takes a value outside a list, and **Not set** clears it.

Switching ways keeps the other way's saved values. They are not read: a
saved endpoint is ignored through ixway, and a gateway credential is ignored
direct. The review dialog says so before saving. The route or model is shared
by every way and stays on screen.

**Model reasoning** (`extract.thinking`, Advanced) defaults to inherit, which
sends nothing. On `anthropic`, true and false enable or disable thinking. On
`openai`, only false has an effect: it asks the model not to reason, which a
thinking local model needs to answer in time.

### Choosing a model {: #labeling-model-choice}

Labeling calls the model for every turn and tool call, so the model's size
is most of what labeling costs. A small model writes these labels as well as
a large one. The route and model lists offer only light models and models
with no declared class, in this order:

1. **Recommended**: one small model per route, each listed only when this
   gateway serves it:
   - local Ollama: `gemma4:31b`, marked **Most tested**;
   - OpenAI: `gpt-5-nano`;
   - Google: `gemini-2.5-flash-lite`.

   No Anthropic model is recommended: Claude Haiku is larger than labeling
   needs.
2. Other light models.
3. Models with no declared class, with a caution that their size is not
   known.

Standard and frontier models are not listed. They are hidden, not refused:
**Other…** still takes one. A standard model then shows a cost warning with
an estimate: last week's labeling tokens through this gateway, priced at the
model's rates in the price table, scaled to a month. With no labeling history
through this gateway, or no price for the model, it says so instead of a
number. A frontier model shows a strong warning, and the review dialog
repeats it before saving. A saved standard or frontier model still shows, as
Other with its warning.

A routing profile or alias is classed by the highest class among its primary
targets. Classes are declared on [providers and models](providers-and-models.md).

### Local fingerprints first {: #classification-ladder}

Offered when [local intelligence](#local-intelligence) is configured. A turn
is embedded locally and compared with labeled turns of the same fingerprint
generation. If the nearest is at least **Local labeling confidence**
(`intel.ladder_threshold`, on Local Intelligence, defaults to 0.85) similar,
its label is reused and no model is called. Otherwise the turn goes where
**Escalate to** (`extract.escalation`, unset) says: through ixway or to a
provider, with that way's fields. Escalating through ixway uses a key with
the `classification` role; **Escalation gateway credential**
(`extract.classification_key_secret`) names one on the gateway at **Gateway
address**, and is required there. Call and
session labels always escalate. Without local intelligence or an escalation,
the ladder resolves off.

## Labeling tiers {: #labeling-tiers}
<!-- doc: summary="Turn, call, session and ephemeral labeling, what turns each on, and when a turn is ready to label." keys="extract.include_utility extract.include_compaction extract.turn_idle_ms" keywords="extraction labeling consent turn call session ephemeral utility compaction summaries" access="configure_intelligence" -->

Labeling sends a digest of real prompt and tool-result text to a model and
stores what it says: what a turn was for, what a tool call did, how a session
went. Each kind of egress has its own consent.

| Tier | Labels | Turned on by | Default |
|---|---|---|---|
| Turn | a finished turn, from stored blocks | **Labeling backend** (`extract.backend`) | unset (off) |
| Call | a tool call, from stored blocks | the same backend (ADR-0077) | — |
| Session | a settled session, from its turn summaries and opening line | **Allow session summaries** (`extract.session_tier`) | on |
| Ephemeral | a finished turn and its tool calls, from bytes in memory | **Analyze without stored bodies** (`extract.ephemeral`) | on |

The session and ephemeral tiers are on by default and do nothing until a
labeling backend is configured. Naming one through `IXWAY_EXTRACT_BACKEND` keeps
those defaults too. Set `IXWAY_EXTRACT_SESSIONS=false` and
`IXWAY_EXTRACT_EPHEMERAL=false` independently for deployment-owned opt-outs;
turning capture off alone does not disable either tier.

Configuring a labeling backend is the decision to send digests anywhere.
Each tier can be turned off by name, and the review dialog says what that
costs (ADR-0279). A backend that is only half configured, such as a model
with no endpoint, resolves off silently rather than queuing jobs that cannot
run.

A session is labeled when it settles. A session label describes the
session's turn labels and work products too, so when a turn is labeled late,
re-labeled, or gains a work product after its session settled, that session
is labeled again one settle window after the last such change. When an
upgrade changes the session digest format or a taxonomy version, every older
session label stops matching, and quiet sessions never settle again. While
the session tier is on, an hourly sweep re-labels up to 100 of those
sessions per run until none remain. Each re-label costs a labeling call
unless an identical digest already has a label.
`mix ixway.extract --sessions` does the whole backlog at once.

**Turn idle time** (`extract.turn_idle_ms`, defaults to 120,000 ms) is how
long a turn must be quiet before it is labeled. A turn's reply and tool
results arrive on later requests, so labeling at once would describe one user
message and buy a new label on every request. Labels are memoized by digest.

The turn and call tiers read blocks that capture stored, so a key that does
not capture has nothing for them. The ephemeral tier labels such a key's
turns and finished tool calls at settlement and stores only the labels, each
linked to the request that carried it and then to the stored turn or call
(ADR-0278, ADR-0279). The same switch keeps what a web search or fetch asked
for: the query, the URL without credentials and with query values masked,
and the question asked of the page; and what a subagent was spawned for: the
title its spawn call gave it and the opening of its brief. They are
forgotten on the content retention window. A private key or project keeps none of them. A turn is labeled when the reply that ends it arrives,
or when the next request opens a new turn, whichever comes first; the second
reuses the first's label (ADR-0282). A completed response that requests more
tools can also produce an **Observed so far** label. This provisional label
keeps a branch visible when the client replaces its latest message or leaves
mid loop. It describes the first observed work, not completion, and a complete
label replaces it later. Session summaries preserve that distinction.
Labeling from memory is best effort: a busy labeling slot or failed backend
can still miss a label. Story explains when content is unavailable for
backfill; enabling capture later does not by itself recover bytes that were
never kept. Under
sampled call coverage, only failed and named calls are labeled this way: the
largest-call ranking needs the whole session. A request whose bodies are
stored is left to the turn and call tiers.

**Utility and compaction requests** are excluded unless **Label utility
requests** (`extract.include_utility`, off) or **Label compaction
requests** (`extract.include_compaction`, off) is on. Without stored bodies
they also need the ephemeral tier. Neither turns on session summaries. Both
apply to new traffic; older requests need reprocessing. Ixway's own traffic
(extraction, classification, Ask and routing judges) is always excluded, so
no setting can start a labeling loop.

## Content consents {: #content-consents}
<!-- doc: summary="The four switches that let content, or something derived from it, leave ixway; each is its own decision." keys="extract.session_tier extract.ephemeral ask.include_content intel.contribute" keywords="consent privacy session summaries ephemeral stored content ask fingerprints sidecar egress" access="configure_privacy" -->

Four settings decide whether content, or something derived from it, goes
somewhere new. None implies another, and each needs `configure_privacy`
(ADR-0214). Session summaries and analysis without stored bodies are on by
default, so a deployment with a labeling backend gets full insight; turning
either off is the privacy choice (ADR-0279). The other two are off. They are shown here beside the feature they
gate.

| Setting | Allows |
|---|---|
| **Allow session summaries** (`extract.session_tier`) | turn summaries and each session's opening line to go to the labeling backend |
| **Analyze without stored bodies** (`extract.ephemeral`) | labeling turns from bytes in memory |
| **Let Ask read stored content** (`ask.include_content`) | Ask to read stored prompts and tool-call content |
| **Share private fingerprints** (`intel.contribute`) | fingerprints to leave for a configured sidecar |

A summary is content. An operator who stopped retention for compliance may
consider a written-down summary to be what they stopped, so turning capture
off is not taken to mean that: it stops storage, and labels keep coming from
memory until **Analyze without stored bodies** is turned off too.

**Ask reading content.** With the consent on, Ask may read one tool call's
input or result, or the prompt and recorded replies of a turn, by a row id it
already holds. Each read is checked against the asking reader's
scope, must fall inside the [query range](#query-bounds), is capped at 8 KB
and counts as a tool call. The setting is read on every call, so turning it
off stops the next read. [Query prose](data-and-privacy.md) off refuses
content reads too. The consent text names the backend that would read the
content and whether it is remote.

**Fingerprints.** The consent covers both directions: asking a sidecar for a
score puts the same fingerprint on the wire. Naming a sidecar is deployment
configuration and sends nothing by itself. No sidecar ships with ixway.

## Tool-call coverage {: #call-coverage}
<!-- doc: summary="Which tool calls the call tier labels: all eligible calls by default, or a sample." keys="extract.call_policy extract.call_top_n extract.call_tools extract.call_exclude_tools extract.call_min_bytes" keywords="tool calls sampling coverage exclude include floor top n failures" access="configure_intelligence" -->

**Tool-call coverage** (`extract.call_policy`) defaults to `all`: every
eligible call is labeled when its result arrives. `sampled` is the
opt-in alternative.

| Setting | Default | Under `all` | Under `sampled` |
|---|---|---|---|
| **Never label tools** (`extract.call_exclude_tools`) | empty | skips these names; a trailing `*` matches a prefix | not read |
| **Minimum tool-result size** (`extract.call_min_bytes`) | 0 (no floor) | skips calls with smaller stored blocks | not read |
| **Always label tools** (`extract.call_tools`) | empty | beats an exclusion | always selected |
| **Calls sampled per session** (`extract.call_top_n`) | 3 | not read | the top N calls by attributed tokens |

Under both policies, a call that errored is always labeled, and a call in an
excluded turn never is. The floor reads bytes, not tokens, so `all` decides
each call as it completes. Under `sampled`, the top-N ranking waits for the
session to settle.

Labeling runs one job at a time per node by default
(`jobs.extract_concurrency`, on the [instance](instance.md) page), so a
backfill under `all` takes hours.

## Categories {: #categorical-trial}
<!-- doc: summary="Where turn and session categories come from: the labeling model, or a System One classifier for all client keys or a few." keys="extract.decisions" keywords="categories category source system one classifier activity domain archetype outcome retry round epoch keys" access="configure_intelligence" -->

Every labeled turn gets an activity and a domain; every labeled session also
gets an archetype and an outcome. **Categories come from** one of two
sources (`extract.decisions`):

- **Labeling model** (the default). The model that writes summaries assigns
  the categories in the same call. Nothing extra is sent or paid.
- **System One**. A typed classifier connection answers the same questions
  from fixed criteria. Its categories are more consistent from session to
  session, which matters when you compare or chart them. Summaries, keywords
  and work products stay on the labeling model.

Choose System One when you read the category breakdowns closely, or when the
labeling model is small and its categories drift. It needs an enabled System
One connection, set up under Routing › Judges (see
[judges and experiments](judges-and-experiments.md)), and it does nothing
until labeling runs.

**Cost.** Each labeled turn and session makes one paid call to the connection,
on top of the labeling call. The calls share the connection's budget, rate
limits and sampling rate with its other work, and settle in the usage ledger
as `ixway_classification`. The connection receives retained turn digests and
session summaries with their opening lines. Session categories need session
labeling on. Ephemeral turns and tool calls keep the labeling model's
categories.

**Which keys.** System One covers every client key. Under **Limit to specific
keys**, it covers only the keys you list (up to 32). Some sessions are never
sent, whatever the scope: sessions with ixway's own role keys, sessions that
mix keys, sessions whose key is no longer active, and local-only sessions
unless the connection is local. A policy saved before this choice existed
keeps its key list.

**Uncertain answers.** When the classifier cannot decide an axis, or the call
fails or times out, that axis keeps the labeling model's category and the
fallback is recorded. **Recent classifications** lists the last twenty calls
with their status, latency, tokens and answers; a row opens the call's cost.

**Start a new classification round** makes System One classify again. Within
a round, content that was already classified reuses its answer, and a call
that failed is not tried again. A new round drops both, for every covered
item, not only uncertain ones: labeling jobs from then on classify again
instead of reusing earlier answers, and each covered turn or session costs one
paid System One call when it is next labeled. Nothing re-runs by itself.
Existing labels stay until something labels them again; running **Extract
insights** (Instance › Operations) afterwards re-classifies history on covered
keys, with both the labeling call and the System One call. Choosing another
connection, or editing the chosen one, also starts a new round; changing the
scope or the key list does not.

Switching back to the labeling model stops new System One calls. Labels it
already produced keep their categories.

### Setting it up {: #categorical-trial-setup}

1. Under Settings › Intelligence, keep the labeling backend configured: it
   still writes summaries, keywords and work products. For session
   categories, turn session labeling on as well; choosing System One does not.
2. Under Routing › Judges, create a connection for classification and enable
   evaluations for it. Enter its key through the encrypted credential form,
   or name an environment variable the serving process can read. Set a
   bounded timeout, daily budget, maximum concurrency and per-call
   reservation; a 5,000 ms timeout and a concurrency of 2 are reasonable
   starting limits. Declare both token rates with their source to price the
   calls, or their cost stays unknown. Saving the connection makes no call.
3. Back under **Categories come from**, choose **System One** and the
   connection. To start with one test key, open **Limit to specific keys**,
   turn on **Only the keys below** and pick it. Save from the review bar.
   Saving authorizes sending those keys' retained digests to the connection.
   It starts no inference and does not label history.
4. Send ordinary traffic through a covered key, then expand **Recent
   classifications** to inspect each call.

A connection's limits are shared with all of its work, so a connection used
only for classification keeps its cost easy to read.

### Review and rollback {: #categorical-trial-review}

Timeouts and uncertain attempts are recorded and not retried automatically.
Review a sample against the source work, including abstentions and
disagreements, before widening the key scope. Compare the combined labeling
and classifier cost, summary quality and queue throughput. Agreement between
models and the probabilities they report do not establish accuracy. Session
outcome evidence still gates an outcome when the classifier reports
`delivered`.

After switching back to the labeling model, calls already admitted may
finish. Earlier labels and their ledger entries remain, and nothing is
labeled again until a job runs.

## Ask {: #ask}
<!-- doc: summary="Ask answers questions from the query surface through this gateway: what it sees, what it costs, and its limits." keys="ask.enabled ask.model ask.mode ask.max_cost_usd_per_question ask.max_tool_calls ask.max_iterations ask.result_row_cap" keywords="ask question model cost budget content tools single query auto limits" access="configure_intelligence" -->

Ask answers questions about the gateway's own data, and about how ixway
works from this guide. A model runs structured queries on the query surface
under the asking reader's scope and cites each one; for a
question about configuration it reads this guide and cites the section it
used. It is on only when:

- **Enable Ask** (`ask.enabled`, off) is on;
- **Ask model** (`ask.model`, unset) names an assigned Intelligence connection or a model this gateway routes;
- the query surface is enabled;
- an active key with the `ask` role exists (see [access](access.md));
- under the `tools` mode, the backend serving the model can call tools.

A missing condition leaves Ask off and is named. The consent text at the
switch names the backend questions will reach and whether it is remote.

### What Ask sees {: #ask-sees}

By default, only what the query surface publishes: the schema, query results
(numbers, ids, labels, model, backend and key names) and session summaries.
Never prompt or response bodies. Traffic text reaches the model only inside
tool results, marked as data. Reading stored content is a
[content consent](#content-consents).

### Answers from this guide {: #ask-docs}
<!-- doc: summary="Ask reads this guide for configuration questions and cites the section; the guide gives defaults, never this installation's values." keywords="ask docs guide citation read_docs grounding defaults configure" -->

Ask reads this guide through its `read_docs` tool. A search returns
sections by title and summary; a read returns one section's text, without
its standalone-only passages on a managed install. The answer cites the
section as `docs:<page>#<id>`, and the citation links to the section only
when Ask read it in that question.

The guide explains behaviour and defaults, never this installation's
current values. A current value comes from [current settings](#ask-settings)
and a number about traffic from a query; a default is not stated as the
current setting.

An answer that stands on the guide alone counts as answered. The question's
record says what the answer stood on (the data, the guide, or both) and
which version of the guide was read. On a Settings page Ask is told the
area and tab, and which sections of this guide explain them.

### Current settings {: #ask-settings}
<!-- doc: summary="Ask reads this installation's current settings and routing policy, only in the Settings areas the asker may open." keywords="ask get_settings current value live setting citation routing policy why this key not visible secret topology" -->

Ask reads this installation's values through `get_settings`: named
settings, or every setting of one Settings area. Each comes with its value,
the layer that set it (environment, store or default), its control and unit.
The answer cites it as `setting:<key>`, and the citation links to the
setting's row only when Ask read it in that question.

Ask returns a setting only when the asker may open its area. A setting in
any other area is counted as not visible to you, and its value is never
sent. A secret says only whether it is set. The topology is sent as a
summary: backend ids, providers, engines and models, and each profile's
strategy, mode and pin, never a URL, header or credential. On a managed
install a setting the host hides does not exist for Ask either.

`get_routing_policy` explains why a key routes where it does, with the same
explanation as [why this key](routing-policy.md#why-this-key). It needs the
Routing area, and names only keys the asker may administer.

Settings reads have their own cap of six per question and spend nothing
from **Tool-call limit**. They ground an answer the way a query does.

### Ask on Settings pages {: #ask-configure}

An owner or operator who reads the whole dashboard has Ask on every page,
with every tool. A reader whose dashboard is Configure alone, such as
finance or a security administrator, has Ask only on the Settings areas
they may open. Their questions are offered this guide and the settings
tools, never a query of traffic or spend data, and run in the `tools` mode
whatever **Answer mode** says. Finance on Pricing reads Pricing's settings;
asked about the gateway's backends, Ask says they are not visible.

### What it costs {: #ask-cost}

Every model turn is a request on the `ask` key, routed, priced and settled
like a client's, with class `ixway_ask`. Savings reports net it as ixway's
own spend. The key's budget and rate limits bound the feature as a whole.

**Spending stop threshold** (`ask.max_cost_usd_per_question`, defaults to
0.25) stops a question once its settled spend reaches the amount. It is
checked between calls, so the call that crosses it finishes. An unpriced
model cannot be bounded by cost; the other limits still hold.

### Modes and limits {: #ask-limits}

**Answer mode** (`ask.mode`, defaults to `auto`): `tools` runs the tool loop
only; `single_query` asks for one query, which ixway runs and renders;
`auto` runs the loop and falls back to one query when the loop would answer
ungrounded.

| Setting | Default | Bounds |
|---|---|---|
| **Tool-call limit** (`ask.max_tool_calls`) | 8 | data calls per question; schema reads and guide reads each have their own cap of four, and settings reads one of six |
| **Model-turn limit** (`ask.max_iterations`) | 12 | model turns per question, tool turns included |
| **Rows sent to the model** (`ask.result_row_cap`) | 200 | rows per result; a cut result says so |

Ask's queries also obey the [query bounds](#query-bounds).

## Local intelligence {: #local-intelligence}
<!-- doc: summary="The local embedding model that fingerprints turns: model, pinned revision, serving placement and weights." keys="intel.embedder intel.model_repo intel.model_revision intel.cache_dir intel.offline intel.serve intel.params_filename intel.batch_size intel.batch_timeout_ms intel.turn_idle_ms" keywords="fingerprint embedder embedding model revision pinned serving weights offline cache node" access="configure_intelligence" -->

Local intelligence embeds each turn with a small model inside ixway and
stores a compact fingerprint. Fingerprints group similar prompts into
exploratory clusters in Recurring work's Repeats method and let labeling answer
from [local fingerprints first](#classification-ladder), which is chosen on
the labeling feature settings. They are computed in background jobs only.

**Local fingerprinting** (`intel.embedder`) defaults to off. `serving` turns
it on and needs **Embedding model** (`intel.model_repo`, defaults to
`sentence-transformers/all-MiniLM-L6-v2`) and **Pinned model revision**
(`intel.model_revision`, unset). There is no default revision on purpose. It
must be a commit hash (7 to 64 hex characters); a branch name is refused,
because a moving model would change what a fingerprint means. Without a
revision, fingerprinting resolves off, and the page's status line names the
missing field.

**Embedding model** lists the models known to fit the local serving:
`all-MiniLM-L6-v2`, `all-MiniLM-L12-v2` and
`paraphrase-multilingual-MiniLM-L12-v2`. Choosing one also stages the commit
ixway pins it to as **Pinned model revision**; review shows both changes
before Save. **Other…** accepts any repository, and then you enter its
commit hash yourself. The model must be a mean-pooled sentence-transformers
encoder with `model.safetensors`.

The listed models are Apache-2.0, and ixway does not ship them: each is
downloaded from Hugging Face when fingerprinting starts. Their model cards
describe the training data. `all-MiniLM-L6-v2` and `all-MiniLM-L12-v2` were
fine-tuned on about 1.17 billion sentence pairs, about 62% of them Reddit
comments from 2015 to 2018, and the cards give no per-dataset licences. The
multilingual model's card does not describe its data. Read the cards before
you enable fingerprinting if training-data provenance matters for your
installation.

The model starts after the gateway's endpoint, so the proxy never waits on a
download; a failed fetch retries with backoff while fingerprint jobs wait.
A model problem is never a gateway outage.

| Setting | Default | Effect |
|---|---|---|
| **Host the model on this node** (`intel.serve`) | on | off uses a peer's model over the cluster |
| **Use downloaded weights only** (`intel.offline`) | off | on refuses downloads; files must be cached |
| **Model cache directory** (`intel.cache_dir`) | unset (user cache) | where weights are kept |
| **Model weights filename** (`intel.params_filename`) | `model.safetensors` | for a repository with another layout |
| **Embedding batch size** (`intel.batch_size`) | 8 | inputs per batch |
| **Embedding batch wait** (`intel.batch_timeout_ms`) | 100 ms | wait while filling a batch |
| **Fingerprint idle time** (`intel.turn_idle_ms`) | 120,000 ms | quiet time before a turn is fingerprinted |

All but **Fingerprint idle time** apply at the next restart.

:::standalone
In a container, set the cache directory to a persistent path the release
user can write, or every boot downloads the weights again. An air-gapped
install copies a populated cache and turns on offline mode. The deployment
guide covers placement and memory.
:::

## Work projects {: #work-projects}
<!-- doc: summary="How labeling names the project a turn or session worked on, from reported, observed or inferred evidence, and who sees it." keys="" keywords="work project repository workspace context topics git remote worktree session project selector unknown" access="" -->

Turn and session labels name the work project, independently of the
authorization project assigned to the API key. A work project is its
repository. A context has a name, an optional repository and workspace, and a
source:

- **Reported**: the client declared it in a header or request metadata.
- **Observed**: a harness environment announcement, or a Git remote in a tool
  result, named it.
- **Inferred**: the session label chose it because no evidence exists.

Turns carry only reported and observed context. What a turn or session was
about (the products, codebases, files or documents it concerned) is stored
separately as up to 5 or 8 **topics**. Topics never become a project: a
session comparing two gateways is about both and belongs to neither.
Inference never creates a repository or directory. Work context never assigns
an authorization project or grants access.

**Observed evidence.** Labeling reads the working-directory announcements of
common harnesses and their environment context from the protected request
body. A workspace must be an absolute or home-relative path; a mention in help
text or a tool result is not one. Directories under temporary trees and
per-chat scratch folders are not projects and are dropped, though a
repository seen there still counts. Git evidence comes from push
destinations, paired fetch remotes and `git remote get-url` results. Home
prefixes become `~` and remote credentials are removed. A label holds at most
16 contexts; names that differ only in case are one.

**Session projects.** The session label resolves directory-only contexts
against repository locations seen in other sessions of the same authorization
project, never another project's. A directory where Git evidence was seen
names that repository; a worktree inherits from an enclosing checkout when
every checkout under it names one repository; a directory named for exactly
one current repository names it. Ambiguity resolves nothing, and a resolved
context takes its repository's name, so worktrees read as one project. A
session with no evidence chooses from the authorization project's known
projects (at most 40 recent ones), or names a new one when none fits. That
list is part of the session digest, so a session labeled before the list
changed reads as stale until it is labeled again.

**Who sees it.** Repository names are work context. A reader without content
read is not offered the **Work repository** selector, repository panels,
columns or session badges, and a URL naming a repository is ignored. The
selector matches a combination exactly, so `alpha, beta` differs from
`alpha`; choose **Unknown** to inspect missing context. Request-based figures
and the Sessions list filter by the labeled serving turn. Badges with only a
name or directory say **repo unknown**: a directory name does not establish a
Git remote.

**Earlier labels.** Labels written before work context existed stay empty
until they are labeled again; upgrading starts no paid backfill. Work context
follows the label's retention. Topics, like keywords, follow it too and are
not part of the account export.

## Fingerprint generations {: #fingerprint-generations}
<!-- doc: summary="Which settings define a fingerprint generation, so fingerprints are only compared with like ones." keys="intel.bits intel.epsilon intel.projection_seed intel.sequence_length" keywords="generation bits epsilon privacy seed sequence length" access="configure_intelligence" -->

The model, its revision and four parameters form a fingerprint's
*generation*. Changing any of them starts a new generation beside the old
one. Generations are never compared; clusters re-form from the new one.

| Setting | Default | Notes |
|---|---|---|
| **Fingerprint width** (`intel.bits`) | 256 | a positive multiple of eight |
| **Fingerprint privacy parameter** (`intel.epsilon`) | 2.0 | lower adds more noise |
| **Fingerprint projection seed** (`intel.projection_seed`) | 84,202,608 | expert override |
| **Embedding token limit** (`intel.sequence_length`) | 512 | input is truncated here |

All four apply at the next restart.

## Classification rules {: #classification-rules}
<!-- doc: summary="Phrase rules and subagent spawn tools that decide a request's class and an agent's parent." keys="classify.phrases classify.spawn_tools classify.spawn_prompt_paths classify.skill_tools" keywords="classification phrase compaction utility subagent spawn tool brief harness skill workflow" access="configure_intelligence" -->

Every request settles with a class (`main`, `subagent`, `compaction`,
`utility` or one of ixway's own), which decides whether it joins its
conversation and whether labeling reads it. A key's role, an asserted agent
id, the endpoint and the request's shape come first. Phrase matching is last.

**Traffic classification rules** (`classify.phrases`) is a JSON object of
phrase lists by class. The default holds one compaction phrase. A non-empty
value replaces the whole default, so restate any phrase you want to keep.
Phrases match another vendor's prompt text, so they break when it changes.
Only the compaction list is read today.

**Subagent spawn tools** (`classify.spawn_tools`) names the tools a harness
calls to start a subagent. **Subagent brief paths**
(`classify.spawn_prompt_paths`) says where the child's brief sits in that
call's input. Defaults: `Agent`, `Task`, `delegate` and `spawn_agent`; `prompt` and
`tasks[].objective`. A value replaces the default list, and an empty list
means the default. These link a subagent to the call that started it.

**Skill tools** (`classify.skill_tools`) names the tools a harness calls to
load a skill, each as `Tool:path` to the skill's name in that call's input.
The default is `Skill:skill`. A value replaces it, and an empty list means
the default. A call reading a `skills/<name>/SKILL.md` file, a `Workflow`
call and a spawn call's `subagent_type` are recognized without
configuration. The tool calls view and the agents view show the name, and
Organization › Observe › Agents › Skills counts each skill's calls and tokens.

## Sessions {: #sessions}
<!-- doc: summary="The clocks and threshold that decide when a session continues, settles, or bridges a break." keys="sessions.settle_after_seconds sessions.identity_idle_boundary_seconds sessions.min_bridge_chars" keywords="session settle idle boundary bridge compaction identity quiet" access="configure_intelligence" -->

A session is reconstructed from content within a prefix chain. Across a
break (compaction, a toolset change, a subagent) it falls back to the key the
client asserted, or to a block of content both sides share.

| Setting | Default | Decides |
|---|---|---|
| **Identity idle boundary** (`sessions.identity_idle_boundary_seconds`) | 86,400 s (24 h) | after this gap, a request on the same asserted key opens a new session |
| **Content bridge minimum** (`sessions.min_bridge_chars`) | 200 characters | how large a shared block must be to bridge a break |
| **Session quiet period** (`sessions.settle_after_seconds`) | 1,800 s (30 min) | how long a session must be quiet to count as finished |

The boundary is long so a day of work stays one session. The quiet period is
short so summaries describe today's work. A settled session is
what the session tier labels; a resumed one costs one new label. A bridge
matches only earlier output blocks on the same key.

## Inference debt {: #inference-debt}
<!-- doc: summary="Recurring requests, what kind of replacement their runs support, their spend, and the declared downgrade hypotheses the report may show." keys="inference_debt.min_occurrences inference_debt.downgrade_rules" keywords="inference debt recurring work template script workflow duplicate harness downgrade" access="configure_intelligence" -->

The recurring-work report lists requests people make again and again. A
request recurs when turns open with the same text once numbers, paths,
ticket keys and quoted parts are set aside, in at least two sessions. It
needs captured content, not local intelligence.

Each recurring request is classified by what its runs did: the same tool
steps on different inputs with nothing written (a script), the same steps
around written content or a prose answer (a workflow with a model step),
the same steps on the same inputs (duplicate work), different steps each
time (model work), or a short reply inside a conversation (a follow-up).
Only the first three are shown as candidates for software. Prompts a coding
tool writes itself, such as status lines, compactions and recaps, are
listed apart as harness automation.

Spend covers every request that served those turns, priced at each
request's own time; an unpriced request is never counted as $0. It is what
the request cost, not a saving.

**Recurring-work minimum** (`inference_debt.min_occurrences`, defaults to 3)
hides a request seen fewer times.

**Model downgrade hypotheses** (`inference_debt.downgrade_rules`, defaults to
an empty list) declares cheaper models the report may suggest. A rule names a
source model (or `*`), optionally a backend, a target, and an evidence bar: a
minimum of labeled sessions (defaults to 5) and a minimum delivered rate
(defaults to 0.9). A suggestion appears only for model work or a workflow with a model step,
when detector-confirmed session outcomes meet the bar and both sides are
priced. Outcomes come from the
session tier, so without it no rule fires. The report calls no model.

## Query bounds {: #query-bounds}
<!-- doc: summary="Bounds on Data Explorer, the query API and Ask: on or off, widest window, row cap and statement timeout." keys="query.enabled query.max_window_days query.statement_timeout_ms query.row_cap" keywords="query explore api window rows timeout bounds" access="configure_intelligence" -->

The query surface is the read-only path behind Data Explorer, the admin query API
and Ask. It reads published views on its own read-only pool, never
content columns.

| Setting | Default | Effect |
|---|---|---|
| **Enable Explore and query API** (`query.enabled`) | on | off refuses every query, Ask's included |
| **Maximum query range** (`query.max_window_days`) | 90 days | a wider request is refused before it runs |
| **Maximum query rows** (`query.row_cap`) | 10,000 | a result cut here says so |
| **Query timeout** (`query.statement_timeout_ms`) | 10,000 ms | longer queries are cancelled; applies at the next restart |

Entities served wholly from rollups may span 400 days, or the maximum range
if larger. Whether summaries reach queries is
[query prose](data-and-privacy.md).
