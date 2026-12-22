# Recording script: session 2 (records `cc-2.1.332-content-bridge`)

One Claude Code conversation recorded in **two process runs** separated by a resume.
Repo: `catalogue-guides` (`/Users/Shared/ixway-recording/work/catalogue-guides`).
Properties targeted: B1-B10, as checked by `verify.py --session 2`.

Why this shape: the old file's last request (the bench body, `013`) carried
**exactly six `tool_result` blocks**, a 25 KB opening user message, and exceeded
300,000 bytes; and its fourth prefix root was a **resume after a long gap** that
replays an earlier assistant message. Items marked **[check in dry run]** are inferences.

## Hard constraints for this session

- **Only the Bash tool.** Never Read, Edit, Write, Glob, Grep, plan mode, the Agent tool,
  TodoWrite, or an MCP tool. Read does not prompt for permission inside the working
  directory, so it can slip in: every prompt below says so, and you must check after each
  turn. If any other tool call appears, press Esc to cancel it, `/rewind` to before that
  prompt, and re-send it. (That adds a cancelled exchange; acceptable, but redo the session
  if it happens in the last two turns.) Do **not** deny a tool at the permission prompt: a
  denial creates an error `tool_result`, and the final request must contain no errors.
  Do not remove tools with `--disallowedTools`: that shrinks `tools[]` and the 300 KB size.
- **Exactly six `tool_result` blocks in total**, across both runs, all Bash, all plain
  text: no JSON files, no diffs (never `git diff`), no `ls -l` tables. Five are at least
  1,024 bytes, the largest is under 32,768 bytes, one is about 350 bytes.
- **No `/compact`, no subagent** in this session.
- Final request: **more than 300,000 bytes**. The stub tools supply about 143 KB; the
  rest is the built-in tools, system prompt, the 25 KB opener, and the results.

## 0. Before recording

1. `setup-home.sh` done and logged in (see `record-session-1.md` step 0).
2. `pbcopy < /Users/Shared/ixway-recording/work/catalogue-guides/paste-opener.txt`
   puts the 25,000-character opening text on the clipboard.
3. Dry run once through step 5 and check the **[check in dry run]** items, plus the final
   request size (step 7). If it is under 300,000 bytes, enlarge the stub: edit
   `/Users/Shared/ixway-recording/mcp.json` and add `"--pad", "2"` to each server's `args`
   (each pad step adds about 12 KB). Do the same in `mcp-alt.json`.

## 1. Run A: launch and quota probe

```
export ANTHROPIC_BASE_URL=<capture instance URL>
/Users/Shared/ixway-recording/bin/launch-claude catalogue-guides
```

Wait about 20 seconds without typing (quota probe, `max_tokens: 1`; its status is not
under your control; see "If something is missing" in `record-session-1.md` for a missing
error exchange).

## 2. P1: 25 KB opening message (opener, title call)

Type this one line, then paste the clipboard (Claude Code shows `[Pasted text ...]`; the
full text is still sent), then press Enter:

```
Below is a shared reference text. Read it and reply with exactly one sentence saying what kind of text it is. Do not use any tools.
```

Wait for the one-sentence answer. This also triggers the title call.

## 3. P2-P5: four Bash results (before the break)

One prompt each; wait for the answer before the next. Approve Bash prompts with the plain
one-time "Yes" (never "don't ask again").

P2:
```
Using only the Bash tool (never Read, Edit, Write or any other tool, and no plan mode), run exactly: cat docs/guide-1.txt   Then answer in a full paragraph of at least four sentences (over 300 characters): what does the first numbered paragraph say?
```

P3:
```
Using only the Bash tool (never Read, Edit, Write or any other tool, and no plan mode), run exactly: cat docs/guide-2.txt   Then answer in a full paragraph of at least four sentences (over 300 characters): how many numbered paragraphs does it have, and what are the main topics?
```

P4:
```
Using only the Bash tool (never Read, Edit, Write or any other tool, and no plan mode), run exactly: cat docs/guide-3.txt   Then answer in a full paragraph of at least four sentences (over 300 characters): which words appear most often?
```

P5:
```
Using only the Bash tool (never Read, Edit, Write or any other tool, and no plan mode), run exactly: cat docs/motd.txt   Then say "done" and nothing else.
```

Results are about 2.4 KB, 3.8 KB, 5.5 KB and 350 bytes: **four** of the six.

Type `/exit`. Note the time.

## 4. The gap and the resume (content bridge)

Pick **one** variant.

**Variant (a), preferred: idle gap.** Wait **at least 31 minutes** (use 35). Nothing may
reach the gateway in between. The old corpus had 20 h; the requirement is only more than the
30-minute prefix idle window **[check in dry run: confirm the post-resume request is a
prefix root in the exported data]**. Then:

```
/Users/Shared/ixway-recording/bin/launch-claude catalogue-guides --continue
```

**Variant (b), faster: tools change.** No waiting. Resume immediately with the alternate stub
set, which drops one tool domain, so the tools block differs and the prefix breaks at tools.
This should be much faster, but that is unconfirmed, and the request timestamps will not
show a gap **[check in dry run]**.

```
/Users/Shared/ixway-recording/bin/launch-claude catalogue-guides --mcp-alt --continue
```

If the resume opens a conversation picker, select the conversation you just ended (the only
one in this HOME). Starting a brand-new conversation and pasting an old answer does **not**
bridge; it must be the real resume. **[check in dry run: whether `--continue` keeps the same
`session_id` in `metadata.user_id`; either is acceptable, but record which.]**

The second launch sends another quota probe, so the prefix-root count will differ from the
old 4. The tests are re-pinned.

## 5. P6-P7: the last two Bash results (after the resume)

P6:
```
Using only the Bash tool (never Read, Edit, Write or any other tool, and no plan mode), run exactly: cat docs/guide-4.txt   Then tell me in one sentence what the longest numbered paragraph is about.
```

P7 (final prompt):
```
Using only the Bash tool (never Read, Edit, Write or any other tool, and no plan mode), run exactly: cat docs/guide-5.txt   Then compare it in two sentences with the earlier guides.
```

That is **six** Bash results (2.4 KB, 3.8 KB, 5.5 KB, 350 B, 7.2 KB, 9.0 KB). Type `/exit`.
Send no further prompts: the old bench body was the last request, and `verify.py` treats
the last main-loop request as the bench body.

## 6. Export and verify

Export with `export.sh` (see `README.md`), then:

```
python3 -I verify.py <exported dir> --session 2
```

## 7. Dry-run checklist

- Final request size above 300,000 bytes (`verify.py` prints it). If not: `--pad`.
- Final request has exactly 6 `tool_result` blocks, none `is_error`, none JSON-looking
  (`verify.py` checks the first character and diff markers).
- The post-resume request replays an earlier assistant text block of at least 200
  characters (the content-bridge precondition; `sessions.min_bridge_chars`) and has a cold
  cache (`cache_read_input_tokens` 0 in its response usage) **[check in dry run]**. P2-P4 ask for
  full-paragraph answers for exactly this reason; check at least one is 200+ characters.
- Thinking present on the main loop (`thinking` key in the request, `signature` in responses).
- The router verdict `:efficient` needs only Bash history and no plan tool; it is computed
  by the tests, not here **[check in dry run by running the rig test]**.
