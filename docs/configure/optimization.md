# Optimization

Optimization changes what ixway forwards to a provider in order to spend less
on the same work. It has three mechanisms, all off by default:

- **Compression** rewrites large tool results into fewer bytes before they go
  upstream.
- **Prompt cache** adds or trims the provider's own cache controls so repeated
  prefixes are read from the provider's cache.
- **Response cache** answers an exact repeat of an eligible request from
  memory, without calling the provider.

Gateway › Optimization › Caching holds both cache settings.

Each is fail-open: if it cannot finish, the client's own bytes go upstream.
None changes which model serves a request; that is
[routing](routing-profiles.md). Prompt cache placement runs first, then
compression; the response cache is checked just before dispatch.

## Compression (request shaping) {: #compression}
<!-- doc: summary="Compression rewrites eligible tool results before they reach the provider; the switch, and how a session's arm is decided and kept." keys="shaping.enabled" keywords="compression compress request shaping shape switch enable kill switch session arm sticky tool result" access="configure_gateway" -->

Compression is the interface name for **request shaping**. In code it is
`Ixway.Shape`, its settings are `shaping.*`, and its environment variables are
`IXWAY_SHAPING*`.

Compression rewrites `tool_result` content on its way upstream. It never adds
tools or messages. **Compress requests** (`shaping.enabled`) defaults to off;
off, no request is read or changed.

A block's verdict depends only on its bytes and the session's method list,
never on history or context pressure. The client resends its original tool
results every turn while the provider cached the compressed form, so every
turn must compress the same bytes the same way, or the provider's prompt cache
misses.

### The session arm {: #session-arm}

Each session is on one arm, compress or passthrough, decided at its first
request and kept for its life.

- **Turning compression on, or changing the methods, reaches only sessions
  that start afterwards.** Every change to a live session would bust the
  provider's prompt cache.
- **Turning compression off applies at once.** It is the kill switch: every
  session forwards the client's bytes from the next request.
- A session first seen while compression was off stays passthrough when it is
  turned back on. A session armed before it was turned off compresses again
  when it is turned back on.
- A routing policy with `shape: false` opts its sessions out, as a holdout.
- The record is per node and forgotten after 24 hours idle. A session that
  moves between nodes across a change can land on two arms; `mix ixway.audit`
  reports it as a stickiness finding.

### What is never compressed {: #never-compressed}

- **Translated requests.** When the serving backend speaks another dialect,
  the request is re-encoded from the parsed body, so the compressed bytes never
  reach it. Settlement records `translation_unapplied`, not `shaped`.
- **`count_tokens` calls.** Compressing them would make the client's estimate
  differ from the real call.
- **Sessions the client did not name.** A per-request generated id cannot
  hold a sticky arm.
- **Requests with no top-level `messages` array**, which includes OpenAI
  Responses and legacy Completions requests. These are passed through
  unscanned. The arm is still recorded, so a session that mixes dialects keeps
  one arm.

An environment value that cannot be read, such as `IXWAY_SHAPING=maybe` or an
unknown method name in `IXWAY_SHAPING_FAMILIES`, is ignored: the layer below
applies, the settings page shows a banner, and no request fails. Boolean
variables accept `true`, `false`, `1`, `0`, `yes`, `no`, `on` and `off`.

## Compression methods {: #compression-methods}
<!-- doc: summary="The compression methods (families), which are lossless and which are lossy, and what each folds." keys="shaping.families" keywords="compression methods families json_array diff log search extractive_text sampling lossless lossy allowlist evidence" access="configure_gateway" -->

**Compression methods** (`shaping.families`) is the allowlist of methods a new
session may use, in order of preference. It defaults to none. With
compression on and no methods allowed, sessions are scanned and forwarded
unchanged.

Every method works on one tool result at a time: the output of a tool the
client ran, such as a file search, a test run or an API call, that the client
sends back to the model. ixway looks at the block's text once and decides
what kind of content it is: a JSON array, other JSON, a diff, search output,
a log or plain text. The block is then offered only to the allowed methods
that handle that kind. When two allowed methods handle the same kind, the
one earlier in the list is tried first, and the next gets the block only if
the first skips it.

| Method | Kind | Compresses |
|---|---|---|
| [`json_array`](#method-json-array) | Lossless | A JSON array of five or more objects with the same keys |
| [`search`](#method-search) | Lossless | grep or ripgrep results, several matches per file |
| [`diff`](#method-diff) | Lossless | Unified diffs that touch many files |
| [`log`](#method-log) | Lossless | Log output with repeated lines or repeated line starts |
| [`extractive_text`](#method-extractive-text) | Lossy | Long plain-text output, such as a test run |
| [`sampling`](#method-sampling) | Lossy | Long JSON lists, and long text that none of the above takes |

Every method skips a block that is too small to be worth it (512 bytes for
the lossless methods, 1,024 for the lossy ones) or that it cannot make
smaller; a lossless method also needs to save at least 15%. A skipped block
goes upstream exactly as the client sent it.

**Lossless** methods drop nothing: the original can be rebuilt byte for byte,
and each method checks that on every block before using its output. **Lossy**
methods drop content and leave a marker the model can redeem for the exact
bytes. Two gates apply:

- A lossy method cannot be allowed while
  [retrieval](#retrieval) is off. This is checked on every layer, and again
  when a session's arm is decided.
- A lossy method can be saved in the settings store only once a committed
  benchmark harness run shows its cost per solved task held or improved. The
  environment layer is not gated, because it is how a benchmark campaign arms
  an unproven method to gather that evidence.

A method with no benchmark run shows its quality impact as absent, not zero.

### json_array: uniform JSON arrays {: #method-json-array}

**Applies to** a tool result whose whole text is a JSON array of at least five
objects that all have the same keys: rows from a database query, a list of
records from an API, test results as JSON.

**What it does.** It states the keys once, in a header, and writes each object
as one comma-separated row. The header gives the row count and each column's
type, so numbers, booleans and nulls come back as what they were.

```
[
  {"id": 101, "ms": 812,  "name": "checkout", "status": "passed"},
  {"id": 102, "ms": 344,  "name": "login",    "status": "passed"},
  {"id": 103, "ms": 1290, "name": "search",   "status": "failed"},
  {"id": 104, "ms": 205,  "name": "profile",  "status": "passed"},
  {"id": 105, "ms": 98,   "name": "logout",   "status": "passed"}
]
```

becomes

```
[5]{id:number,ms:number,name:string,status:string}
101,812,checkout,passed
102,344,login,passed
103,1290,search,failed
104,205,profile,passed
105,98,logout,passed
```

**Lossless.** Nothing is dropped; only the repeated key names and JSON
punctuation go. The keys are listed in alphabetical order.

**When not to use it.** The model sees a table, not JSON. If a task needs the
model to copy the JSON back verbatim, leave this method out. It is the most
expensive method to run, so at the default time budget it takes blocks of up
to about 18 KB; larger arrays are left alone.

### search: grep and ripgrep results {: #method-search}

**Applies to** a tool result where most lines are search matches in the
`path:line:text` form that `grep -n`, `rg -n` and Claude Code's Grep tool
print.

**What it does.** Consecutive matches in the same file are grouped under the
file's path, which is then left off each line. This is the form ripgrep
prints to a terminal by default.

```
lib/billing/invoice.ex:14:  def total(invoice) do
lib/billing/invoice.ex:22:  def total(%{lines: lines}), do: sum(lines)
lib/billing/invoice.ex:48:    total(invoice) + tax(invoice)
lib/billing/refund.ex:9:  def total(refund) do
lib/billing/refund.ex:31:    total(refund) - fees(refund)
```

becomes

```
lib/billing/invoice.ex
14:  def total(invoice) do
22:  def total(%{lines: lines}), do: sum(lines)
48:    total(invoice) + tax(invoice)
lib/billing/refund.ex
9:  def total(refund) do
31:    total(refund) - fees(refund)
```

**Lossless.** No match is dropped or reordered. Context lines, `--`
separators and anything else that is not a match row are kept as they are.

**When not to use it.** There is little reason to leave it out. It saves
nothing on results with one match per file, which it skips.

### diff: unified diffs {: #method-diff}

**Applies to** a tool result containing a unified diff, as `git diff` or
`git show` prints it.

**What it does.** Git prints four header lines for each file. The `---` and
`+++` lines repeat what the `diff --git` line already says, so this method
drops them. Everything else, including every changed line, stays.

```
diff --git a/mix.exs b/mix.exs
index 3f2a1b0..9c8d7e6 100644
--- a/mix.exs
+++ b/mix.exs
@@ -4,7 +4,7 @@ defmodule App.MixProject do
-      version: "1.4.2",
+      version: "1.4.3",
```

becomes

```
diff --git a/mix.exs b/mix.exs
index 3f2a1b0..9c8d7e6 100644
@@ -4,7 +4,7 @@ defmodule App.MixProject do
-      version: "1.4.2",
+      version: "1.4.3",
```

**Lossless.** The dropped lines can be rebuilt exactly from the header that
stays, and the result still reads as a git diff.

**When not to use it.** It is safe, but saves only a few percent of a typical
diff. It clears the 15% floor only on diffs that touch many files with small
changes each, such as a rename or a version bump, so most diffs are skipped.

### log: repeated log lines {: #method-log}

**Applies to** a tool result where most lines look like log output: a level
such as `INFO` or `ERROR`, a leading timestamp, or a stack-trace frame.

**What it does.** Two things, both about repetition:

- A line, or a block of up to eight lines, repeated back to back is written
  once with a count, such as `⟨×12⟩`.
- A line that starts or ends with the same text as the line above refers to
  it: `⟨=17⟩` means "the first 17 bytes of the line above", and `⟨39=⟩`
  means "its last 39 bytes".

```
2026-10-30T09:14:01.137Z INFO  http GET /health 200 in 2ms
2026-10-30T09:14:02.137Z INFO  http GET /health 200 in 2ms
2026-10-30T09:14:03.137Z INFO  http GET /health 200 in 2ms
2026-10-30T09:15:00.000Z WARN  pool checkout queued behind 4 callers
2026-10-30T09:15:00.000Z WARN  pool checkout queued behind 4 callers
(10 more identical lines)
```

becomes

```
2026-10-30T09:14:01.137Z INFO  http GET /health 200 in 2ms
⟨=17⟩02⟨39=⟩
⟨=17⟩03⟨39=⟩
2026-10-30T09:15:00.000Z WARN  pool checkout queued behind 4 callers ⟨×12⟩
```

**Lossless.** The original is rebuilt byte for byte from the markers. Output
that already contains the `⟨` or `⟩` characters is never folded.

**When not to use it.** The model reads markers instead of the repeated text.
That suits health checks, polling and deep recursion traces, but if answers
about log contents get worse with it on, take it out. Logs where every line
is different save nothing and are skipped.

### extractive_text: long plain-text output {: #method-extractive-text}

**Applies to** a plain-text tool result, one that none of the kinds above
fits, of at least 1,024 bytes and 12 lines: test runner output, build
output, long command output, file listings.

**What it does.** It keeps the first and last few lines and the lines most
likely to matter, such as lines with numbers, paths, or words like `error`,
`failed` and `warning`, up to about half of the text. Each run of dropped
lines becomes a `[... N lines elided ...]` notice, and the block ends with a
marker.

```
Running 214 tests across 38 files
  ok 2 test case passes
  ok 3 test case passes
  ...  (54 more lines, among them:)
FAILED test/billing/invoice_test.exs:88 total includes tax
  expected 112.50, got 100.00
  ...
Finished in 4.2 seconds: 214 tests, 1 failure
```

becomes (shortened)

```
Running 214 tests across 38 files
  ok 2 test case passes
  ok 3 test case passes
[... 13 lines elided ...]
FAILED test/billing/invoice_test.exs:88 total includes tax
  expected 112.50, got 100.00
[... 15 lines elided ...]
  ok 34 test case passes
  ...
Finished in 4.2 seconds: 214 tests, 1 failure
[ixway: kept 31 of 60 lines; the full output is available through the ixway_retrieve tool, marker ixr-2ffe2b4cc4dd2036c418e837]
```

**Lossy.** The elided lines are not sent. The model can fetch the whole
original with the `ixway_retrieve` tool and the marker, which needs
[retrieval](#retrieval) on and the client connected to it. A short output
dense with error words is left whole, and so is a block already carrying a
marker.

**When not to use it.** Leave it out when the client cannot call
`ixway_retrieve`, or when tasks depend on reading whole outputs line by line,
such as reviewing a full file listing.

### sampling: long lists {: #method-sampling}

**Applies to** a JSON array of more than eight items, a JSON object holding
one, or long plain text, at least 1,024 bytes in all. It reaches the JSON
that `json_array` cannot fold, such as records whose keys differ, and arrays
inside larger objects.

**What it does.** It keeps a budget of about 15 items. Unusual items are
kept first, even past the budget: an item mentioning an error, a value far
from the rest of its field, a field most items lack, or a sudden jump in a
numeric series. The rest of the budget goes to the first few items, the
last few and an even spread between. Exact duplicates count once. The kept items stay in their original order and
form, followed by one entry saying how many were dropped and the marker.

```
[{"id":1,"sku":"SKU-1001","status":"ok","stock":47},
 {"id":2,"sku":"SKU-1002","status":"ok","stock":43},
 ... (40 records)
 {"id":27,"sku":"SKU-1027","status":"ok","stock":0},
 {"id":33,"sku":"SKU-1033","status":"error: sync failed","stock":40},
 ...]
```

becomes

```
[{"id":1,"sku":"SKU-1001","status":"ok","stock":47},
 {"id":2,"sku":"SKU-1002","status":"ok","stock":43},
 ... (16 records kept, including 27 and 33)
 {"id":40,"sku":"SKU-1040","status":"ok","stock":45},
 {"_ixway_elided":24,"retrieve":"[ixway: kept 16 of 40 items; the full output is available through the ixway_retrieve tool, marker ixr-…]"}]
```

Long text is sampled by lines and rendered like `extractive_text`.

**Lossy.** Dropped items are not sent; the marker redeems them, as for
`extractive_text`. The JSON is re-encoded without spacing.

**When not to use it.** Leave it out when tasks need every row, such as
counting or totalling a list, or when the client cannot call
`ixway_retrieve`. If `json_array` is also allowed, list it first, so a
uniform array is folded without loss before it is sampled.

## Retrieving folded originals {: #retrieval}
<!-- doc: summary="The retrieval channel lets a model fetch the exact bytes a lossy method elided, for the key that sent them." keys="shaping.retrieval" keywords="retrieval retrieve original ixway_retrieve mcp marker lossy elided bytes" access="configure_gateway" -->

**Retrieve original tool results** (`shaping.retrieval`) serves the retrieval
channel: one MCP tool, `ixway_retrieve`, at `POST /mcp`. It defaults to off.
Off, the endpoint is not served and no lossy method can be allowed.

When a lossy method elides content, the compressed block ends with a marker.
The model calls `ixway_retrieve` with that marker and receives the original
bytes.

- **The client must register the gateway as an MCP server.** ixway never
  injects the tool into a request's `tools`, which would change the head of
  the prompt-cache key, and never runs a hidden round the ledger would not
  see.
- **Only the key that sent the bytes can retrieve them.** A miss and a refusal
  look the same to the caller.
- **Originals are held in node memory** while the conversation keeps sending
  the block. Each turn refreshes them, and they expire 30 minutes after the
  block was last seen. A retrieval that lands on another node asks the
  connected peers.
- **The store refuses rather than evicts.** When it is full (by default
  10,000 entries or 256 MB per node), a new block is forwarded uncompressed
  for that turn. Evicting would strand a marker the model already holds.

Turning retrieval off does not stop a live lossy session, which keeps its
methods. Turning compression off does.

## Time budget, ceilings and the breaker {: #budget-and-breaker}
<!-- doc: summary="The per-request time budget, the block size ceilings it implies, and the breaker that pauses compression after repeated failures." keys="shaping.deadline_ms shaping.max_block_bytes shaping.breaker_threshold shaping.breaker_cooldown_ms" keywords="deadline time budget timeout max block bytes ceiling breaker failures pause cooldown" access="configure_gateway" -->

**Compression time budget** (`shaping.deadline_ms`) defaults to 20 ms. The
work for one request runs under this deadline. If it is missed, the work is
stopped, the client's bytes go upstream and the breaker counts a failure.

Two ceilings decide whether a block is offered to a method at all. Both depend
only on the block's size and the method list, so a declined block is declined
the same way on every turn and every node.

- **Maximum block size** (`shaping.max_block_bytes`) defaults to 131,072
  bytes (128 KB). A larger block is never offered to any method.
- **Each method's own ceiling** is the largest block its declared cost per
  byte fits into one third of the deadline, capped at the maximum block size.
  At the defaults that is 18,518 bytes for `json_array` and 83,333 for
  `diff`. `Ixway.Shape.block_ceiling/1` computes it.

A decline is preferred to a timeout, which depends on how loaded the node
was and so sends one turn of a compressed session upstream uncompressed: a
prompt-cache miss. Raising the time budget raises every method's ceiling up to
the maximum block size. Changing either value applies at once and can change
the verdict for blocks near a ceiling, a one-time miss for live sessions. The
ceilings bound one block, not a request with several large new blocks; the
deadline and breaker cover that.

**Failures before pausing** (`shaping.breaker_threshold`, default 5) and
**Pause after failures** (`shaping.breaker_cooldown_ms`, default 30,000 ms)
set the breaker. After that many consecutive failures (a missed deadline, or a
method that raised), the node forwards every request uncompressed for the
cooldown. The first request after it tries again, and a success resets the
count. The breaker is per node.

## Measuring compression savings {: #measuring-savings}
<!-- doc: summary="How compression savings are counted, when ixway may call count_tokens to measure them, and why they are not in the savings ledger." keys="shaping.measure_savings" keywords="measure savings count_tokens tokens saved estimate measured diagnostic shape savings" access="configure_gateway" -->

A background step turns each compressed block's sizes before and after into
tokens and dollars.

- **Estimated** by default, from a characters-per-token rule over the bytes.
- **Measured** when **Measure token savings** (`shaping.measure_savings`) is
  on. It defaults to off. ixway then calls the provider's `count_tokens` on
  each block's original and compressed forms. This is an upstream call the
  client never made, so it also needs an Anthropic-dialect backend that
  supports `count_tokens` and holds credentials of its own, never the
  client's. Each block is measured once.

A request's savings method reads `measured`, `estimated` or `mixed`. The
dollar figure prices each block at the cache-read rate if it sat in the
provider's cached prefix, and at the input rate otherwise. It is null, never
zero, when the request is unpriced.

These figures are diagnostics. They are not part of the savings ledger. The
[savings baseline](pricing.md) re-prices the request's actual usage, which
compression has already reduced, so compression lowers both sides of that
comparison.

## Prompt cache {: #prompt-cache}
<!-- doc: summary="Provider prompt caching: what it does to a request, what it costs, the evidence it needs, how sessions pick it up, and the marker limit." keys="prompt_cache.enabled prompt_cache.provider_limit" keywords="prompt cache provider cache marker cache_control breakpoint evidence discipline limit write premium read cheaper" access="configure_gateway" -->

Providers can cache the start of a prompt. When a later request begins with
the same bytes, the provider reads that part from its cache instead of
processing it again: it is billed at a much lower rate than ordinary input,
and the response starts sooner. Writing an entry costs more than ordinary
input, and an entry expires a few minutes after it was last read.

Anthropic caches only up to a marker in the request (`cache_control`). Many
clients place their own markers; Claude Code does. **Provider prompt caching**
(`prompt_cache.enabled`) lets ixway add a marker when the client sent none,
remove markers over the provider's limit, and set OpenAI's cache controls
([below](#openai-cache-controls)). It defaults to off. It never changes which
model or backend serves a request.

**Provider cache-marker limit** (`prompt_cache.provider_limit`) defaults to 4,
Anthropic's limit; a request over it is refused by the provider. When a
request carries more markers than this, ixway removes the oldest per-turn
markers until it fits. If there are not enough per-turn markers to remove,
the request is forwarded unchanged.

### What happens to a request {: #prompt-cache-example}

Take a client that sets no cache markers and sends the same 20,000-token tool
list to Anthropic at the start of every turn.

- **Off.** ixway forwards the request unchanged. Anthropic caches nothing, and
  every turn pays the full input rate for those 20,000 tokens.
- **On, with accepted evidence.** ixway adds one `cache_control` marker (where
  it goes is the [placement](#anthropic-placement)). The first turn writes
  the tool list to the cache at the write rate. Each later turn within the
  lifetime reads it at the read rate and starts responding sooner. Everything
  after the marker is billed as usual.
- **A client with its own markers**, such as Claude Code, gets no extra marker.
  Its markers are kept, and trimmed only if they exceed the limit.

Each request's ledger row records what ixway did (for example `marked`,
`preserved` or `trimmed`), and the provider's reported usage says what was
written and read. The Prompt cache page under Cost shows the result.

### Prerequisite: accepted evidence {: #prompt-cache-evidence}

The switch alone changes nothing. Each policy, meaning a provider, a placement
and a lifetime, must also be listed in an accepted evidence file,
`priv/prompt_cache_evidence.json`. Each entry records a measurement on real
traffic showing that the policy did not raise the cache-miss rate and did not
shrink the share of input read from the cache. ixway reads the file at boot,
never per request, and never writes it.

The open-source build ships no evidence file, so on a default install the
switch changes no request. Until evidence covers the current settings, the
Prompt cache group reads "Requested · awaiting accepted evidence". Changing
the placement or the lifetime needs evidence for the new combination;
without it, ixway stops placing markers from the next request.

### How sessions pick it up {: #prompt-cache-sessions}

- A session's treatment is decided at its first request and kept, per key,
  dialect and session, until it has been idle for 24 hours. Turning the
  switch on reaches sessions that start afterwards, so a live session's cache
  entries are not disturbed. Turning it off applies to every session from the
  next request.
- A session first seen while the switch was off stays untouched after it is
  turned on.
- `count_tokens` calls, sessions the client did not name, and dialects other
  than Anthropic Messages, OpenAI Chat and Responses are passed through.
- A routing policy with `cache_discipline: false` opts its sessions out.
- A client's own cache controls are kept.
- A request translated to another dialect is never edited. Settlement records
  `translation_unapplied`.

### Should I turn it on? {: #prompt-cache-recommendation}

- **Yes,** when clients that do not place their own markers send long,
  repeated prompt starts, such as large tool lists or system prompts, and you
  have accepted evidence for the policy.
- **It does little** for clients that already place markers. For them only
  the marker limit applies.
- **The risk is cost.** A cache write that is never read costs more than
  sending the same input plainly. Short sessions, and turns further apart
  than the cache lifetime, write without reading. The evidence requirement
  exists to show that this did not happen on your traffic.
- After turning it on, watch the Prompt cache page under Cost: cache reads
  should rise and cache writes should stay well below them.

## Anthropic cache placement {: #anthropic-placement}
<!-- doc: summary="Where ixway places an Anthropic cache marker when the client sent none, and the 5-minute or 1-hour lifetime." keys="prompt_cache.anthropic_mode prompt_cache.anthropic_ttl" keywords="anthropic cache placement last_tool automatic ttl lifetime 5m 1h cache_control ephemeral" access="configure_gateway" -->

When prompt caching is on and an Anthropic request carries no cache markers,
ixway adds one. **Anthropic cache placement** (`prompt_cache.anthropic_mode`)
decides where. It defaults to `last_tool`.

- `last_tool` marks the last tool definition. Anthropic then caches the tool
  list, often the largest part of a request that never changes. The system
  prompt and the messages are billed as usual. A request with no tools gets
  no marker.
- `automatic` adds one top-level marker. Anthropic places the breakpoint
  itself and moves it forward as the conversation grows, so earlier turns
  can be read from the cache as well. More is cached, and more is written on
  each turn.

**Anthropic cache lifetime** (`prompt_cache.anthropic_ttl`) defaults to `5m`:
an entry lasts five minutes after it was last read. `1h` keeps it for an hour
at a higher write rate. Choose `1h` only when the same prefix comes back at
intervals longer than five minutes but shorter than an hour, such as a person
returning to a session between tasks. Pricing keeps the five-minute and
one-hour write rates apart, and a write with no stated lifetime is priced at
the generic `cache_write` rate, never as a five-minute write.

Both settings apply from the next request, live sessions included. Each
combination needs its own accepted evidence: changing either to a
combination without evidence stops ixway placing Anthropic markers.

## OpenAI cache controls {: #openai-cache-controls}
<!-- doc: summary="The two OpenAI controls: a stable cache key for older models, and explicit cache writes on GPT-5.6 and later Responses requests." keys="prompt_cache.openai_key_enabled prompt_cache.openai_explicit_enabled" keywords="openai prompt_cache_key explicit cache write breakpoint gpt-5.6 responses older models developer prefix" access="configure_gateway" -->

Both controls apply only to requests sent to the native OpenAI API, and each
needs **Provider prompt caching** on as well as its own accepted evidence.
Managed Codex, translated traffic and OpenAI-compatible endpoints are never
edited, and a client's own setting is always kept. Turning either on reaches
sessions that start afterwards; turning either off applies from the next
request.

**OpenAI older-model cache key** (`prompt_cache.openai_key_enabled`) defaults
to off. For models before GPT-5.6, a `prompt_cache_key` helps OpenAI send
requests that share a prefix to the same cache. When the client set none,
ixway adds one built from the virtual key and the session, so every turn of a
session carries the same key and a later turn can read what an earlier one
wrote.

**OpenAI explicit cache writes** (`prompt_cache.openai_explicit_enabled`)
defaults to off. It applies to GPT-5.6 and later on the Responses API, where
a request can say exactly where caching stops. ixway sets explicit-only
caching and places one breakpoint at the end of an opening developer message
of at least 4,096 bytes of text, the part most likely to repeat. A request
without such a message is sent in explicit mode with no breakpoint.

> In explicit mode, a request with no breakpoint neither reads nor writes the
> provider cache. It skips the write premium for a prefix unlikely to be
> reused, and gives up any read.

Turn it on only when your traffic's long, stable part is an opening developer
message; for other traffic it can switch cache reads off. A client that sets
`prompt_cache_options` or its own breakpoint is left unchanged. The ledger
records `explicit_marked`, `explicit_skipped` or `preserved`, and the
provider's reported usage says whether a write or read happened.

## Response cache {: #semantic-cache}
<!-- doc: summary="The response cache answers an exact repeat of an eligible request from memory, without a provider call; what qualifies, and the stale-answer risk." keys="semantic_cache.enabled semantic_cache.threshold semantic_cache.lookup_timeout_ms semantic_cache.max_candidates" keywords="response cache semantic cache exact reuse repeat identical request stored answer stale five minutes local backend similarity embedding threshold" access="configure_gateway" -->

**Response cache** (`semantic_cache.enabled`) answers a request from memory
when it exactly repeats an earlier one, without calling the provider. It
defaults to off. The key's name says `semantic` for historical reasons: the
gateway matches exactly, never by similarity, and needs no embedding service.

**Similarity threshold (no effect)** (`semantic_cache.threshold`, default
0.95), **Cache lookup timeout (no effect)** (`semantic_cache.lookup_timeout_ms`,
default 10 ms) and **Cache candidates (no effect)**
(`semantic_cache.max_candidates`, default 32) tune a separate similarity lookup
that also needs an embedder and accepted quality evidence. The gateway does not
use it, so these three have no effect on the response cache; their labels say
so. The header `x-ixway-semantic-cache` keeps its name for compatibility too.

### What happens to a request {: #semantic-cache-example}

A script sends the same non-streaming request (same key, model, messages and
parameters) to a local Ollama backend twice, a minute apart.

- **Off.** Both requests go to the backend.
- **On.** The first goes to the backend, and its response is stored. The
  second is answered from memory at once: the same response bytes, with the
  header `x-ixway-semantic-cache: hit`, and a ledger row with zero new
  provider usage that names the request the answer came from. When that
  request was priced, its price is recorded as the cost avoided; otherwise
  the avoided cost is unknown.
- **Still a miss:** any change to a message, a parameter such as
  temperature, the model or the key; more than five minutes since the
  stored answer; a streaming request.

A miss costs one in-memory lookup.

### What it needs before it runs {: #semantic-cache-requirements}

Turn the switch on. Only requests where replaying an earlier answer is safe
are cached. A request qualifies only when all of these hold:

- It is not streamed, and it is Anthropic Messages or OpenAI Chat.
- Its body is at most 64 KB.
- It carries no tools, tool calls or tool results, no reasoning, and nothing
  that refers to state outside the request, such as a previous response id,
  a file, or an image or document given by address.
- Its backend has no credentials: no API key, no rotating credentials, no
  subscription or Codex account. In practice that is a local engine.
- The response is complete text with a normal stop.

Coding agents such as Claude Code stream and send tools, so their requests
never qualify, and neither does any request to a hosted provider. The key,
its budget and its permissions are checked again before a stored answer is
returned, as for any request.

### How a lookup works {: #semantic-cache-lookup}

Everything about the request must match: the whole parsed body, the virtual
key, the backend and model, the deployment, what ixway did to the request on
its way out (compression, cache markers), the protocol headers and the cache
version. A change to any of them is a miss. Entries are per key and held in
each node's memory, so a repeat that lands on another node misses.

Each node keeps at most 1,000 entries of at most 256 KB each, for five
minutes, evicting the oldest first. At most eight writes wait at a time;
beyond that, a response is not stored. Concurrent misses for the same request
all go upstream.

### What it risks {: #semantic-cache-risks}

- **Stale answers.** A repeat within five minutes gets the earlier answer even
  if the world changed: the current time, a build's status, a page that was
  edited. Keep the cache off for workflows that need a fresh answer every
  time.
- **Deliberate repeats.** A client that resends a request to get a different
  sample gets the same answer back.
- **Memory.** Up to 1,000 entries of 256 KB on each node.

### Should I turn it on? {: #semantic-cache-recommendation}

- **Yes,** when scripts, evaluations or batch jobs send identical
  non-streaming requests to a local backend and an answer up to five minutes
  old is acceptable.
- **No benefit** for interactive coding agents or hosted providers, whose
  requests never qualify.
- **Leave it off** for anything that samples for variety or asks about a
  changing world.

## Who may change what {: #who-may-change-what}
<!-- doc: summary="Gateway › Optimization needs configure_gateway, which owners and operators hold; the environment layer outranks the store." keys="" keywords="permission configure_gateway owner operator environment locked who access" access="configure_gateway" -->

Gateway › Optimization admits on `configure_gateway`, which owners and
operators hold. Finance and security admins cannot change it.

Every setting here resolves environment first, then the settings store, then
the default. A value set by an environment variable cannot be
changed from the interface. None needs a restart. Turning compression or
prompt caching on, and changing the compression methods, reach only sessions
that start afterwards; every other change, including turning a switch off,
applies from the next request. How the layers work is on
the [how ixway is configured](how-ixway-is-configured.md) page, and role
presets are on the [access](access.md) page.
