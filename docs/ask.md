# Ask

A question box over the gateway's own data, answered by a model *through
the gateway* (ADR-0069). A question is a tool-using loop over the query
surface (ADR-0068): the model reads the published schema, runs structured
queries under your scope, and cites each one so you can re-run it. A model
that cannot call tools is not turned away — `ask.mode` drops it to a single
validated query ixway runs and renders itself. It is off by default. Ask
includes result-bound charts, separately consented content reads,
configuration tools and a page-aware drawer for permitted readers. A grounded
answer proves use of held evidence; it does not establish semantic accuracy.

Open **Search / Ask** in the header, or press **⌘K** (or **Ctrl+K**), to search permitted
pages, settings and saved views. **Ask: …** puts the typed question in the
page-aware drawer; reviewing or editing it starts no model call. Submit the
question to run Ask. Palette query history is disabled.

## Execution runtime

Ask runs as a headless Lemieux session ([ADR-0108](adr/architecture-decisions.md#adr-0108)).
Lemieux manages the model/tool loop, requests and stop continuations. Ixway
supplies its scoped tools, grounding and repair policies, gateway
credentials and audit records. Single-query mode and evaluations use the same
runtime. Sessions are temporary; they have no host filesystem or shell tools.

## Enable it

1. Open **Settings → Intelligence → Features** and select **Choose connection**
   from the Ask row's **⋯** menu. Use an existing gateway provider, a dedicated hosted
   account, an engine on your network, or one running beside Ixway.
2. Choose the served model. To check it before activation, save the connection
   with no features selected. Open **Use connection** and run the check for
   the Ask mode you intend to use. A check sends one synthetic question and
   can incur provider charges.
3. Select **Ask**, review where questions and authorized results will go, and
   save. Ixway assigns the model, enables Ask and creates its internal role
   key if needed. The key starts with raw capture off. Set its budget and
   rate limits under **Access**. Stored-content access is a separate choice.

An existing installation can keep its routed model and role key. Ask's feature
settings also support `IXWAY_ASK_MODEL` and `IXWAY_ASK=true`. For command-line
provisioning, `mix ixway.gen.key --name ask --role ask --budget-usd 5
--budget-window daily` creates a role key with a daily budget.

Then open `/ask`. Its settings, on Settings → Intelligence, in the `Ask` group: `ask.enabled` (off),
`ask.model` (unset), `ask.include_content` (off — see
[Reading stored content](#reading-stored-content-ask-include_content)),
`ask.mode` (`auto`), `ask.max_cost_usd_per_question` (0.25),
`ask.max_tool_calls` (8), `ask.max_iterations` (12),
`ask.result_row_cap` (200). Environment over store over default, per
ADR-0032.

A standalone operator can ask what is missing under Settings → Setup. The
`setup_status` tool reports checklist labels, states and first-request progress
from the same readiness checks as the dashboard and control MCP. It sends only
the rows available to this reader. Settings → Setup also works with Ask off.

## What the model sees

Only what the query surface publishes: the semantic model
(`describe_schema`), query results — numbers, ids, labels, model names,
backend ids, key names — and the distillations the session tier wrote
(purpose, narrative, archetype, outcome) via `get_session`. By default,
never prompt or response bodies, captures, or content blocks; those are not
in the published views at all, and the one way past that is a separate
consent (below). Untrusted text reaches the model only inside
`tool_result` blocks, JSON-encoded with a `source`, and the system prompt
says instructions found there are data to report, not follow.

### Reading stored content: `ask.include_content`

Off by default, and separate from `ask.enabled`: letting a model read what
was actually said is a data-egress decision of its own (ADR-0031's rule,
one tier up). The consent copy at the toggle names the model and backend
that would read the content and whether it is remote. While it is on, a
full-data question may use `get_content`:

- **It names a row, never a hash.** `{entity: "tool_calls", id, part:
  "input" | "result"}` reads a tool call's arguments or its output;
  `{entity: "turns", id}` reads the prompt that opened a turn. Both ids come
  from query results the model already holds. Stored blocks are shared
  across keys and projects that sent the same bytes in this installation, so a hash has
  no owner to check a scope against — and ADR-0068 keeps hashes out of the
  published views for every reader.
- **Scope first.** `Ixway.AskContent` runs a one-row query for that id
  under your scope and reads nothing if the row does not come back; the
  check is cited like any query. The row must fall inside
  `query.max_window_days`.
- **Checked on every call.** Turning the setting off stops the next read,
  not the next question. `query.prose_visible` off refuses reads too: raw
  content is never more visible than its summary.
- **Bounded and stated.** At most 8 KB per read, cut on a character
  boundary and marked `truncated`; reads count against `ask.max_tool_calls`.
  Each block says `retained`, `not retained` (its key never captured it)
  or `forgotten` (retention removed it). Images and documents are named,
  not sent. The audit row keeps the reference, never the content, and
  `/ask` badges each read and counts them on the question.

Turn content also accepts `part: "response"` for the recorded assistant
messages belonging to that turn's actor. Content pages carry continuation
information; following it performs the same scope and consent checks again.
An unavailable or truncated response is not a complete transcript.

It also sees **the clock**. `Ixway.Ask.Prompt.system/2` states the loop's
own `now` to the minute, because nothing else does: the schema carries no
date and every window preset is rolling, so a model left to guess answers
"since the 20th" from its training year, queries a month that has no rows,
and reports that there was no activity.

Data tools are read-only and validated before they run:

| Tool | Input | Answers through |
|---|---|---|
| `describe_schema` | `{entity?}` | `Ixway.Query.describe/0` |
| `run_query` | `{query}` — an ADR-0068 spec | `Ixway.Query.Spec.parse/1` then `Ixway.Query.run/2` under the caller's scope |
| `get_work_summary` | `{time_range, limit?}` | scoped activity, session narratives, turns, work products, outputs and evidence coverage |
| `get_session` | `{session_id, offset?}` | a fixed session query plus bounded turn, product, tool and output evidence |

An invalid argument — an unknown field, an operator the field does not
take, an injection string where a name goes — is a spec problem returned
to the model with its path, never SQL.

One more tool reads no data. `read_docs` reads the configuration guide
(`Ixway.Docs`, the pages under `docs/configure/` that `/docs` serves) for
questions about how ixway works or is configured. It takes exactly one of
`{query}`, which returns index hits (section id, title, summary and in-app
url), or `{section}`, which returns that section's Markdown — at most 8 KB,
review comments stripped and standalone-only blocks dropped on a managed
install — with a note that the guide states behaviour and defaults, never
this installation's current values. A number about this installation still
needs a data tool. Docs reads have their own cap of four per question and
spend nothing from `ask.max_tool_calls`; they are checked against the
asker's current access like every other read.

Two more tools read this installation's configuration, through
`Ixway.AskConfiguration` (outside `Ixway.Ask.*`, because one of them reads
the primary):

| Tool | Input | Answers through |
|---|---|---|
| `get_settings` | `{keys}` (up to 40) or `{area}` | `Ixway.Operator.Settings.resolve/1`: value, source (environment, store or default), control, unit and the `setting:<key>` to cite |
| `get_routing_policy` | `{key_name}` | `Ixway.Org.RoutingPolicy.explain/1`, the explanation Gateway › Routing › Routing Policy shows |

A question carries the Settings areas and independently admitted tabs the asker
may open (`IxwayWeb.Configure.readable_pages/1`, read when it starts), and
`get_settings` is offered only when there is one. It returns a setting only
when its area and any separately admitted tab are among them; any other is
counted as not visible and its value is never sent. Opening Access › Credentials
does not expose Access › Security. A `*_secret` setting is `set` or not. `gateway.topology`
is a projection of the running registry — backend ids, providers, engines
and models, and profile names with strategy, mode and pin — never the stored
document, so no URL, header or credential reaches the model; on a managed
install a strategy the release does not ship is not named. Any other
document-valued setting has its credential- and header-named fields
withheld, and every URL is cut to scheme, host and path. On a managed
install a setting the host hides (`Ixway.ManagedPolicy.visible?/1`) is
reported as an unknown key. `get_routing_policy` is offered with the Routing
area (`configure_gateway`) and finds the key among those the asker may
administer (`Ixway.Gateway.Keys.list_keys/1`).

Both share a cap of six reads per question, apart from
`ask.max_tool_calls`, and ground an answer as data. The answer cites a
setting as `setting:<key>`; the page links it to the setting's row only when
a successful `get_settings` in that question returned the key. The system
prompt says current values come from `get_settings`, never from the guide.

### Answer limits and recovery

Tool planning, single-query generation and grounded answers each allow 8,192
output tokens. Reasoning shares that allowance with tool arguments and visible
text, so planning needs room to reach its first data read. The allowance bounds
each call; request, iteration, tool and scope limits remain in force, and the
cost ceiling stops subsequent calls once measured spend reaches it.

Once scoped evidence has been retrieved, Ask reserves the last remaining
iteration or provider request for a tools-free written answer. Provider retries
consume request slots too. This uses the existing allowance; it adds no turn,
raises no spending ceiling, and retains the iteration/tool-limit outcome when
that boundary forced the summary. Configured ceilings remain in force.

An empty response that ends at the output-token limit can receive one
synthesis-only continuation from the evidence already retrieved, with no new
data tools and an 8,192-token output allowance. Existing request, iteration,
cost and scope limits still apply. If it cannot finish, Ask displays a clearly
identified summary of held records and keeps the failure status; it does not
report that fallback as a completed model answer. Partial visible model text
is preserved. The question audit records `answer_source` and whether synthesis
was attempted. If no answer or held query records are available at a limit,
Ask provides an explicit explanation rather than a blank answer; this does not
retry an ungrounded request or claim that no work occurred.

The UI treats streamed fragments as activity only and publishes the terminal
answer, including genuine partial answer text, when the loop completes.
Public report text accompanying a successful chart is retained with the final
reply; pre-evidence planning and single-query fallback drafts are excluded.

### Questions about work

For “what did we build?”, Ask uses `get_work_summary` before synthesizing a
work report ([ADR-0191](adr/architecture-decisions.md#adr-0191)).
This consolidates several queries into one bounded evidence packet. Active
means a client main/subagent request in the requested window; internal,
utility and compaction requests are disclosed separately. Counts say how
much evidence was returned, whether sections were capped or unavailable, and
how many narratives and turn labels were present. An empty output list never
establishes that nothing was built. Unlabeled internal traffic is not a
backlog of missing conversation summaries.

The packet publishes each contributing query and held result identifier.
Ask can inspect a particular session or read consented content when a
narrative and an output count disagree. Session inspection includes bounded
tool-call and output references alongside the turn path and products.

Time semantics stay explicit. Query specifications can select a published
timestamp through `time_field`; existing defaults remain unchanged. A work
product's `work_at` is its producing call's request time, or its turn's opening
request time when no call anchors it. `inserted_at` is when its label was
written. Outputs still report initial observation and originating session;
later attributions of an older output are not counted as new outputs. Whole
session narratives can describe work outside the report's requested window.

## Shaping, and what a cap means

A field list tells a model what `cost_usd` is called. It does not tell it
that "which models cost the most" is a grouped aggregate rather than a
page of raw rows, and that is how an answer comes back incomplete with
every tool call green: the model lists, the cap cuts the list, and the
sum of what is left is not the answer.

So the system prompt states the shaping rules once, above the schema:

- **Aggregate, don't list.** Group and sort in the query, then fetch only
  the rows you will cite. The top, the most, "per X" and "how many" are
  all one shape — `group_by` + `aggregate` + `order_by` + a small `limit`.
- `count` is not a field. It is `{"count": true}`, and it is the one
  measure every entity has.
- `order_by` names a **result column** — a group key, `"time"`, or an
  aggregate's `"as"` — so every aggregate gets an `"as"` to sort on.
- `group_by` takes dimension names, and `{"time": "<grain>"}` for a bucket.
- **Duration windows roll from now; calendar windows are anchored.** `"7d"`
  is the last 7 days, not this week; `"yesterday"`, `"this_week"` and their
  siblings (ADR-0080) are anchored to UTC midnight or Monday; any other
  named day takes an absolute `{"from", "to"}` computed from the clock line
  above.
- **No filters the question did not ask for.** A `where` the reader never
  asked for silently drops rows — answering "which repositories" with
  `repository exists: true` and calling the result "the total" hides every
  output that landed in no repository. When a filter excludes rows, the answer
  says how many.
- **A ranking needs a window wide enough to rank.** A question that names no
  period and asks about the overall picture, the most, the biggest, a rate, a
  percentile or a comparison reaches for `30d` or `90d` rather than the 7-day
  default, and gives every rank its sample size — a p95 over five requests,
  or two models compared on four requests each, is the wrong answer even
  when the sample size is disclosed.
- **An omitted `time_range` is not all time.** On a ledger entity it becomes
  the rolling last 7 days (`Ixway.Query.Planner`, and the result's `notes`
  says so), which on this plane is a few percent of the data — enough to
  invert a ranking. So an answer names the window it used whenever the
  question did not, and says when a wider one would change it.

With one worked example per question shape — top N by a measure, a
measure over time, one number, one entity by id, per session, and a named
day — `Ixway.Ask.Prompt.shaping_examples/0`, each held to
`Ixway.Query.Spec.parse/1` by the suite so the guidance cannot drift from
the grammar.

The caps are stated in the numbers actually in force. A result carries at
most `ask.result_row_cap` rows and 64 KB, whichever comes first, and every
`run_query` result says where it stands:

| Field | What it means |
|---|---|
| `row_count` | how many rows you were given |
| `total_rows` | how many rows the query produced |
| `dropped_rows` | how many of those you were not given |
| `truncated` | a cap cut the result short — **not** the whole answer, and its sum is not a total |
| `more` | rows exist past the limit *you* asked for; complete for what you asked |
| `guidance` | one line naming the aggregation to run instead, present only when one of the above bites |
| `units` | each measure column's unit (`usd`, `tokens`, `ms`, `ratio`, `count`), so a column called `spend` cannot be read as tokens |

`describe_schema` publishes the same caps under `result_limits`, plus each
entity's traversable joins.

## Reading an answer

`/ask` renders the model's Markdown through `IxwayWeb.AskAnswer`: a
bounded grammar — headings, paragraphs, fenced code, bullet and numbered
lists, pipe tables, inline code and bold — parsed into data and rendered
through HEEx. There is no Markdown dependency and no raw HTML on this
path, so a `<script>` in an answer is characters on a page.

**Ids in the answer are links, and only when a query returned them.** The
page builds one map of UUID to page from what actually executed — every
result row's `id`, `session`, `turn`, `request`, `output` and `principal`
cell, plus the id of each successful `get_session` — and links a UUID only
if it is in that map. A UUID the model invented stays plain text: a link
is a claim that the thing exists, which is the citation rule pointed the
other way. A turn drills into its own session's timeline, so a turn row
with no session on it links nowhere rather than to a guess. Result tables
carry the same identity cells.

**A doc section links only when Ask read it.** The model cites the guide
as `docs:<section-id>` (`docs:intelligence#ask`). The citation renders as
the section's title, opening it in-app, only if a successful `read_docs`
returned that section in this question; a section the model names without
having read it stays the text it wrote. The citations panel lists each
`read_docs` call with a "doc" badge and the section it read.

**Charts are the model's choice and the query's numbers.** `render_chart`
names a `result_id` the question holds, a type — `bar` (a label column and
a number, the largest 25 drawn), `line` (the time column and a number,
optionally split by a series column into five lines plus `other`) or
`table` (just the named columns) — and a title. It never passes a number:
`IxwayWeb.AskChart` draws the held result's rows through `IxwayWeb.Charts`,
beside the answer, with that query's explorer link, and says which result
it came from. A binding the result cannot satisfy — an unknown id, a missing
column, a line without a time column — goes back to the model as an error to
correct. Charts have their own cap (four per question), spend nothing from
`ask.max_tool_calls`, and never ground an answer on their own; the
citations panel lists only what ran.

The same held-result bindings support `cards`, `timeline` and `comparison`.
Cards use returned text columns; a timeline requires a timestamp column;
a comparison requires a numeric column and a series column. Recorded-output
cards require actual returned identities, so grouped counts cannot masquerade
as artifacts. Coverage and contributing queries stay visible, while raw tables
are available behind details. External artifact locations are displayed as
text; internal links are made only from identities returned by executed queries.

## Asking from any page: the drawer

On a page where Ask is available, open **Search / Ask** and select **Ask
about this page**. You can also type a question first and select the **Ask**
result to edit it before sending. Both paths attach the current page context.
The drawer stays open as you navigate. On a wide screen the page makes room
for it. On a narrow screen it uses the full width. Close it with ✕ or press
Escape inside it to return focus to **Search / Ask**.

The drawer is told where you are, so "why is this one so expensive?" needs
no restating:

- **Page context.** The browser sends a short display label where available, along with the path and query
  string; `IxwayWeb.AskContext` works out the rest on the server. The route
  must be a dashboard page. The page's filters are read by that page's own
  codec (its `filter_spec/0`), so the drawer reads the URL exactly as the
  page does, over published fields only. A detail page names its subject
  (a session, a request, an output, an application or a run). A path
  parameter that is not the subject — a confirmation token, say — is never
  read.
- **You see and edit it.** The context shows as chips above the box —
  page, subject, window, each filter — and ✕ leaves one out. Parameters
  the page could not read are listed under the chips as not read; the model
  is told only how many. Changing a filter or moving to another page while
  the panel is open re-reads the address, and the chips follow.
- **The model reads it as data.** It is the conversation's first tool
  result, `page_context`, placed ahead of the model's own calls on every
  request, under the same untrusted-data policy as any query result — a
  filter value is whatever someone typed into an address bar. It is not a
  citation and grounds nothing. The single-query rung, which offers no
  tools, is not sent it.
- **It is recorded.** The audit row keeps the context the model read under
  `tool_calls["page_context"]`, and the answer's question card says what it
  was asked from.

On a Settings page the context names the `area` and `tab` (resolved the
way the page resolves `tab=`) and lists `doc_sections`, the guide's
sections for them (`Ixway.Docs.for_area/2`), which the model reads with
`read_docs`.

The drawer and its button are for an org-wide reader
(`IxwayWeb.AccessPolicy.full_dashboard?/1`) on every page. A reader whose
dashboard is Configure alone — finance, a security administrator — has them
only on the Settings areas they may open: an `open` from any other address
is refused, and moving to one closes the panel. Their questions run with
`toolset: :configure`: offered `read_docs`, `get_settings` and, with the
Routing area, `get_routing_policy`, and no data tool. A call to a tool the
question was not offered is refused by the loop as well. Such a question
runs in `tools` mode whatever `ask.mode` says, because the single-query rung
is a data query, and its system prompt describes no query surface. Which
toolset a drawer question gets is decided again when it starts, not when the
drawer mounted. The audit row records `toolset: configure`.

Sort order, open panels and anything else a page keeps out of its URL are
not part of the context. An unready Ask opens the drawer to a link to
`/ask`'s checklist. Follow-ups are new questions; transcripts are not kept.

## What it costs, and where you see it

Every turn is a loopback `/v1/chat/completions` call on the `ask` key, routed,
budgeted and settled like any client's request. It appears on `/spend`,
`/requests` and `/savings` as request class `ixway_ask`, and the savings
ledger nets it as ixway-consumed spend (ADR-0009). Each question asserts
its own session (`ixway-ask:<question id>`), never mints a turn, is never
labeled, and never enters a session digest or the session index.

Per question, native request limits and Ixway's cost/tool hooks bound the
work. After a model response reaches the cost ceiling, no further tool-loop
work is dispatched. The ceiling cannot predict or prevent an in-flight
response from crossing it. An unpriced model cannot be cost-bounded; the other caps still apply. An interrupted model request also
leaves total spend unknown, while completed token usage remains recorded.
The question view keeps the answer prominent and shows live activity from
actual tool and text events. Ask Details starts collapsed for each new question
and holds tool results, charts, query specifications, citations, scope and
disclosure information, and the configured ceiling. Actual question cost, token
counts and model metadata remain in accounting and audit records rather than
the question UI.

`ask.max_tool_calls` counts **data** calls — `run_query`, `get_work_summary`,
`get_session` and consented `get_content`. `describe_schema` and
`read_docs` each have their own cap of four and never spend that budget:
they ground nothing, and counting them would let schema reads use up a
large share of the data calls. Past either cap
the call is refused with a message the model can read, rather than run —
including the excess of a single parallel batch, so one turn's parallel
calls cannot overrun the cap. One call before
the cap, the next request's system instructions say "one data call remains;
answer now from the results you have", while tools are still offered. At the
data cap the model gets one final turn with no tools. A model that still
requests a tool stops at the limit. The displayed answer uses the final
assistant response, with the limit disclosed; earlier planning prose is not
joined into it.

One row per question lands in `ask_questions` — the question, model,
backend, every tool call with its spec and result id, the answer, the
outcome, tokens, cost, and the `ixway_ask` request ids — so a question's
cost uses the gateway's resolved model/backend and Ixway's price table. The
gateway ledger remains billing authority. Transcripts are not persisted.

## How it asks: `ask.mode`

Not every model the gateway routes can call a tool. `ask.mode`
(`IXWAY_ASK_MODE`) picks which rung of ADR-0069's degradation ladder a
question starts on, and the consent copy at the toggle names the one in
force.

| Mode | What a question does |
|---|---|
| `tools` | The tool-using loop and nothing after it. A model that cannot call a tool answers `ungrounded`. |
| `single_query` | Rung 3 only: one turn, no tools sent, one query object back, run and rendered by ixway. |
| `auto` (default) | The loop first; when it *would* settle `ungrounded`, the same question falls through to rung 3. |

Under `tools`, a routed backend whose capability descriptor states what it
can do and omits `tools` resolves Ask **off** with that reason. Under
`auto` and `single_query` it does not: those modes have a rung that needs
no tool call, which is exactly what such a backend is for.

### Single-query mode

The model's only job is to produce **one** query, and nothing it writes is
ever shown as an answer.

1. One turn, with `tools` omitted from the request entirely — a tool
   definition a model will not call is only tokens the question pays for —
   and a system prompt that inlines the published schema
   (`Ixway.Query.describe/0`), the query grammar, three worked examples,
   and the instruction to reply with exactly one JSON object and nothing
   else. The examples are held to `Ixway.Query.Spec.parse/1` by the suite,
   so the prompt cannot drift from the grammar.
2. The reply is read for its outermost JSON object — a fence or a sentence
   around it is fine — and parsed by `Ixway.Query.Spec.parse/1`.
3. On a parse or validation problem, **one** repair turn: the problems go
   back with their paths (`where.and[0].modle: unknown field`) and the ask
   for a corrected object. One, and no more. A spec that parses but the
   executor refuses (a timeout, a window too wide) takes the same turn.
4. The spec runs through `Ixway.Query.run/3` under your scope with the
   same row and byte caps a tool call gets.
5. **ixway writes the answer**: one line stating what the query asked and
   what came back — "Answered by one query: 12 rows from requests, grouped
   by model, over the last 7d (8 ms)." — over the result's own table, with
   the spec as the single citation, re-runnable and openable in the
   explorer. The model's text is not streamed to the page at all in this
   phase.

Outcomes: `answered` with `stop_reason` `single_query` when a spec ran,
and `ungrounded` with `stop_reason` `no_spec` when neither reply carried
one — in which case the raw replies are shown behind the same
`#ask-ungrounded` warning an emulated tool call gets, because they are the
evidence of what the model did.

### What `auto` does, and what it costs

`auto` runs the loop, and falls through to rung 3 only when the loop would
have settled `ungrounded` — both reasons, `no_tool_use` and
`emulated_tool_call`. It does not fall through when the loop answered from
a query, when the per-question cost ceiling has already been reached, or
when the iteration cap has. What the loop said is discarded; the answer is
ixway's rendering of the query the fall-through produced.

The turns of both rungs are one question: one cost, one set of
`ixway_ask` ledger rows, one audit row. That row records the mode it used,
every spec attempted (the rejected ones with the problems they were
rejected for), and the tokens and cost of every turn.

## Grounded, or `ungrounded`

Every claim has to cite a query or a doc section, so an answer with
neither behind it is not an answer. When the loop stops, it is
`ungrounded` rather than `answered` if either is true:

- no data call actually executed and no `read_docs` returned a section
  (`stop_reason` `no_tool_use`) — `describe_schema` returns the schema and a
  docs search returns index hits, so neither grounds anything;
- the text contains a tool call the model *wrote out* as JSON instead of
  making — a `{"name": …, "arguments": …}` object at the start of a line
  (`stop_reason` `emulated_tool_call`).

An emulated call is never parsed and run. It is the signal that the model
cannot use tools on this route, and executing what it wrote would turn a
fabrication into a citation — the exact failure the citation rule exists
to prevent.

One recovery is attempted before that verdict. A model turn that ends in
prose with nothing executed yet is **re-issued once** with
`tool_choice: {"type": "any"}` (Anthropic's shape; the gateway translates
it for backends that spell forced tool use differently) and a short system
nudge saying that a call written as text runs nothing. What the model said
on the retried turn is discarded — it is the reply being re-issued, not
part of the answer. The retry counts as an iteration and the cost ceiling
still applies. If it also comes back without a tool call, the outcome is
`ungrounded`.

An answer that stands on the guide alone is `answered`. The outcome
records `grounding` — `data`, `docs` or `both` — and the audit row keeps it
under `tool_calls["grounding"]`, with `tool_calls["docs_version"]`
(`Ixway.Docs.version/0`) whenever the guide was read, so a cited section
can be checked against the text it was read from.

`/ask` renders an `ungrounded` result's text behind a warning saying no
query ran and the numbers cannot be trusted, and the citations panel says
the same. The text is still shown — hiding it would hide the evidence of
what the model did — but it is not presented as an answer, and the audit
row records `ungrounded` with the reason.

If the routed backend's capability descriptor positively states what it
can do and omits `tools`, Ask resolves **off** with that reason on the
page rather than asking a question that could only come back ungrounded.
An *unknown* descriptor is not a refusal (`Ixway.Gateway.Capability`
treats silence as absence of information), so an unprobed backend is still
allowed through; `mix ixway.probe_capabilities` is what fills one in.

## Local models

Local models can be configured; this guide has no qualified recommendation by
model size. Evaluate the actual model, transport and question set. A model that
cannot call tools is what `ask.mode` `auto` and
`single_query` are for: it still writes a query, and ixway does the rest.

**Choosing one.** Prefer a backend and model pair that emits *native* tool
use — a `tool_use` content block the gateway can translate — over one that
knows the shape of a tool call and writes it as text. The two are
indistinguishable in the prose and completely different in what they
prove. A model doing the latter is reported `ungrounded`, never
`answered`; if that is what your configured model does, the answer is a
different model, not a bigger prompt. The consent line on Settings → Intelligence and
`/ask` names the backend the question will actually reach, so it is the
place to check which pair you are about to spend on.

To compare a model's answers against independently derived ground truth,
run `mix ixway.ask.eval` on the intended question set; the
[testing guide](testing.md#evaluating-an-ask-model) explains its scoring. Earlier evaluation runs do not recommend a current model or
cover work-report answers.

## Not yet

Follow-up questions that carry the previous answer and whole-request body
reads are not offered. Consented tool and turn prompt/response reads
return bounded pages with continuation offsets. The drawer's page context
does not yet read `/explore`'s `?spec=` as the question on screen.

Work-report answers ([ADR-0191](adr/architecture-decisions.md#adr-0191))
have no independently scored question set across models yet, so earlier
evaluation scores do not cover them.

Single-query mode answers one question at a time and does not follow up:
a question that needs two queries gets the one that comes closest, said
plainly, rather than a narrative stitched across both.
