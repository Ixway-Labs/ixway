# Session recording kit

Records the Claude Code session fixtures
(`test/support/fixtures/sessions/cc-2.1.332-subagent-compaction` and `cc-2.1.332-content-bridge`)
**deliberately, on public throwaway work, in a clean environment**, using a Claude subscription
you control. Exports go through the redactor (the tests are pinned to the redacted form);
after a re-recording, re-pin the tests that read these corpora (find them with
`grep -rl cc-2.1.332 test lib bench scripts`). The fixtures README records what each corpus
contains and which properties the tests rely on.

Do not commit raw captures. Do not run any of this against your real `HOME`.

## Flow

1. **Clean environment**: `./setup-home.sh` (below).
2. **Capture instance**: start it as described in the "Capture instance" section.
3. **Log in once** inside the clean HOME (below), outside the capture window.
4. **Dry run** both scripts once and settle every "check in dry run" item.
5. **Record**: `record-session-1.md` (subagent + compaction) and `record-session-2.md`
   (25 KB opener, six Bash results, resume).
6. **Export** (see "Capture instance"), then `python3 -I verify.py <dir> --session 1|2`.
   Run it on the **raw** export too: redaction destroys the compaction phrase, so that
   check can only pass on raw data. Give the raw export its own `EXPORT_OUT`, and move
   an earlier corpus of the same name away first, because the export refuses a directory
   that already holds one. Any LEAK row means: discard and redo, do not "fix" by hand.
7. Re-pin tests, regenerate the digest golden, rewrite
   `test/support/fixtures/sessions/README.md`, run `MIX_ENV=test mix precommit`.

## Files owned by this part of the kit

| File | Purpose |
|---|---|
| `setup-home.sh` | Builds `/Users/Shared/ixway-recording` (HOME, config, MCP config, two work repos, launcher) |
| `gen_content.py` | Deterministic invented text and code used to populate the work repos |
| `stub_mcp/server.py` | Synthetic stdio MCP server: 54 tools, ~143 KB `tools/list` |
| `record-session-1.md`, `record-session-2.md` | Step-by-step scripts |
| `verify.py` | Property checks and leak scan on an exported fixture directory |

## Clean environment

`setup-home.sh` creates everything under `RECORD_ROOT` (default `/Users/Shared/ixway-recording`,
a path without your username). It refuses a root inside your real HOME or containing your
username, and never reads or writes `~/.claude`, `~/.claude.json`, `~/.gitconfig` or your
Keychain entries.

```
/Users/Shared/ixway-recording/
  home/                    HOME for the recording (own .gitconfig)
  home/.claude/            CLAUDE_CONFIG_DIR: settings.json, .claude.json (no CLAUDE.md,
                           memory, skills, plugins, hooks, statusline)
  work/catalogue-notes/    session 1 repo (git history by "Recorder <recorder@example.com>")
  work/catalogue-guides/   session 2 repo (same identity)
  stub_mcp/server.py       copy of the stub
  mcp.json  mcp-alt.json   the only MCP servers (used with --strict-mcp-config)
  env.sh                   scrubbed environment (source it, or use the launcher)
  bin/launch-claude        wrapper: env + cwd + --strict-mcp-config --mcp-config
  bin/claude               symlink to the real binary (keeps your home out of PATH)
```

Design points:

- **HOME and `CLAUDE_CONFIG_DIR` are both fresh.** `CLAUDE_CONFIG_DIR` matters beyond
  tidiness: on macOS Claude Code keys its Keychain entry on it, so logging in inside the
  clean HOME does **not** overwrite your real Claude Code login.
- **MCP**: two stub servers, `samplehub` (45 tools) and `samplestock` (9 tools), giving
  `mcp__samplehub__*` and `mcp__samplestock__*`. `--strict-mcp-config` ignores every other
  source. No claude.ai connectors are involved.
- **`ENABLE_TOOL_SEARCH=false`** is exported so the stub's roughly 36k tokens of definitions are
  sent in full rather than deferred behind a ToolSearch tool (Claude Code defers MCP tools
  when they exceed a share of the context window). Verify in the dry run.
- **Background traffic stays on.** `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` and any
  title/quota switch are **not** set: the quota probe, title call and one-shots are wanted
  properties. Telemetry, error reporting and the auto-updater are off
  (`DISABLE_TELEMETRY`, `DISABLE_ERROR_REPORTING`, `DISABLE_AUTOUPDATER`); if the dry run
  shows `DISABLE_TELEMETRY` suppresses the probe, remove it from `env.sh`.
- **No memory / CLAUDE.md**: `autoMemoryEnabled: false`, `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`,
  `CLAUDE_CODE_DISABLE_CLAUDE_MDS=1`; the work repos contain no `CLAUDE.md`.
- **Git**: neutral identity set in the clean `.gitconfig` and `GIT_*` env;
  `GIT_CONFIG_GLOBAL` points at it and the system config is disabled.
- `USER`/`LOGNAME` are set to `recorder`. The OS account is still yours: avoid commands that
  print `whoami` or `id`, and treat `verify.py`'s leak scan as the backstop. For stronger
  isolation create a dedicated macOS user and run everything as it.

Environment to export when launching `claude` is in `env.sh`; the one value you supply is
`ANTHROPIC_BASE_URL` (the capture instance). Never export `ANTHROPIC_API_KEY` or a token.

### Logging in (recorder does this; the kit never touches credentials)

```
export ANTHROPIC_BASE_URL=<capture instance URL>        # or unset it for the login run
/Users/Shared/ixway-recording/bin/launch-claude catalogue-notes
# inside Claude Code:  /login   (choose the subscription option, finish the browser flow)
# then:                /exit
```

The credential lives in the clean HOME's own store, separate from your real one. Delete
`/Users/Shared/ixway-recording` and the extra Keychain entry (service name starting
`Claude Code-credentials-`, visible in Keychain Access) when the recording is done.

## Stub MCP server

`stub_mcp/server.py` (stdlib only) serves an invented library/inventory domain in six
groups of nine tools (catalogue, lending, patrons, stock, acquisitions, programs): search,
get, list, create, update and action tools with nested objects, enums, arrays, formats and
ISO-8601 example dates. Calls return small deterministic JSON.

```
python3 -I stub_mcp/server.py --stats          # tool count and tools/list size
python3 -I stub_mcp/server.py --pad 2 --stats  # add 2 guidance paragraphs per tool (~+12 KB)
```

Size: **54 tools, about 143 KB** serialized `tools/list` (old corpus: 54 connector tools,
about 109 KB). With the built-in tools, the system prompt, the 25 KB opener and the results,
session 2's final request is expected to exceed 300 KB; `verify.py` checks it, and `--pad`
is the lever if it does not.

**Naming and the "Vendor connector" classification.** Claude Code names the tools
`mcp__<server>__<tool>`. The vendor-connector classification (`tool_source.ex:260`) keys on
the `mcp__claude_ai_` prefix, which only claude.ai-hosted connectors produce; a local stdio
server cannot, and we do not fake one. So the tests that assert "Vendor connector" or name
`claude_ai_Example1/2` (`session_show_tools_test.exs`, `aibom_live_test.exs:174`) **must
be re-pinned to `samplehub`/`samplestock`** (the recommended option), and any
assertion that the composition is a vendor connector must be changed or fed a synthetic
rename in the test itself. `verify.py` reports this as an INFO row.

## Capture instance

`capture-instance.sh` runs a throwaway Ixway (compose project `ixway-rec`,
image `ixway:local` by default, `REC_IMAGE` to override; bundled Postgres) on `127.0.0.1:4310`, Postgres on
`127.0.0.1:55460`, in its own compose project and volumes, so it does not touch
another Ixway on the default port 4000 or a Postgres on :5432.

```sh
./capture-instance.sh up       # idempotent; prints the env Claude Code needs
./capture-instance.sh status   # health and capture row counts
./capture-instance.sh psql     # psql in the ixway-rec database
./capture-instance.sh down     # delete ixway-rec containers and volumes
```

Secrets, the Ixway key and the DB password are generated at `up` under
`~/.ixway-rec/` (mode 600), outside the repo. No owner account or UI
step is needed: `up` mints the capture-enabled key over `rpc`.

Claude Code goes through the dedicated subscription relay, so the recorder's own
Claude login passes through to Anthropic and is never stored:

```sh
eval "$(./capture-instance.sh env | grep -E '^(export|unset)')"
claude   # saved subscription sign-in; no apiKeyHelper or API key
```

What makes it capture: `IXWAY_CLAUDE_SUBSCRIPTION_MODELS` (exact model list,
else `relay_model`; override with `REC_MODELS`), `IXWAY_CLAUDE_SUBSCRIPTION_RAW_CAPTURE=true`
(relay capture is off otherwise), the global `gateway.raw_capture` (on for new
installs) and a key with `raw_capture` on. Bodies over 4 MiB
(`gateway.max_capture_bytes`) are not stored.

Export (redacted, fresh per-export key) after a session:

```sh
./export.sh --list
./export.sh <session-id> <name>    # -> test/support/fixtures/sessions/<name>
```

`export.sh` runs `mix ixway.export_fixtures` under `MIX_ENV=test`, pointing the
Repo at the loopback ixway-rec Postgres. Oban's test mode runs no queues.
