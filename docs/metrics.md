# Metrics — `/metrics`, OTLP, and what the numbers mean

Platform usage measurements are separate from these operational gateway metrics.
Configure them under Data & Privacy; Account settings can exclude future activity.
The report counts participating page views, terminal workflow completion and
coarse duration buckets. It does not count distinct accounts or measure cohort
retention. See [Data & privacy](configure/data-and-privacy.md#platform-usage).

## Session token views

The Session viewer's Flame graph tab separates provider usage from content
attribution. **Uncached input** excludes cache reads and writes. The tile's
information button shows total input across all three input tiers.
**Output tokens** include reported reasoning. **Prompt cache** shows the
reported cache reads and writes and the percentage of input read from cache.
The percentage uses requests that reported both input and cache reads. Missing
meters show as unknown, and coverage is available in the tile's information
button. Recorded cost covers only the priced requests indicated beside it.

Tool Calls, Requests and Network start with five rows per page. Search and
Add filter apply within each table. The session's Requests table includes the
latest 200 matching settled requests and matching in-flight requests from
this node. Use **Open in Requests** to find older records. Use **Columns** to
show optional fields such as **Executed by**, which also appears when you
open a Network destination.

The conversation graph opens with placed attribution only. **Unplaced
attribution** remains visible alongside it, broken down by section and placement,
input/output direction, recorded request class and interruptions. Instructions,
tool definitions and responses absent from later input history can all lack a
conversation frame. Additional shares can remain even when matching content has
a frame. These categories describe stored metadata, not proof of waste.

**Include unplaced tokens** adds that remainder to the graph and its Largest
frames table. Toggling recomputes widths and totals; percentages refer to the
displayed subtree. Filters restrict the usage cards and attribution breakdown
together. The toggle does not change provider usage, recorded cost, the Billed
tab or Composition. Input attribution and replay diagnostics remain under
Reconciliation: their difference is not cached input or a dollar cost, and can
include attribution gaps.

## Agents

**Organization › Observe › Agents** groups the pages about what the
organization's agents carry, call and reach. **Composition** opens first, with
**Skills**, **MCP servers**, **Network**, **Applications** and **Bill of
materials** as tabs beside it. The tabs keep the window and any shared filters. `/agents` opens
Composition. The old addresses (`/composition`, `/mcp-servers/...`,
`/network/...`) redirect to their `/agents/...` pages with the query string
intact. These are aggregate pages: they need organization-wide aggregate read
on every active project, and person and unit filters appear only for readers
with people access.

## Skills

**Organization › Observe › Agents › Skills** lists the skills agents loaded in
the window. It reads what derivation already stores, and nothing extra is
captured. A skill is recognized from Claude Code's `Skill` tool (or another
tool named in `classify.skill_tools`), from a call that reads
`skills/<name>/SKILL.md` (Codex and other file-based harnesses), from a typed
slash command that injected the skill's text, and from the
`Base directory for this skill:` header of injected skill text. A skill loaded
any other way is not seen, so an empty page does not mean no skill ran.

An activation is one start of a skill, counted from either:

- a call that loaded it (the `Skill` tool, a skill tool from
  `classify.skill_tools`, or a read of its `SKILL.md`), or
- a typed slash command whose user message carries both the command record
  (`<command-name>`) and the skill's injected text. It is named by the
  command, so a plugin skill keeps its `plugin:skill` namespace.

A slash start that also made a `Skill` call in the same turn, or whose text
arrived as a `Skill` call's result, counts once, as the call. A built-in
command such as `/clear` or `/model` injects no skill text and never counts.
Injected text with neither a command record nor a loading call is **Skill
text** but not an activation.

| Column | What it counts |
|---|---|
| Activations | Starts of the skill: loading calls plus slash-command starts |
| Tool calls | Calls under the skill: the loading calls, the calls after an activation in the same turn, and calls in a subagent spawned under it. A slash start is not a tool call |
| Error rate | Tool calls under the skill whose result was an error, over its tool calls |
| Sessions, People | Distinct sessions and people with an activation or a tool call under the skill |
| Estimated spend | **Tokens under**, priced at each request's recorded tier rates. Tokens without a recorded price show as unpriced, never $0 |
| Tokens under | Attributed tokens of the skill's injected text plus the tool-call blocks that ran under it, as in Composition's skill split |

A skill's own page adds **Skill text** (the part of **Tokens under** that was
the skill's own instructions) and **Activation spend** (an estimate for the
loading calls, their results and the injected text; a slash start has no call,
so only its text). Injected text is named the way its start is, so a plugin
skill's text and calls share one row.

The model's own reasoning and replies cannot be separated by skill, so
**Tokens under** understates what a skill cost, and **Activation spend** is not
an invoice. Calls are placed by the request that first carried them, and a
slash start by the request that first carried its message, so window, key,
model, person and unit filters narrow them as they narrow requests. Rows name
skills, never people.

## MCP servers

**Organization › Observe › Agents › MCP servers** lists the MCP servers agents called or
carried in the window. The session viewer's **MCP servers** panel shows the same
reading for one session, and its Tool calls table marks each call as MCP,
built-in, MCP helper or application function. Both read tool names as
harnesses spell them:

| Harness | MCP tool name |
|---|---|
| Claude Code, Codex | `mcp__<server>__<tool>` (Codex's namespace is joined) |
| Cursor, Gemini CLI, VS Code Copilot | `mcp_<server>_<tool>` |
| Roo Code | `mcp--<server>--<tool>` |
| Cline | `use_mcp_tool` (the server is in the arguments, so it is not named) |
| OpenCode | `<server>_<tool>`, inferred outside its built-ins |

A client-side server is a name, not an identity. Two people's `github` servers
are one row even if one runs a local binary and the other a hosted endpoint.

A server a request **declared to its provider** is different. These are an
Anthropic Messages `mcp_servers` entry and an OpenAI Responses `mcp` tool. Its
row says **Declared to Anthropic** or **Declared to OpenAI**, and its origin
(scheme, host and port) appears under Transport. Such a server never shares a
row with a client-side server of the same name. The row is keyed by:

- provider, origin and name for a URL server;
- provider and connector id for an OpenAI connector;
- provider and name for an OpenAI tunnel.

One origin serving several names stays several rows. A provider-executed
call joins the declaration with its name on the request that carried it. Calls
from before declarations were recorded read **Run by Anthropic** (or OpenAI)
with no origin.

Declared is not connected. A declaration is what the request asked for. Only
the provider's own `mcp_tool_use` / `mcp_call` calls show the server was
reached, so a declared row with no calls says **no provider call seen**. A
declaration keeps no token, header, tunnel id, description, path or query
([ADR-0296](adr/architecture-decisions.md#adr-0296)).
Private traffic records its declarations too. A request translated to another
provider's API declares nothing, because that provider never received the
field.

**Transport** is usually **Unknown**: whether a client-side server runs over
stdio or HTTP is harness configuration that never reaches the gateway. It reads
**Remote** for provider-executed calls (Anthropic MCP connector, OpenAI
Responses `mcp` tools) and vendor connectors (`claude.ai` connectors, ChatGPT
apps in Codex). It reads **Local** for Claude Code's IDE bridge.

Codex's telemetry says more. When its `[otel]` logs reach the gateway, each MCP
call's report names `stdio` or the configured URL's origin (scheme, host and
port; never a path, query or credentials). A server's page then lists those
under **Reported by Codex**, such as **https://mcp.example.com** or **local
process (stdio)**, with how many reported calls each covered. That count is
only the calls Codex reported and Ixway matched, not the server's total. The
calls it did not cover keep the line **Inferred from tool names**.

Calls are placed by the request that first carried them, so window, key, person
and unit filters narrow them as they narrow requests. The list counts people and
names none. **Definition tokens** are the attributed input spent carrying a server's
tool schemas, whether or not anything was called. Zed and Goose name MCP tools
without a recognizable prefix, so their calls read as built-ins. Codex MCP calls
stored before namespace joining keep their bare names until reingest.

Codex in code mode sends one `exec` tool whose program calls other tools,
MCP tools included. Both views count the program's calls, not the `exec`
that carried them. The session's Tool calls table and replay name that call by
its program's first call (`ixway_demo · query`), with "via exec" and a count of
any further calls beside it. Status, size and round trip remain the `exec`'s:
the program's calls share one result. Codex keeps MCP definitions inside the
`exec` sandbox: the model reads them only by printing `ALL_TOOLS` in a program,
and a tool-search harness loads them on request. A server called with no
definition ever sent reads **on demand** rather than 0 definition tokens; what
the model read about it is in the discovering program's result tokens.
Programs stored before nested-call extraction were never scanned and still read
as one `exec`.

Each server opens a page of its own (`/agents/mcp-servers/<server>`, same filter):

| Section | What it shows |
|---|---|
| MCP details | Kind; **Connections**, one line per source (declared to a provider, reported by Codex, inferred from tool names) with its origin or connector, loopback/private/public scope, whether credentials were sent, and the requests and provider calls behind it; whether definitions were sent or loaded on demand; harnesses; the exact names on the wire; first and last call |
| Same name, reached another way | The other rows with this server's name, such as a client's `github` beside the one Anthropic reached |
| Tools | Calls, errors, sessions, definition tokens, result tokens (first send), per call, and carried tokens (every request that re-sent the result). A code-mode program's one result is split evenly across its calls |
| Endpoints | Hosts in URLs passed to the server's own browser or fetch tools |
| People, Sessions | Who called it and where, named only for a reader with people access; others see counts |

A client-side server's command, URL and credentials are harness configuration
and never reach the gateway, so the page states none of them. A
provider-reached server's address is `/agents/mcp-servers/~<provider>-<id>`. A
client-side server keeps its name as its address, so saved links still open it.
An old link whose calls all turned out to be provider-reached links on to them.

## Network

**Organization › Observe › Agents › Network** lists the hosts agents reached through their
tools in the window. The session viewer's **Network** panel shows the same
reading for one session. A destination comes from the call's own arguments:

| Category | Read from |
|---|---|
| Web fetch | Claude Code `WebFetch`, OpenCode `webfetch`, Gemini CLI `web_fetch` (URLs in its prompt), Copilot `fetch_webpage`, MCP fetch tools, Anthropic `web_fetch` server tool |
| Web search | Claude Code `WebSearch`, Codex hosted web search (`web_search_call`; pages it opens or searches within are named), Gemini CLI `google_web_search`, OpenCode `websearch`, Anthropic `web_search` server tool (no host) |
| HTTP client | `curl`, `wget`, HTTPie/`xh`, PowerShell `Invoke-WebRequest` |
| Remote shell, File transfer | `ssh`, `mosh`; `scp`, `sftp`, `rsync` (`user@host`, ports, jump hosts) |
| Version control | `git clone/fetch/pull/push` (any remote spelling), `gh`, `glab` |
| Package and container registries | `npm`, `pnpm`, `yarn`, `pip`, `uv`, `cargo`, `go`, `mix deps.get`, `brew`, …; `docker`/`podman pull/push/login` |
| Cloud CLI, Database, Network probe | `kubectl`, `aws`, `gcloud`, `terraform`, …; `psql`, `mysql`, `redis-cli`, `mongosh`; `ping`, `nc`, `dig`, … |
| Browser | `browser_action` launches, MCP browser navigation (Playwright, Chrome DevTools, Claude in Chrome) |

A destination stores only the **host**, with an explicit port and scheme,
never a path, query string, credential in a URL or header, with or without
content retention. A web search's query and a fetch's masked URL are kept
apart from it as text, like labels, while capture or ephemeral analysis is on
([data and privacy](configure/data-and-privacy.md#capture-off)). **Scope** reads a host as This machine
(`localhost`, loopback addresses), Private network (RFC 1918, link-local,
`.internal`/`.local`-style and single-label names) or Public.

**Executed by** says whose machine connected: the agent's (shell commands,
`WebFetch`), the provider's (server tools, Codex's hosted search, Claude Code
`WebSearch`, Gemini's search and URL context), or an MCP server's. **Confidence** is Exact for a
structured field, Parsed for a shell command, Implied for a program's
conventional host (`npm install` reaches `registry.npmjs.org` unless a mirror
is configured; `kubectl` reaches a cluster the command does not name) and
Dynamic for a destination built from variables (`curl "$URL"`). Implied and
dynamic calls without a host are counted by category, not as hosts.

A destination is an attempt the call stated, not a connection the gateway saw.
Not seen: scripts and builds that reach the network internally (`python
sync.py`, `make`, `npm test`), inline programs (`python -c`), an MCP server's
own requests (remote MCP servers are on the MCP servers page), and the result
URLs of provider searches. A destination never holds a search query or an in-page pattern. Calls stored before this reading gain
destinations when their history is sent again on a later day. A Codex session
that had searched before the upgrade is re-threaded once by content on its next
request; its messages and session are kept.

Each host opens a page of its own (`/agents/network/hosts/<host>`), and so does each
category (`/agents/network/categories/<category>`), under the same filter:

| Section | What it shows |
|---|---|
| At a glance | Scope, categories, ports and schemes, who executed, harnesses, programs, first and last call |
| Hosts (category only) | The category's named hosts, then the calls that named none: where a provider's searches and run-time URLs are listed |
| How it was reached | One row per tool, program, executor, port and confidence; an MCP tool opens its server's page |
| People, Sessions | Who made the calls and where, named only for a reader with people access; others see counts |

Every count is of distinct calls, as on the list.

## Bill of materials

**Organization › Observe › Agents › Bill of materials** lists what the
organization's AI traffic used in the window, as one inventory: the models
Ixway dispatched to and the backends behind them, the harnesses and
applications that sent the traffic, and the subagents, tools, MCP servers,
skills, system prompts and network destinations it carried. Nothing extra is
captured. Each kind is the reading the other Agents tabs make under the same
filter, so the counts agree with them. The filter offers the other Agents
tabs' dimensions plus backend, project and harness, and each narrows every
kind and the export alike. Person, unit, project and harness are shown in the
bar; key, model and backend are under **Advanced filters**. A tab to another
Agents page carries the dimensions that page reads (Composition reads project
and harness; the others leave them behind), and a row's drill carries the
bill's filter. Harness is that of the session a request was derived into, so the
newest traffic, not yet derived, is outside every harness until derivation
reaches it.

**Model** is named for the model Ixway **dispatched** to (`resolved_model` on
the backend), so bills stay comparable however providers answer. The requested
names that resolved to it stay with the component, so aliases are visible.
What the providers' responses named is a separate, **provider-reported** fact:
each distinct id with its request count, and the model's requests counted by
where their answer came from (a response that named a model, a kept capture
read later, a response that named none, translation, the semantic cache, an
unreadable response, no provider response, or not recorded because the row
predates the record). When exactly one id was reported in the window it is the
model's version; with several, the version stays `—` and the list is the fact.
Nothing is filled in from the dispatched name, and a reported id that only
echoes it (a local engine answering with the tag it was sent) gives way to the
revision the operator declared in the model profile.

A model and its backend also carry what the ledger measured of them in the
window: the 50th and 95th percentile of upstream time to first byte and of
upstream duration (from when Ixway started the upstream call), with how many
requests were timed, and their requests by outcome (ok, failed, refused,
cancelled). Availability is ok over ok plus failed: a cancellation or a policy
refusal says nothing about the provider. A timing no request recorded is
unknown, never zero. The catalogue adds a model's deprecation and retirement
dates and a task (text generation, embedding, rerank, image or speech
generation, transcription) only where its own data says so.

A self-hosted backend (a local one, or an Ollama, vLLM, SGLang, llama.cpp or
TensorRT-LLM engine) names no supplier: its engine is listed as a fact, and
the supplier is an unknown for the operator to declare. A local model's
producer is the owner of the Hugging Face repository its profile's
`source_ref` names.

On the page, each model row's Version cell says how many of its requests in the
window carry a provider answer, for example **4 of 5 requests
provider-reported** (a response or a kept capture named a model). Its (i) lists
the provider-reported ids with their request counts, the requests by source,
and where the version came from. A model whose coverage the bill does not hold
shows **Provider-reported: —**; a model none of whose requests carry an answer
shows **0 of** its requests, because that count is known. The exports carry
the same facts as data, below.

Each row's kind has an (i) listing its other facts in words, each with how
the bill knows it (observed, configured, catalogue or inferred): a model's
producer, backend, requested names, task, catalogue dates and limits,
profile, model card and engine facts; a backend's engine, location,
endpoint, region and credential kind; a server's declaration, addresses and
auth; a tool's source and who ran it; a destination's scope and ports. A
model's and a backend's upstream timings read as **Upstream TTFT** and
**Upstream duration**, each `p50 · p95` with the requests timed, beside
**Availability** (one decimal) and the requests by outcome. An MCP server
declared to a provider also says so under its kind. A few facts are written
only to the files because the page shows them another way or they are
bookkeeping: the name and version sources, the provider-report data (the
Version cell's (i)), a client's type (the Kind column), a backend's provider
and deployment revision (the Supplier and Version columns), the catalogue's
reference, name, update date, documentation link and deprecated and retired
flags (its dates are shown), the engine template digest and observation time,
the producer rule, a server's declared scopes (its address scope is shown),
the fingerprint scheme and whether a model was asked by alias.

| Column | What it shows |
|---|---|
| Name, Kind | The component and what it is. A client is a harness or an application. Each row opens the page that holds it: a model or backend opens Spend narrowed to it, a tool its Composition focus, an MCP server its page, a skill its page under Skills, a destination its Network page |
| Version | A release the client asserted, a harness version from a recognized user agent, the model id a provider reported when it reported exactly one (unless it only echoes the dispatched name and the profile declares a revision), or else a local model's profile revision. A model row adds its provider-reported coverage below, with the ids, counts and sources behind its (i), which also says where the version came from. `—` where none is known |
| Supplier | Who hosts or provides it, with its basis below: a hosted backend's provider, or for a tool only a provider ran, that provider. `—` for a self-hosted backend and its models |
| Basis | How the bill knows the component: Observed (read from traffic), Configured (gateway settings Ixway acts on), Catalogue (the bundled model catalogue), Inferred (a stated rule, such as a tool's source from its name) or Declared (the operator's statement about a third party, which Ixway neither uses nor checks). A confidence such as client asserted or inferred follows |
| Use | Requests for models, services and clients; calls for subagents, tools, servers, skills and destinations. **Offered, not called** marks a tool whose definition was sent but never called in the window |
| Tokens | Definition tokens for tools and servers, tokens under a skill or subagent, otherwise input plus output tokens |
| Spend | Recorded spend; unpriced requests or tokens are counted below it, and unknown spend shows `—`, never $0 |
| First seen, Last seen | The earliest and latest request in the window that carried it |

**Configured** facts are the gateway topology as it is now, not as it was when
a request ran: a backend reconfigured since then reports its current
provider, endpoint and region. A backend no longer configured keeps only what
its ledger rows say.

The default view leaves out tools that were offered and never called, so a
harness that declares ninety tools does not bury the ten it used. Their own
view lists them. System-prompt fingerprints are hashes of Ixway's canonical
system-section form, never text, and only a reader with organization content
access sees them listed. Anyone else sees their count. A fingerprint carried by
traffic on a key or project in privacy mode is withheld. No person appears on
the page or in an export.

An MCP server a request declared to a provider (Anthropic `mcp_servers`, a
Responses `mcp` tool) carries what was declared: its origin, transport,
connector id and auth mode, and whether the provider called it ("declared,
provider call seen" or "declared, no provider call seen"). A declaration is
what the provider was told, not proof it connected. Each tool says who ran
its calls: the provider (a use block the provider wrote, such as a hosted web
search or an MCP connector call), the MCP server, or the agent that sent the
request.

A harness carries a package identifier from Ixway's harness identity map
(`Ixway.Observe.HarnessIdentity`): its package URL per distribution channel
(npm, PyPI, Hex, Homebrew or a VS Code extension), the CPE vendor and product
where NVD uses one, and its producer, with basis catalogue. The identifier is
for matching the harness against published advisories in tools such as
Dependency-Track or OSV-Scanner. A package URL carries a version only for the
channel whose numbering the harness's user agent carries (Claude Code's npm
release, Roo Code's extension release), and a CPE only when NVD numbers it the
same way; otherwise both are unversioned, never guessed. The licence, homepage
and latest version are left to the consumer, which resolves them from the
identifier. A harness the map does not name keeps its `identifier` unknown.

**Ixway itself** is a component, `gateway:ixway` (kind Gateway), in every bill
with requests: the version of the node that assembled the bill (during a
rolling upgrade, not necessarily the one that carried a request), its
AGPL-3.0-only licence, its repository and the commit its image was built from
(`IXWAY_SOURCE_REVISION`, set from the image's `REVISION` build argument and
accepted only as a commit hash; otherwise `source_revision` is unknown). Each
client `uses` it and it `dispatches_to` each backend. Its facts are the
controls it applied, as of the bill's date, from the settings and code that
enforce them: caller authentication, client credential passthrough, model
eligibility, budgets and rate limits (approximate preflight estimates, never a
hard ceiling), privacy mode, raw capture, what it keeps and for how long,
credential redaction, the ledger's hash chain, export auditing, host
withholding and its own use of traffic. Per-key controls count the keys that
carried the filtered traffic; a bill narrowed to one person or key says
"narrowed to one person or key; per-key controls not summarised" instead. Its
software bill of materials is marked not recorded: the bill can't tell which
image digest is running. Published release images carry their own SBOM
attestation ([verify a release](releasing.md#verify-a-release)). In CycloneDX it is a
service with no endpoint and one `data` entry per storage tier it keeps
(`ledger_metadata`, and `stored_blocks` and `raw_bodies` while capture is on),
`flow: inbound`, the tier as `classification` and its retention in the entry's
`name` (a CycloneDX data flow has no description).

**Declarations** (Settings › Data & Privacy › Bill of materials, ADR-0297)
add what traffic cannot show, each with the basis Declared and, where given,
its evidence (`ixway:fact:<k>:evidence`, `:as_of`, `:stale`, `:conflict`):
the organization that answers for the bill, the subject system, the default
sharing marking, an application's supplier and licence, and per backend
`declared_region`, `data_retention` (and `data_retention_days`),
`training_use` (and `training_use_note`), `data_classification`,
`declared_supplier` and `supplier_terms`; a model's `licence` is its
per-model override, else its backend's terms. A declared field answers its
unknown. Evidence over a year before the bill reads "Declared <date> (over a
year ago)" and still answers. A declared region the configuration contradicts,
or a declaration bound to a provider or endpoint the backend no longer has,
keeps both values and lists `declaration_conflict` ("Declaration disagrees
with configuration"). The page's **About this bill** shows the author, subject
and default marking, with **Edit declarations** for readers who may manage
Data & Privacy.

**Definition hashes** (ADR-0298) name each tool and skill definition the
period carried. A tool lists `definition_hashes` (each block hash with the
requests that carried it, scheme `ixway-block-v1-sha256`) and
`definitions_distinct`; its row says "2 definitions" when it changed
underneath you. They are read through each request's logical input, so a
request stored as a suffix of an earlier one still yields them, from at most
2,000 distinct tool sets per bill (the rest are counted in
`ixway:totals:tool_definitions:fingerprints_unread` and noted on the page). A
skill lists `body_hashes` (scheme `ixway-skill-body-v1-sha256`):
SHA-256 of its body with the directory line dropped and the directory replaced
by `<skill-dir>`, so no home path is ever in it, and the raw block and text
hashes are never emitted; `bodies_unhashed` counts bodies whose text was not
kept. Every reader sees them, every export carries them, and privacy mode does
not withhold them. They are properties, never a version or a native hash.

**Limits of the bill** lists every field a bill of materials would
carry that this one leaves blank, with the reason: not visible to a gateway
(training data, a hosted model's weights, an MCP server's version, the model
behind a translated response, a hosted model's package identifier), not
recorded yet (a provider-reported model id on rows that predate the record, a
harness version, a skill's version, upstream timings), needs an operator
declaration (licence, hosting region, retention and training terms, a
self-hosted backend's supplier, an application's maker, the bill's author and
subject, a backend's data classification), not in the model catalogue, not
attributed (held, but not tied to this component, such as the harness that
sent an offered tool's definition), no use observed (only a call would show
it), not supported (Ixway does not record it, such as a signature, the licence
of a harness, or Ixway's own software bill of materials, which a published
image carries as an attestation: see
[verify a release](releasing.md#verify-a-release)), or a declaration that
disagrees with the configuration (both values kept). A list Ixway has no value for
is an unknown, never an empty list. Unknown is never written as zero or as
complete.

A reader who may export aggregates has an **Export** control beside the
heading. It opens a chooser: the file (CycloneDX 1.7 JSON by default, or one
of the three CSV tables), **Include private host names** (off by default),
and **Download**, which saves the file and leaves the page as it was. Every
file is the whole filtered bill, whichever kind the table shows:

| Export | Contents |
|---|---|
| CycloneDX | A CycloneDX 1.7 JSON document (`.cdx.json`): models as `machine-learning-model` components, backends, remote MCP servers and destinations as services, `dependencies` from the relationships, `compositions` marked incomplete, and every Ixway fact, basis, evidence count and unknown as an `ixway:` property. A model's provider-reported ids and its requests by source are the `ixway:fact:provider_reported_models` and `ixway:fact:provider_report_coverage` properties, each a JSON object of request counts. A prompt's fingerprint is a property, not a native hash, because nobody holding the prompt text could reproduce it. A local Ollama model's hash is its manifest digest, and a property says so. An MCP server's endpoints are the origins its harness reported and those declared to a provider; `authenticated` follows the declared auth mode. `x-trust-boundary` is true for a public address and false for a loopback or private one, for MCP servers and destinations alike, and absent when the scope is unknown. A model's identity evidence has confidence 1 because its name is defined as the model Ixway dispatched to, and `ixway:identity:confidence_rule` says so; a client carries its technique and method as `ixway:identity:` properties and no number. The metadata says whether internal hosts were withheld (`ixway:internal_hosts`) |
| Components CSV | One row per component, every kind: kind, client type, id, name, name source (`dispatched` for a model), version and version source (`provider_reported` or `operator_profile`), supplier and producer with their bases, basis, confidence, use (`called` or `offered_only` for tools), unit, count, errors, pending, sessions, input, output and other tokens, spend, unpriced count and unit, first and last seen, package URL, and for a model the provider-reported ids (`provider_reported_models`) and the requests by source (`provider_report_coverage`, keyed `response`, `capture`, `absent`, `translated`, `semantic_cache`, `no_response`, `unreadable` and `not_recorded`), each as a JSON object of request counts. The last column, `facts`, holds every other fact as a JSON object keyed by fact, each `{"basis", "value"}`, then `evidence` (`ref`, `as_of`), `stale` and `conflict` where a declared fact has them, the same facts the CycloneDX properties carry |
| Unknowns CSV | One row per field the bill cannot assert: subject id, kind and name, field, reason and detail. A host the file withholds is listed with the reason `withheld_from_export`, so it is not mistaken for one Ixway does not know |
| Relationships CSV | One row per edge: from, type and to, as ids and names. `hosted_on` (model → backend), `provided_by` (tool → MCP server), `uses` (client → Ixway, model, tool, skill, subagent type or system prompt; subagent type → model or tool; skill → tool), `dispatches_to` (Ixway → backend), `reaches` (tool → destination), `sent_to` (system prompt → model) and `declares` (application → a tool its requests defined). An edge whose two ends are not both in the bill is not drawn |

The chooser's **Sharing marking** (`tlp=CLEAR|GREEN|AMBER|AMBER_AND_STRICT|RED`)
marks the file; it starts at the declared default, else AMBER, and a file never
leaves unmarked. CycloneDX writes it as `metadata.distributionConstraints.tlp`,
every file carries it in the `x-ixway-tlp` header (a CSV keeps its column
header as its first line), and the audit records it. With an organization
declared, the CycloneDX `metadata.manufacturer` (`ixway:org`),
`metadata.supplier`, the subject's manufacturer and `citations[]` (one per
native field a declaration filled, attributed to `ixway:org`) are written;
`metadata.authors` never is. A declared subject becomes `metadata.component`,
its intended use `ixway:subject:intended_use`. A refused download (permission
withdrawn, a value the export does not take) is reported on the page.

Every file carries its period in its name and in the `x-ixway-period-from`
and `x-ixway-period-to` headers, and the page's filter in `x-ixway-filter`
with any person's value redacted. Fingerprints leave only when the reader
also holds `export_content`.

Every file withholds loopback and private hosts by default: a self-hosted
backend's endpoint, an MCP server's reported or declared origin and a network
destination become a placeholder that keeps the scope
(`urn:ixway:withheld-host:private`, or a destination named `private host
(withheld)`), so the file still shows that an internal endpoint exists. An id
built from one becomes `…:withheld-<scope>-<16 hex>`, a keyed digest under a
key derived from this installation's `secret_key_base`: the same host keeps
its id from one export to the next, so two files can be compared, and nobody
holding only the files can confirm a guessed hostname. Ids differ between
installations and change if `secret_key_base` is rotated.

Free text an operator or client supplied is read the same way: a model
profile's `source_ref` or revision, a model card's `evidence_ref`, a
backend's deployment revision, a requested model, an application's name,
release or environment, a declared MCP server's name or connector id, and
every other fact, name or version. A value holding a URL whose host is
loopback or private becomes the same placeholder, is listed under its own
field as `withheld_from_export`, and counts in the document's
`ixway:internal_hosts:withheld_components`; an id built from it is renamed
as above. A value with no URL, or only public ones, is unchanged; a bare
hostname without a scheme is not recognised.

**Include private host names** in the chooser (`internal_hosts=include` on
the export URL) keeps the names. The page always shows them. Any other value
of `internal_hosts`, `format`, `table` or the chooser's `file` is refused
(422).

## Maintainer aggregate receiver

There is no default receiver. An explicitly configured HTTPS endpoint receives
`POST` JSON with `schema_version: 1`, `release`, `coverage: "thresholded_cells"`,
`minimum_events`, and up to 100 `points`. Each point has a random aggregate `id`,
UTC `day`, finite `feature`, `outcome`, `duration_bucket` and absolute `count`.
The point ID identifies an aggregate counter, never an account or installation.
Optional receiver credentials come from the encrypted vault.

Upsert points by ID and retain the greatest absolute count received for each
point (for example, `GREATEST(stored_count, incoming_count)`). A delayed snapshot
must never lower a newer count. Honor `Idempotency-Key`:
unknown HTTP delivery can repeat the identical snapshot. Acknowledgement is any
2xx response; failures leave the snapshot eligible for a later bounded send.
Late flushes may increase a previously acknowledged counter, producing a newer
absolute snapshot for the same point. Suppressed or absent counters are unknown,
not zero. Do not calculate complete-population rates from thresholded outcomes.
The transient Plausible queue uses best-effort individual event delivery without
retries, and checks Plausible's dropped-event header even on HTTP 202.

Metric names and defaults are the ones in `Ixway.Metrics`; the module is the
authority if this guidance diverges from it.
The decision behind all of this is
[ADR-0019](adr/architecture-decisions.md#adr-0019).

## SQL and background-work service rate

Existing Ecto and Oban telemetry also feeds the bounded node-local registry.
`ixway_sql_seconds{pool,stage}` separates primary/query pools and queue/query/total
latency distributions. Total includes the component intervals; do not add them.
`ixway_sql_queries_total{pool,outcome}` separates successful, failed and unknown
results. Missing or invalid timings increment `ixway_sql_seconds_missing_total`
and never become zero-duration observations. This includes all queries through
these pools, not just gateway work.

`ixway_jobs_finished_total{queue,worker,outcome}` counts **execution attempts**.
A snooze, cancellation or exception is not successful durable work. Derive,
Tokenize and Repin have separate worker classes; other workers and unknown queue
names collapse to `other`. `ixway_job_seconds{queue,worker,stage}` reports execution
and queue wait distributions. Missing timings have a separate
`ixway_job_seconds_missing_total` counter. No job arguments, IDs, SQL text,
parameters, exceptions or captured content enter these metrics.

For settlement work, `ixway_derive_enqueued_total{mode,unit}` counts
turns and jobs before worker retries. Compare the `turn` and `job` rates
to see grouping actually applied. `ixway_derive_claims_contended_total`
counts attempts that yielded to a worker already deriving the same request.
Watch request-level freshness when judging either optimization.
`ixway_derive_stage_seconds{stage}` measures time spent loading logical inputs,
finding and preparing predecessors, committing identity, accreting, applying
findings and scheduling or anchoring follow-up work. Preparing a predecessor
can recursively run its stages. The histogram stages can overlap and their
sum can exceed an Oban attempt's wall time.
The optional batch reader's `ixway_derive_input_batch_total{unit}` measures
logical reads and physical queries by node. Compare those rates with the
input stage's wall time, which includes waiting for the local reader.

Compare successful Derive attempts/second with durable request arrivals and
queue depth/oldest age over the **same** window. Low CPU with increasing queue
age can mean a worker or SQL service-rate limit; it does not prove headroom.
Success counters alone do not prove all requests were derived, because retries,
maintenance and duplicate jobs exist. These are node-local feeds: sum rates
across nodes, account for resets, and do not sum a database-wide backlog sampled
by every node. Scraping reads the registry only; it performs no database query
and attaches no new event to the gateway hot path. The existing series cap and
`ixway_metrics_dropped_series_total` apply. A missing series is unknown.

## Development LiveDashboard

In development, `/dev/dashboard/metrics` includes Phoenix, Ecto and VM charts
and an **Ixway** tab. Ixway samples this node's existing in-memory metrics
every ten seconds: settled and streamed requests, shed/refused requests,
ledger rows, input/output tokens, priced spend and unpriced requests. Counters
are cumulative since node boot, not rates. Priced spend excludes unknown costs;
the unpriced counter stays separate.

Latency charts show cumulative weighted means in milliseconds, not percentiles.
Added TTFT includes client body reading. Relay uses total relay time divided
by total chunks, including client backpressure. An unmeasured latency has no
datapoint; it is never displayed as a zero observation.

Charts load the most recent 100 datapoints per metric across all labels,
collected from reporter startup even before a browser opens the page. History
is node-local, bounded in memory and cleared on reporter restart. The page
fetches one bounded snapshot from its selected node; an unavailable peer
reporter yields no history instead of substituting another node's data. Sampling
does not query PostgreSQL or emit additional events on gateway requests.
The history reporter and Ixway sampler run only with development routes;
production routing and dashboard access are unchanged. Use Prometheus or OTLP
for persistent monitoring.

The implementation follows Phoenix's [metrics](https://phoenix-live-dashboard.hexdocs.pm/metrics.html)
and [metrics history](https://phoenix-live-dashboard.hexdocs.pm/metrics_history.html)
contracts. [ADR-0199](adr/architecture-decisions.md#adr-0199)
records the sampling and retention boundary.

## Turning it on

`/metrics` is **on by default** from source and native installs, and **off in the
container image**, which sets `IXWAY_METRICS_ENABLED=false`; set it to `true`
in the container environment to turn it on. With no scrape token configured it serves
only peers on loopback or a private range (RFC1918, RFC4193, link-local) and
answers 404 to anything else — the right default for a Kubernetes or homelab
scrape. A request that carries `Forwarded`, `X-Forwarded-For` or `X-Real-IP`
headers has been through a proxy and is also answered 404 without a token (the first
refusal per boot is logged as a warning). `X-Forwarded-Proto`, `-Host` and `-Port`
are ignored, since sidecars add them to direct scrapes.
A proxy that sets none of those headers cannot be told from a direct peer, so
behind any reverse proxy set a token; Ixway logs a boot warning when the
host looks public and no token is set.

```
IXWAY_METRICS_ENABLED=true             # false removes the endpoint entirely
IXWAY_METRICS_SCRAPE_TOKEN=…           # required behind a reverse proxy
```

With a token set, the private-range fallback is off: a scrape must present
`Authorization: Bearer <token>` from anywhere, and a wrong one is a 401 so a
misconfigured scrape is diagnosable.

Both Prometheus text 0.0.4 and OpenMetrics 1.0.0 are served, chosen from the
`Accept` header. A plain `curl` gets Prometheus text. OpenMetrics emits a
`UNIT` line when the unit is a suffix of the family name. The published
`ixway_gateway_relay_seconds_per_chunk` family keeps its name and seconds
values. Its unit is available through OTLP.

```yaml
# prometheus.yml
scrape_configs:
  - job_name: ixway
    static_configs: [{targets: ["ixway:4000"]}]
    authorization: {credentials: "…"}      # only if a token is set
```

OTLP push is off unless an endpoint is set:

```
OTEL_EXPORTER_OTLP_ENDPOINT=http://collector:4318   # or IXWAY_OTLP_ENDPOINT
OTEL_SERVICE_NAME=ixway
IXWAY_OTLP_INTERVAL_MS=15000
```

This exporter sends metrics. [Execution trace export](execution-observability.md#7-optional-secondary-otlp-export)
is a separate, opt-in lane with its own configuration and content policy.

## Gateway overhead measurements

These expose server-side intervals separately from provider latency. Their
names and measurement boundaries are compatibility contracts, not comparative
claims about other gateways.

| Metric | What it is |
|---|---|
| `ixway_gateway_added_ttft_seconds` | Histogram. Request arrival → upstream dispatch. [ADR-0014](adr/architecture-decisions.md#adr-0014)'s metric 1, on your traffic. |
| `ixway_gateway_relay_seconds_total` ÷ `ixway_gateway_relay_chunks_total` | The exact mean per-chunk relay cost. ADR-0014's metric 2. |
| `ixway_gateway_relay_seconds_per_chunk` | Histogram of the same quantity, one observation per response. |

Both are labelled `egress_path` — `passthrough` or `req_llm` — so translation
overhead cannot hide behind passthrough's.

```promql
histogram_quantile(0.99, sum by (le, egress_path) (rate(ixway_gateway_added_ttft_seconds_bucket[5m])))

rate(ixway_gateway_relay_seconds_total[5m]) / rate(ixway_gateway_relay_chunks_total[5m])
```

### Read the caveats, they are not decorative

- **Added TTFT includes reading the client's request body.** A client
  uploading a megabyte over a slow link inflates it. This metric does not
  separate upload time from other pre-dispatch work. The benchmark subtracts
  client-observed direct/proxied percentiles on loopback; locality does not
  remove body reads from a measurement. See [the method](performance.md).
- **Per-chunk relay includes client backpressure.** `Plug.Conn.chunk/2` is
  synchronous to the client socket on purpose — that is what gives the relay
  end-to-end backpressure — so a slow reader inflates this.
- **`_per_chunk` quantiles rank responses, not chunks.** Each observation is
  one response's mean. For a true fleet mean use the counter pair.

## Settled gateway performance

The `ixway_gateway_performance_v1_` counters are cumulative on each gateway
replica. The only metric label is `egress_path`, either `passthrough` or
`req_llm`. The names below share that prefix.

| Counter | Population |
|---|---|
| `prepared_total` | Gateway observations that completed normalization. |
| `prepared_streams_total` | The streaming subset of `prepared_total`. |
| `upstream_first_byte_seconds_total` and `upstream_first_byte_samples_total` | Passthrough seconds from upstream dispatch until the gateway receives the first response body chunk, with one sample per included response. |
| `generation_output_tokens_total`, `generation_seconds_total`, and `generation_samples_total` | Provider-reported output tokens and elapsed relay seconds for the same eligible streams, with one sample per contributing stream. |

Samples require a successful, uninterrupted response, ordered timestamps,
and a request that can be classified. Probes, gateway semantic-cache hits,
and requests whose bodies were shed remain in preparation coverage and
contribute no samples. Provider prompt-cache reads can contribute when the
provider actually generated output. Generation additionally requires a
positive duration and a positive, complete provider-reported output count.
Missing, partial, estimated and multi-iteration usage contributes no
generation sample. Usage alone does not establish valid timing.

For passthrough generation, timing starts at the first upstream body chunk
before writing it to the client. On translated streams, timing starts at the
first successful write of a translated response frame. The gateway lacks a
raw upstream first-byte timestamp for translation, so translated responses
never contribute to the v1 upstream first-byte counters. Keepalive comments
do not set the start time. Both generation intervals end at relay completion
and can include network transit, translation, final usage frames and client
backpressure. They measure observed output throughput through the gateway.
The existing `ixway_gateway_upstream_ttft_seconds` histogram keeps its
original population and timing, including the client-write timestamp for
translated streams and the completion timestamp for translated unary calls.

Apply a rate to each replica's cumulative counters before summing across
replicas. Preserve distinct scrape targets or OTLP resource identities and
collect each source once. Compare per-path rates when the clock boundaries
matter. For example, the fleet generation rate is weighted by elapsed time.

```promql
sum(rate(ixway_gateway_performance_v1_generation_output_tokens_total[5m]))
  / sum(rate(ixway_gateway_performance_v1_generation_seconds_total[5m]))
```

Upstream first-byte mean uses the first-byte seconds divided by first-byte
samples over the same interval. A zero increase in samples alongside an
increase in prepared observations means the covered interval had no eligible
samples. A missing preparation series supplies no coverage for that path.
Processor lag and drops before preparation can reduce coverage relative to
the request feed. A writer retry, writer replay or later storage failure does
not change these counters. Re-delivery of a fresh observation event is a new
handoff to the processor. A registry restart resets its cumulative counters.
Treat a window with metric series drops as unavailable and keep zero sample
windows out of averages.

## Metric feeds and lag

| Feed | Source | Metrics |
|---|---|---|
| **Gateway** | telemetry the request path already fires | requests, responses, streams, the overhead histograms, shed, refusals, diverted, ingest drops, request shaping (compression) |
| **Ledger** | the observation writer's committed rows | tokens, spend, savings, unpriced |
| **Intel** | the background intelligence tier's telemetry | `ixway_intel_*`: inference attempts and batch durations, fingerprints derived, ladder decisions by rung, contribution outcomes, serving lifecycle |
| **Execution** | the separate external OTLP lane, sampling decisions, and optional secondary exporter | `ixway_execution_spans_total{event}`, `ixway_execution_sampling_total{retention,content,reason}`, `ixway_execution_ingest_batches_total{outcome}`, `ixway_execution_exports_total{outcome}` |
| **Query** | every run of the query surface (`/explore`, `POST /api/admin/query`, Ask) on the read-only `Ixway.QueryRepo` | `ixway_query_runs_total{entity,outcome}`, `ixway_query_run_seconds`, `ixway_query_rows_total{entity}` |

The query feed is the one that says whether analytic reads are being shed.
`outcome="busy"` counts a run refused at once — a second query under the
same user, or the small query pool declining to queue — and `timeout` a run
the server cancelled at `query.statement_timeout_ms`. Analytical execution uses
the second repo (ADR-0068). Current access and disclosure checks still use
bounded primary reads; the separate pool does not eliminate database CPU/I/O
contention.
`ixway_query_run_seconds` observes completed runs only, so a busy refusal
does not drag its histogram toward zero. Entity is one of the model's
published names and outcome one of four; nothing is labelled by user, result
or query.

`ixway_gateway_refusals_total{reason}` counts requests the gateway refused
by policy, per node. `reason` includes `auth` (no key was
presented, or the key was not recognised), `budget` (the key's budget is
spent, or its preflight estimate would pass it), `rpm` and `tpm` (the
key's per-minute limits), `profile` (the key may not use the routing
profile the request resolved to), `model` (the key's project does not
list the model the request named), and `stored_response` (the request named
[stored Responses state](api.md#stored-state-between-projects) another project
created, or more of it than Ixway checks). Budget and per-minute refusals retain at
most one diagnostic ledger row per key/reason/UTC minute/node — status
`gateway_error`, with the limit in
`error.dimension` — so the dashboard shows them as refused rows against the
key, the request list filters to them (Outcome: Refused), and the query
surface publishes them as a request's `outcome` and spend's `refused`; they
appear in `ixway_gateway_requests_total{status="gateway_error"}` too. Those
ledger-based counts include only retained diagnostics; this refusal metric
counts every denied request. An early rate refusal does not read a model from
the body. Authentication refusals are **counted only**: the sender is not
authenticated, so recording a row per refusal would let anyone write to the
ledger, and this counter is the only record of them. A climbing
`reason="auth"` series is a harness pointed at the gateway without its key,
a revoked key still in use, or someone guessing. The admission valve's
refusals are not here; they are `ixway_gateway_shed_total`.

Two of the gateway feed's counters belong to request shaping.
`ixway_shape_retrieve_total{outcome="hit"|"miss"}` counts `ixway_retrieve`
calls against the retrieval channel. The `hit` series is the proof an agent
could redeem what a lossy family dropped, and a rising miss rate means markers expiring or landing on a node that
cannot read them through. `ixway_shape_lossy_rejected_total{family,reason}`
counts lossy folds refused for want of a redeemable marker; each one
forwarded the client's original bytes instead, so it is savings not taken,
never content lost.

Two counters describe what the gateway did to keep a response alive or end
it cleanly, neither of which leaves a column of its own in the ledger.
`ixway_gateway_stream_keepalives_total{ingress_dialect,egress_path,phase}`
counts the SSE comments written while a streamed upstream was silent
([ADR-0175](adr/architecture-decisions.md#adr-0175)): `phase="commit"`
is the one that committed a response before any content — one per stream
that sat silent past `gateway.stream_keepalive_ms` — and `phase="silence"`
each one after it. A rising commit rate on one backend is a model reasoning
or an upstream queueing for longer than the interval; it is the number to
watch before shortening the interval or blaming an edge timeout.
`ixway_gateway_drain_cuts_total{egress_path,phase}` counts the requests a
stopping node ended at its drain deadline
([ADR-0196](adr/architecture-decisions.md#adr-0196)):
`phase="relay"` mid-stream with an in-band `overloaded_error`,
`phase="pending"` before any content as a retryable 503/529. Any cut means a
stream outlived `IXWAY_DRAIN_TIMEOUT_MS`; a steady rate across deploys says
the deadline is shorter than the work.

One counter on the gateway feed exists because a database cannot answer the
question. `ixway_extract_ephemeral_turns_total{outcome}` counts the closed
turns the **ephemeral retention tier** offered — `labeled`, `memo_hit`,
`dropped`, `missed`, `failed`. That tier
([ADR-0031](adr/architecture-decisions.md#adr-0031),
[ADR-0072](adr/architecture-decisions.md#adr-0072)) labels a
finished turn from the request bytes in memory and persists only the label,
so there are no turn rows to count, and this is the only place the turns it
*offered* are visible: `(labeled + memo_hit) / sum` over the outcome series.
What it *landed* is a Postgres fact, counted by `/insights` through the
request anchor ADR-0073 added — the two numbers differ by exactly the drops
and misses below, which is the point of having both. The
tier accepts missed labels by design — `dropped` means the single labeling
slot was busy and the next request will re-offer the same turn for free, so
a `dropped` rate is a pacing observation, not an error rate. A `missed`
rate that stays high means the backend is refusing, and those turns are
gone once their session ends. The series is empty when `extract.ephemeral`
is off or no backend is configured. `ixway_extract_ephemeral_calls_total{outcome}`
counts the finished tool calls the same tier labeled — `labeled`, `memo_hit`,
`missed`, `failed`. A call already paired with a label is not offered again,
so it is not counted twice (ADR-0279).

The intel feed observes work that happens *behind* the ledger (fingerprints
follow accretion, which follows settlement), so it lags requests further
still — and `ixway_intel_inference_total` counting anything at scrape rates
correlated with request rates would mean inference on the request path,
which the iron-rule test forbids. The ladder's `rung="local"` vs
`rung="escalated"` split is the ratio that says what the local model is
saving; escalation *spend* appears on the ledger feed like any other
ixway-consumed row.

Tokens and spend cannot come from the request path: usage is extracted from
response bytes off-path and pricing happens later still. So **spend lags
requests by the length of the ingest queue**, and diverges permanently by
whatever `ixway_observe_envelope_dropped_total` counts. That counter being
non-zero is the alert worth having; it means the ledger and the gateway no
longer agree, and the ledger is what bills.

How far behind the ingest queue runs is decided by one process per node. The
observation writer stamps the tamper-evident chain, so its work cannot be
spread across processes, and `ixway_observe_writer_seconds{stage}` shows
where its time goes:

- **`batch`** is observed once per committed batch.
  `rate(ixway_observe_writer_seconds_sum{stage="batch"}[5m])` is therefore
  the fraction of wall time the writer was busy. **Near 1.0 is the node's
  settlement ceiling.** From there the queue grows, and
  `ixway_observe_envelope_degraded_total` starts counting bodies shed to keep
  it within memory.
- **`ledger`** is the chain-stamped inserts, the part that has to be serial.
- **`storage`** is the wall time spent storing the batch's blocks and
  captures across `observe.write_concurrency` connections, with the
  `rollups` and `spend_rollups` upserts running beside them.
- **`blocks`** and **`raw_capture`** are summed over those connections, so
  read them as connection-seconds, not as a share of the batch. If `storage`
  dominates the batch and these two are near `write_concurrency` times it,
  the writer is Postgres-bound. If they are near it, one slow group is
  holding the batch (ADR-0143).
- **The remaining stages** are the batch's other side effects, each named for
  what it writes.

Counters are node-local, so `sum()` across instances is correct and restarts
read as ordinary counter resets.

## Alerting posture

ixway exposes numbers; it does not evaluate thresholds. Prometheus,
Alertmanager, and Grafana already do that better than a gateway would, and
an operator who runs any of them does not want a second, weaker alerting
engine inside their proxy. Native threshold webhooks are described in
[`operability.md`](operability.md).

Rules worth writing first:

```yaml
- alert: IxwayLedgerDivergence      # billing is losing rows
  expr: increase(ixway_observe_envelope_dropped_total[15m]) > 0

- alert: IxwayAddedLatencyRegression
  expr: histogram_quantile(0.99, sum by (le) (rate(ixway_gateway_added_ttft_seconds_bucket[10m]))) > 0.05

- alert: IxwayShedding              # the admission valve is refusing work
  expr: rate(ixway_gateway_shed_total[5m]) > 0

- alert: IxwayKeysRefused           # keys hitting their budgets or limits
  expr: sum by (reason) (increase(ixway_gateway_refusals_total{reason=~"budget|rpm|tpm"}[15m])) > 0

- alert: IxwayPricingHole           # a model with no price row
  expr: rate(ixway_unpriced_requests_total[1h]) > 0

- alert: IxwayMetricsTruncated      # the scrape stopped describing the system
  expr: increase(ixway_metrics_dropped_series_total[1h]) > 0

- alert: IxwayTokenizerDown         # a configured tokenizer will not load
  expr: increase(ixway_observe_tokenizer_reloads_total[3h]) > 2

- alert: IxwayTokenCoverageFalling  # the counting tier is losing ground
  expr: max(ixway_observe_block_token_coverage) < 0.9
```

The last two are worth writing even on a deployment nobody has configured a
tokenizer for, because the tier is **on by default** (ADR-0071) and its
failure is silent: attribution falls back to the character estimate and every
other number stays exactly where it was. Coverage is a property of the
database, so aggregate it with `max` or `avg` — summing it across instances
multiplies one value by the instance count. `reloads_total` carries a
`reason`, bounded to `no_revision` (fix the configuration) and `load_failed`
(fix the environment: hub reachability, or `IXWAY_TOKENIZER_CACHE_DIR` on a
volume that survives a restart).

## Cardinality

Series are created on first use and capped at `:max_series` (5,000 by
default). Past the cap new label sets are dropped and counted in
`ixway_metrics_dropped_series_total`, because a scrape that quietly stops
describing the system is worse than one that says it ran out of room. Alert
on it.

Nothing is labelled by session, virtual key, or request id. Model and backend
labels are bounded by what the registry serves. If you front hundreds of
models, raise the cap deliberately:

```elixir
config :ixway, Ixway.Metrics, max_series: 20_000
```

The execution feed follows the same rule: project, application, workflow,
release, trace, and span identity stay in Postgres. Its metric labels are only
the finite accept/refuse/conflict/export outcome vocabularies.

## Cost of a scrape

The scrape handler reads ETS-resident counters plus the in-flight gauges, and
touches Postgres never. That is deliberate: endpoint pickers scrape at
50ms–1s, and a scrape that ran a query would be a sustained database load
nobody asked for. Spend figures on `/metrics` therefore come from
node-local counters, not from the rollup tables the dashboard reads — the
same underlying rows, counted as they are written.

## System One routing experiments

See the configuration guide's [experiments](configure/judges-and-experiments.md#experiments).

| Metric | Meaning |
|---|---|
| `ixway_gateway_routing_seconds` | Full router resolution, including incumbent and optional System One observer; a subset of gateway-added TTFT. |
| `ixway_system_one_decisions_total{arm,outcome}` | Settled observer decisions: shadow/control/treatment/ineligible and observed/applied/changed. `changed` means the router's intended selection; the campaign report separately checks the backend that actually served. |
| `ixway_system_one_judgments_total{purpose,verdict,source}` | Completed claims, including excluded and failed evaluations; source is live/offline/probe. |
| `ixway_system_one_stage_seconds{stage,purpose}` | Settlement delay, queue wait, preparation, judge, persistence, source-to-judgment and local publication durations. Stage labels retain their `_ms` names but histogram values are seconds. |

The existing TTFT and relay metric names and meanings remain unchanged.
Background duration is not client latency. Unknown timings emit no observation.
Request, campaign, session, profile and model IDs are not metric labels; use the
bounded campaign report for those joins and evidence consumption. Publication
histograms measure the local cache acknowledgement, not cross-node convergence.
