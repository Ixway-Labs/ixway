# Session fixtures — recorded Claude Code traffic, redacted

These fixtures exercise block hashing, the prefix graph, accretion and
attribution against recorded harness traffic. The two Claude Code corpora were
**recorded deliberately** as public test material, and exported from
`raw_captures` with `mix ixway.export_fixtures`.

## How they were recorded

Claude Code **2.1.332**, two sessions, on throwaway public work, through a
capturing Ixway instance:

- **A clean environment.** A fresh `HOME` and `CLAUDE_CONFIG_DIR` with no
  `CLAUDE.md`, auto-memory, skills, plugins, hooks or status line; a neutral
  git identity; and the working directory a throwaway repository of invented,
  public content. Background traffic stayed on, so the quota probe and the
  session opener are real client behavior.
- **Synthetic MCP servers.** `--strict-mcp-config` admitted only two local stdio
  stubs authored for the recording, `samplehub` and `samplestock`, giving
  `mcp__samplehub__*` and `mcp__samplestock__*` (54 tool definitions between
  them). No hosted connector was involved, so no tool definition belongs to a
  real account, and none carries the `mcp__claude_ai_` prefix that only a
  claude.ai-hosted connector produces. Tests that need that spelling build it
  inline.
- **Keyed redaction with a discarded key.** Every export is redacted under a
  random per-export key that is never written down, so a guessed value cannot
  be confirmed by redacting the guess. The corpora were exported separately and
  their redacted text is not comparable between them.
- **Tool prose redacted.** Tool names and schemas stay; every description,
  title and example string, in built-in and stub tools alike, is replaced with
  same-length filler.

The corpora are the redacted exports as committed; nothing was edited by hand.
They were exported before the redactor checked positions, so they differ from
the contract below:

- their provider ids and thinking signatures are the recorded ones, which a new
  export replaces;
- their tool schemas still show `pattern` and `default` values (all from
  built-in or stub tools);
- their manifest paths still show the query string `beta=true`;
- some values that a new export would keep, such as `usage.service_tier` and a
  system message's `output_config.effort`, are filler;
- their manifest notes carry the earlier wording.

## Redaction contract

Everything here is redacted by `Ixway.Observe.Redactor`, which preserves the
four properties the derivation code actually reads:

| Preserved | Why |
|---|---|
| Byte length | L1 attribution estimates tokens from character length |
| Content identity across requests | The prefix graph compares block hashes; repeated content must stay repeated |
| Whitespace positions | Line structure survives; it shows the text's shape (line and paragraph lengths), not its words |
| Schema: field names, and protocol values such as `type`, `role`, id prefixes, tool names and `cache_control` in the positions where a dialect defines them | Every parser downstream dispatches on these |

and masks everything else. `Ixway.Observe.Redactor.Positions` lists the
positions for Anthropic Messages, OpenAI Chat Completions and OpenAI Responses,
and what a value in each must look like. A value is masked when its field isn't
listed for the object it sits in, or when the value isn't what that field
holds. The same word means nothing elsewhere: a `name` on a user message or
an `id` inside `user`, `metadata` or a tool's input is masked. A `type`, stop
reason or status the list doesn't know yet is masked too, so extend the list
when a client starts sending a new one. The export prints the `type` values it
masked in objects a protocol defines, on the terminal only, so a missing one
shows up.

Filler keeps space, tab, carriage return and newline and replaces every other
byte with a letter or digit. A masked number gets new digits; an integer keeps
its sign and digit count, and only a lone digit can become zero. Booleans and null stay. A UUID in a manifest id or in
`metadata.user_id` becomes another UUID, and that field's JSON string stays
JSON. What survives is the shape of each text (its length, repetition and line
structure), the schema, and the names, protocol numbers and times described
below.

A JSON request is redacted from the request root, and a JSON array as a list of
requests. A body that is not JSON becomes same-length filler. Responses follow
the same rule from the response root. A response with a `data:` field at the
start of a line is a stream, and each frame's data is redacted the same way,
with a text or tool-call arguments sent in pieces handled as one value; only the
`[DONE]` terminator is kept as written. Every request body and
every stream event in these corpora is a JSON object. The export rebuilds each
stream's framing: every frame is written back as its `event:` (masked unless a
protocol defines the name) and a `data:` field for each line of its data. SSE
comments and `id:` fields are dropped, and JSON data is re-encoded on one line.
Only `--raw` (below) skips redaction. Filler is expanded from a keyed hash of the *whole*
string rather than per word, so it is not a substitution cipher.

Exports use a random per-export key that is never written down, and redact
streamed text per content block (Anthropic), choice field (Chat Completions),
output part (Responses) or candidate (Gemini). Redaction is deterministic *within*
one export: identical text maps to identical filler, which is what keeps the
prefix graph, and the response-to-replay identity the tests check, intact.

**Tool names are kept; their text is not.** The tool `name`, property names,
`enum`, `const` and `required` values, `$ref` JSON pointers, `type`, known
`format` names, numeric limits and the JSON skeleton are verbatim, because
harness detection, tool classification and the composition drill read them. A
structured-output schema keeps the same except its `enum` and `const` values,
which are masked. A property or definition name follows the rule for object
keys below. One that is masked is masked alike in `properties`, `$defs`,
`required` and `$ref`, so they still match. Every `description`,
`title`, `default`, `pattern` and example string, in the tool and inside its
`input_schema`, is replaced with filler of the same decoded byte length
(whitespace survives; punctuation becomes filler too). The pretty-printed JSON
can be slightly shorter than the original, because an escaped character such as
`\"` (two bytes in JSON) becomes a single letter. The definitions remain a
large, stable, high-reuse component for the L2 `count_tokens` memoization case.
Because the prose is filler, the ISO-8601 example dates that the previous
recording's tool descriptions carried **do not survive**: nothing in these
corpora is flagged by `Ixway.Observe.VolatilePrefix`, and
`VolatilePrefixCorpusTest` covers dated schema examples on a synthetic
definition instead. The 54 MCP definitions are the recording stubs' own, not an
account's, so there is nothing to replace by hand.

**Ids and thinking signatures are keyed filler.** An `id`, `tool_use_id` or
`call_id` keeps only a known prefix (`msg_`, `toolu_`, `call_`, and forms such as
`resp_ixway_` or `toolu_bdrk_`); the rest is replaced, and so is all of an id
with any other prefix. Identity between a response and the later request that
replays it holds: a `tool_use` id in a response is the id its `tool_result`
carries in the next request. An id with fewer than 16 bytes after its prefix
grows to 16, so that short ids stay distinct. A `signature` keeps its length,
and one streamed in pieces still joins to the one the client replays, but it is
no longer the provider's and can't be sent back to it. Session ids in `metadata.user_id`, manifest ids and request ids
are keyed filler. Manifest `requested_at` values are the capture times,
unshifted.

**Usage numbers are verbatim.** They are measurement, not content, and
prefix-delta attribution is tested against exactly these values. So are the
other numbers the protocols define, such as `max_tokens`, block indexes and
error codes of up to five digits, and a response's `created`, `created_at` and
`completed_at` times.

**The manifest path keeps its parameter names.** In `/v1/messages?user=…` the
path stays, a parameter name follows the rule for object keys below, and every
value is masked.

**Field names are verbatim, values are not.** A tool input redacts to
`{"description": "bpq4uib 8bnmjlrcflq", "subagent_type": "ax5haue"}`: the
schema survives because every parser downstream reads it, the content does not.
A key that doesn't read like a field name (a question, a path, an address) is
masked, and so is one shaped like a credential, a UUID, a number of seven or
more digits or a random identifier. `Ixway.Observe.Redactor.Names` gives the
rule, and what it misses. Any other word used as a key is kept, `alex_sample`
included.

**Streamed tool arguments are re-fragmented.** A tool call streams its arguments
(`input_json_delta` in these corpora) as JSON fragments, and a fragment is not valid JSON on its own, so redacting one
in isolation destroys the structure and the input stops reassembling into a
map. The exporter joins the fragments per block, redacts the decoded object,
re-encodes, and re-splits. **Frame count is preserved** so multi-fragment
reassembly is still exercised. The fragments keep their sizes when the redacted
JSON has the size of the original; when it doesn't, it is split into fragments
of about the same length. Nothing depends on where they end.

Arguments from a damaged stream are redacted as text and don't reassemble,
because a value could otherwise end up where a field name was. A stream counts
as damaged when one call's joined arguments aren't a JSON object or list
(empty ones are fine), a frame's data isn't one either (`[DONE]` aside), a list
of choices or calls, a call or an argument fragment is of the wrong kind, or a
Responses `sequence_number` is out of order. So a stream cut short in the middle of one call has the arguments of
its other calls redacted as text too. Frames that are swapped, lost or emptied
without such a trace can only be noticed by their sequence numbers, which Chat
Completions, Anthropic and some Responses streams don't carry. Fragments that
arrive in another field or under another event type can't be noticed at all.
That is accepted, because a stream arrives in order on one connection. The
export prints one line that names the files whose arguments don't reassemble.

**`chunk_timings` are omitted.** They are byte offsets into the original
response body, and redaction re-encodes it. Carrying them over would ship
offsets pointing at the wrong bytes. Timing-sensitive tests use
`../anthropic_wire/`, which is stub-provider output and needs no redaction.

## Shapes the 2.1.332 client no longer sends

Two request shapes in the previous recording (2.1.220) are absent from these
corpora, and the tests that guarded them use small **inline synthetic request
envelopes** in the same tests, with a comment saying so, rather than anything
added to the recordings:

- **Utility one-shots** — tool-less `max_tokens: 64` requests with
  `stop_sequences` (`classify_test.exs`, `attribute_test.exs`'s repeat rule,
  `prefix_graph_test.exs`'s partition ablation).
- **`count_tokens` calls** — a probe by endpoint, with no usage
  (`classify_test.exs`, `prefix_graph_test.exs`, `attribute_test.exs`).

The 2.1.332 stream also carries no `usage.iterations` array, so the
message-iteration normalization is tested on a synthetic stream
(`replay_test.exs`, `compaction_test.exs`). There is no `<system-reminder>`
text, compaction phrase or errored tool call either: redaction destroys the
first two, and every Bash result here succeeded (the tests flip `is_error` on a
row when they need one). No two turns have byte-identical digests, so tests of
one label under two anchors add a twin turn (`Ixway.TreeCorpus.add_twin_turn/0`).

## `cc-2.1.332-subagent-compaction` (session 1)

One session, 15 exchanges, about five minutes. This is the primary corpus,
reached through `Ixway.TreeCorpus` and `Ixway.TreeSnapshot`.

| Exchanges | What they are |
|---|---|
| 1 | Quota probe: `max_tokens: 1`, no system blocks, answered 429 (no usage) |
| 2 | Session opener: structured output (`json_schema`), 3 system blocks, no tools |
| 3, 4, 10, 11, 14 | Main loop: 80 tool defs (26 built-in + 54 MCP), history growing 2 → 12 messages; 3 issues the one `Agent` call, 4 carries its result |
| 5, 6, 7, 8, 9 | **Subagent** (`agent_id` set, 68 tool defs, own chain 5 → 9): four `Bash` calls, results of 24,999 / 9,010 / 259 / 417 characters, the largest replayed in four requests |
| 12, 13 | **Cancelled stream and its resend**: the same 10-message body twice; 12 is `client_cancelled` with partial usage (no output count), 13 the complete answer (12,224 output tokens) |
| 15 | **Compaction** (`/compact`): the summary prompt appended to the history (identified by position and shape; the phrase is destroyed by redaction, so it classifies `:main`) |

Prefix graph: roots at 2 (opener), 3 (main loop, a `tools_change` against the
opener) and 5 (subagent); every other request extends its predecessor, with 12
and 13 both extending 11 and 14 extending 13. Structural features: 1h
`cache_control` breakpoints on system blocks, `thinking` blocks with
signatures (every `thinking_delta` is an empty string while usage bills the
tokens), `context_management` (`clear_thinking`, `keep: "all"`),
`output_config`, interleaved `tool_use`/`tool_result` pairs, and
`metadata.user_id` carrying identity as a JSON string.

## `cc-2.1.332-content-bridge` (session 2)

One session, 15 exchanges, about three minutes. It exists for one property the
primary corpus lacks: **a prefix root that carries an earlier response in its
prompt**, the evidence `Ixway.Observe.ContentBridge` reconstructs identity
from, and for the **bench body**: its last request is the heavy
tool-result-carrying turn `Ixway.Bench.Rig` and `bench/budget.json` use.

| Exchanges | What they are |
|---|---|
| 1 | Quota probe (429, no usage) |
| 2 | Session opener, carrying a 25,189-character public text block (29.7 KB request) |
| 3 – 11 | Main loop, 80 tool defs, Bash-only turns, history growing 2 → 18 messages; tool results of 2,399 / 3,798 / 5,499 / 349 characters; thinking on |
| 12 – 15 | After a **resume with a changed tool set** (`--mcp-alt --continue`: `samplestock` dropped, 71 tool defs). 12 is a new prefix root (`tools_change`) that replays an earlier assistant text of more than 200 characters; 13 – 15 extend it, adding results of 7,198 and 8,999 characters |

Exchange 15 is the bench body: 373,029 bytes, 26 messages, exactly six
plain-text `Bash` `tool_result` blocks (2,399 / 3,798 / 5,499 / 349 / 7,198 /
8,999 characters, none an error), five past `extractive_text`'s 1,024-byte
floor.

Seeded headerless, it reconstructs into **3 sessions with content bridging and
4 without** — the A/B that `Ixway.Observe.ContentBridgeCorpusTest` pins, and
the only way to tell "bridging helped" from "this corpus was easy". (4 roots
without: the 429 probe, the opener, the main loop and the post-resume
request; bridging joins the last to the main loop.) The 3-versus-4 result is
the same as the previous recording's, reached from different traffic.

Two things had to be fixed before the earlier version of this corpus measured
anything, both worth not re-learning:

- **Seeding stored only input blocks.** Content bridging compares a prompt
  against an earlier *response*, so with no output blocks on disk it found
  nothing and the test passed vacuously. The seeding now mirrors settlement in
  both directions and lives in `Ixway.SessionFixture.seed/2` so there is one
  copy.
- **Seeding used a synthetic one-second cadence.** The prefix scan is
  time-bounded, so compressing minutes of work into seconds resolved edges the
  real traffic never had. Seeding now uses the manifest's captured
  `requested_at`.

## What the previous recording's findings turned into

**1. Content representation drifts between requests for the same logical
message — still true.** In both sessions a message is sent as
`content: [{"type":"text","text":…}]` on its first request and replayed as a
bare `content: "…"` string afterwards (for example the injected
`role: "system"` message at index 1: a one-element list in exchange 3, a bare
string from exchange 4; later user messages likewise). Verified against the
committed bytes. A block hash taken over the wire representation sees a
cosmetic re-serialization as a different block and breaks the prefix chain, so
blocks must be canonicalized to a normal form before hashing: a bare string has
to produce the same block sequence as the equivalent single-element `text`
list (`BlocksTest`).

**2. Claude Code sends `role: "system"` messages inside `messages` — still
true.** Every tool-bearing request in both sessions carries one at index 1
(13 requests per session), and the subagent's later requests a second at index
4. Not part of the documented Anthropic Messages API, which admits `user` and
`assistant`. The open-list rule applies: carry it, do not reject it.

**3. The billing-header suffix hypothesis — partly supported, still not
relied on.** The `x-anthropic-billing-header` system block (`system[0]`, 70
characters on the opener and main loop, 91 on the subagent) is, within each
session, one constant string per request class: the opener, the main loop (also
across the resume) and the subagent each have their own block, identical on
every request of the class (13 main-loop requests in session 2, 8 in session 1,
5 subagent). That is read off the redacted text, whose equality implies
equality of the original, but the suffix itself is unreadable, the keyed
redaction makes the two sessions incomparable, and there are no utility
one-shots to test the fourth class. So "constant per class within a session"
holds on n = 2; stability across builds and sessions, and the utility class,
are untested. Keep the English matcher as the fallback either way.

## Regenerating

    mix ixway.export_fixtures --list
    mix ixway.export_fixtures --session <uuid> --name <dir>

Without `--name`, the directory is named after the masked session id. The task
refuses a directory that already holds an export, so files of an earlier run
can't end up under a new manifest. With `--raw`, pass `--name` when the session
id isn't a plain file name. To replace a corpus, delete or move its
directory first, and give a `--raw` export a directory of its own.

`--raw` skips redaction for local diagnosis. Output of `--raw` must never be
committed. Record on throwaway public work in a clean environment, as above,
and check an export for home directories, user names, e-mail addresses,
hostnames and account or device ids before committing it. Redaction doesn't
replace that review: tool, property and model names, the `enum` and `const`
values of tool schemas, object keys, query parameter names and the manifest's
paths and backend ids are kept as captured.

## `outputs-synthetic`

**Hand-authored, not exported, not redacted.** Seven exchanges in the Claude
Code wire shape carrying synthetic but well-formed locators — a `Write`, a
summary-line commit (`[feat/outputs 0123abc] …`), a `-q` commit read off
`git log --oneline -1`, a `git push` naming `github.com:example/repo.git`, a
`gh pr create` whose result is `https://github.com/example/repo/pull/1`, and
one failed commit. It exists because the redaction contract above destroys
every locator, so ADR-0067's output parsers can have no golden on the real
corpus. Seeded by `Ixway.OutputsCorpus`; the system prompt's `<env>` block
names a `/Users/someone/…` cwd so the privacy tests have a username to
prove absent from every stored row.
