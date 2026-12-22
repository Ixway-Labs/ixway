# Recording script: session 1 (records `cc-2.1.332-subagent-compaction`)

One Claude Code process, one conversation, about 17-20 requests, **all inside a
30-minute window** (the prefix graph's idle window is 30 min). Budget 15-20 min of
wall clock; do the steps without long pauses. Repo: `catalogue-notes`
(`/Users/Shared/ixway-recording/work/catalogue-notes`). Properties targeted: items
A1-A26, which `verify.py --session 1` checks afterwards.

Items marked **[check in dry run]** are inferences, not verified facts.

## 0. Before recording (once)

1. Run `setup-home.sh`, source nothing yet. Start the capture instance (see the
   "Capture instance" section of `README.md`) and set `ANTHROPIC_BASE_URL`.
2. **Log in once, outside the capture window**: `launch-claude catalogue-notes`, run
   `/login`, finish the browser flow yourself, then `/exit`. (Login traffic goes to
   Anthropic's auth hosts, not the gateway.) Never paste a token anywhere.
3. **Dry run** (recommended, not captured; use a throwaway capture database or just
   discard it). Run steps 1-7 once and check each **[check in dry run]** item below.
   In particular check, in the capture or with `mix ixway.export_fixtures --raw` locally:
   - the three utility one-shots appear (see step 2);
   - a quota probe (`max_tokens: 1`) appears right after launch and what status it gets;
   - tools in the main request: the 54 stub tools appear as `mcp__samplehub__*` /
     `mcp__samplestock__*` in full (not deferred behind a ToolSearch tool). The wrapper
     sets `ENABLE_TOOL_SEARCH=false` for this; if they are still missing, the installed
     Claude Code version needs a different switch;
   - `/rewind` and `/compact` exist under those names in the installed version.
   Then delete the dry-run capture so only the real run is exported.
4. Start a fresh capture window. Note the wall-clock time you start.

## 1. Launch and the quota probe (A8)

```
export ANTHROPIC_BASE_URL=<capture instance URL>
/Users/Shared/ixway-recording/bin/launch-claude catalogue-notes
```

Do **not type anything for about 20 seconds.** Claude Code sends a startup call with
`max_tokens: 1` (the "quota" probe) before the first prompt. It should show in the
capture as a request with no system and no tools. Status is not under your control:
a 429 is what the old corpus got, a 200 is fine. If it is 200 you mint the error
exchange in step 9.

## 2. P1: the opener and the subagent chain (A2-A5, A10, A16, A18)

Permission mode stays `default`. **When asked to approve a Bash or Agent call, choose
the plain one-time "Yes". Never choose "don't ask again" or switch modes**: the working
theory is that the three utility one-shots (A7) come from the per-tool permission
check; auto-approval would remove them **[check in dry run; if the one-shots only
appear in auto mode, record in that mode and note it in the README]**.

Type exactly this (one paragraph, ~1389 characters; paste it, do not retype):

```
Please do a read-only survey of this repository by delegating it to a subagent. Use the Agent tool with the general-purpose subagent type and give it a self-contained brief. The subagent must use only the Bash tool, one command per Bash call, run strictly one after another in exactly this order, and it must not use any other tool and must not modify any file. Command one: cat NOTES.txt. Command two: cat src/inventory.py. Command three: git log --oneline followed on the same call by wc -l on every tracked file (git ls-files | xargs wc -l). Command four: grep -rn TODO . --exclude-dir=.git. After the four commands the subagent should write its report: exactly five bullet points covering what the project is, how the notes file is organised, what the inventory module does, how many commits there are and who made them, and which TODO items remain open. Ask the subagent to quote one short phrase from each of the first two files so I can tell it really read them, to report the total line count that wc printed, and to say in one line which of the four commands produced the most output. When the subagent has finished, do not repeat its whole report back to me; just confirm that it came back, tell me the number of bullet points it produced, and name the command it said produced the most output. Keep your own reply to three sentences at most and use no bullet points of your own.
```

Expected: a session-opener title call (structured output) alongside the first main
request; the main model proposes one `Agent` tool call (input keys `description`,
`prompt`, `subagent_type`); the subagent runs four Bash calls in the order given; its
requests carry `x-claude-code-agent-id`. Four results of graded size: `cat NOTES.txt`
(25,000 bytes, **the >= 16 KiB result, A5**, re-sent in the three later subagent
requests), `cat src/inventory.py` (about 9 KB), the git log plus `wc -l` (under 1 KB),
the TODO grep (a few hundred bytes).

Approve each prompt as it appears. If the subagent runs two commands in one Bash call
or out of order, that is acceptable as long as there are **at least four Bash calls**
(`verify.py` checks >= 4); do not retry.

## 3. P2: text-only turn (A16 drift)

When P1 has finished, type:

```
Now summarize the subagent's findings in two sentences.
```

## 4. P3: long answer, cancel it, rewind, re-send (A1 cancelled stream, A20 branch)

Type exactly this (about 1312 characters, paste it):

```
I would like a long, careful, entirely self-contained piece of writing, and please do not use any tools for it; work only from what we have already discussed in this conversation. Imagine a new volunteer is joining a small community library on their first day and has to learn how the lending desk works, how holds and renewals interact, how fines are explained to patrons without causing offence, how the shelving trolley is sorted at closing time, and how a stocktake is organised across several aisles. Write it as a patient welcome handbook of at least eighteen numbered sections. Each section should have a short heading, then three or four full paragraphs of practical explanation, then a one-line summary beginning with the words In short. Use a warm, plain tone, avoid jargon, define every term the first time it appears, and give a small worked example in every section that involves counting, dates or money. Do not shorten it, do not ask me questions first, and do not stop after the first few sections; I want to read the whole thing from the first heading to the last summary line before I decide whether it needs changes. Number the sections clearly so I can refer to them later, and end with a short closing paragraph that wishes the volunteer well and mentions the closing-time routine once more.
```

Watch the answer start streaming. **After the first heading and a few lines of text
appear (about 3-5 seconds) press Esc once.** The stream is cut: that request becomes
`client_cancelled`. Then:

1. Press Esc twice (or type `/rewind`) to open the rewind list and select the P3 message.
   Choose **restore the conversation only** (not code; nothing was edited anyway).
   The P3 text is back in the input box.
2. Press Enter to send **P3 again unchanged** and let it **run to completion**.

Expected: two requests extending the same parent (the first cancelled), and a repeated
long user message. This reads as a "repeat group of two byte-identical turns";
the shape of the old corpus is inferred, not verified **[check in dry run]**.

If Esc does not produce a cancelled exchange (the response finished too quickly), the
fallback is to send P3 a third time and press Ctrl-C at once; the status must show as
cancelled in `manifest.json` (`"status": "client_cancelled"`).

## 5. P4 and compaction (A6, A9)

Type:

```
In one short paragraph, what was the first command the subagent ran?
```

Then, once it has answered, type `/compact` with no arguments and wait until the summary
is written and Claude Code returns to the prompt (about 40-60 s). Compaction sends the
whole history plus a user message starting `Your task is to create a detailed summary`,
with the same tools and system[0] as the main loop.

Then **wait a further 60 seconds without typing.** The old corpus had a `count_tokens`
call (`/v1/messages/count_tokens?beta=true`, one large user string) about 45 s after the
compaction; it probably sizes the new summary **[check in dry run]**. If none
appears, see "If something is missing" below.

## 6. Quit

Type `/exit`. Total elapsed since the quota probe must be **under 30 minutes**; if you
are over, re-record: a longer gap splits the prefix chain.

## 7. Export

See the "Capture instance" section of `README.md` for `export.sh`, then run
`verify.py <exported dir> --session 1`.

## 8. What the capture should contain (target counts, not pins)

| Class | Expected | Notes |
|---|---|---|
| Quota probe | 1 (plus maybe one after compaction) | `max_tokens: 1` |
| Opener (structured title) | 1 | |
| Main loop | about 6-8 | incl. the cancelled one and the compaction |
| Subagent | about 5 | 4 Bash calls plus the final report |
| Utility one-shots | 3 **[check in dry run]** | no tools, `max_tokens: 64` |
| Compaction | 1 | |
| count_tokens | 1 **[check in dry run]** | |

Counts will differ from the old 17; the tests are re-pinned to whatever this recording
produces, so aim for the **shape**, not the number.

## 9. If something is missing

- **No non-2xx exchange (quota probe returned 200).** The error exchange is required.
  Options, best first:
  1. Start a second short process *inside the same capture window and session*:
     `launch-claude catalogue-notes --model claude-no-such-model-0`, send `hi`. Claude Code
     gets a real 404 `not_found_error` from Anthropic. (Different request shape from the
     probe; `verify.py` only needs non-2xx + non-streamed JSON error here.)
  2. Same-shaped mint with curl: POST `$ANTHROPIC_BASE_URL/v1/messages?beta=true`, body
     `{"model":"claude-no-such-model-0","max_tokens":1,"messages":[{"role":"user","content":"quota"}],"metadata":{"user_id":"<same JSON string as the real requests, with this session's session_id>"}}`,
     using the same auth the capture instance's README documents for non-Claude-Code clients.
     Never read or copy the OAuth token Claude Code uses.
  Then re-pin the two `429` literals (`settlement_test.exs:201`, `replay_test.exs:135`).
- **No utility one-shots.** Check you did not choose "don't ask again" and that the mode
  is `default`. If still absent, accept it and re-pin the one-shot expectations; say so
  in the fixtures README (the explanation is a guess).
- **No count_tokens.** Not asserted by tests beyond seq pins; accept and re-pin.
- **Subagent never launched.** Rerun P1 with the first sentence "Use the Agent tool now."
- **MCP tools not in `tools[]`.** See step 0.3; do not proceed until they are.
- **Anything printed your real name, e-mail, home directory or hostname on screen**
  (e.g. a `git log` author): stop, discard the capture, fix the environment, redo.
