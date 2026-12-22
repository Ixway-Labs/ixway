# Ixway Connect

One setup command for **Codex, Claude Code, OpenCode, Pi and Lemieux**,
plus Aider, Continue, Copilot CLI, Crush, Droid, Gemini CLI, Junie, oh-my-pi and Qwen Code,
and assisted receipts for Cursor, Cline, Roo Code, Kilo Code, Zed, goose and
GitHub Copilot in VS Code. Choose several harnesses in one interactive flow. The
helper discovers models, previews its changes, configures inference, and
installs an Ixway companion skill where the harness has a known skill directory.
See [client coverage](#client-coverage) for what each client supports.

Requires Python 3.11+; no runtime dependencies. Developed/tested on macOS;
Linux coverage runs in CI. Windows is not yet qualified. This package is not
on PyPI or public plugin marketplaces. Each release ships its wheel and the
plugin archive in the [SDK bundle](../../docs/releasing.md#sdk-packages);
you can also install it from a checkout, as below.

## Start

From this repository:

```sh
python3 -m venv .venv-connect
.venv-connect/bin/python -m pip install ./sdk/connect
.venv-connect/bin/ixway connect
```

The setup asks for the instance origin, an existing **inference key** (`ixk_`,
created on the instance's **Keys & connections** page, `/me/keys`, or by
**Connect a harness** at `/me/keys/connect`), harness selection, authentication
mode and any ambiguous model choices. The key prompt is hidden. Keep the
installed environment on PATH when using the companion skill, for example
with `source .venv-connect/bin/activate`, or install with `pipx install ./sdk/connect`.
You can also run from source with `PYTHONPATH=sdk/connect python3 -m ixway_connect connect`.

Each selected harness gets its own dialect-compatible model choice; a single
model is not presumed suitable for all of them. Discovery honors key defaults and
requires an explicit choice when a default is unavailable or incompatible.
Setup sends **no inference**. Restart the harness afterward and verify its
effective route: project, managed, environment and command-line settings may
override personal configuration. Existing sessions may retain their model.

Adapters for clients with a custom-header field also send
`x-ixway-harness` to identify themselves to Ixway without prompt text or extra
requests. With ADR-0206 gateway support,
new sessions show a **client-reported** harness badge. This is descriptive
metadata, not verified identity, and Ixway strips it before provider egress.
Reconnect to add it to an existing managed setup, then start a new session;
historical sessions keep their original classification. Cursor's manual handoff
does not configure this header; other assisted receipts include it in the
settings to paste where the client has a header field. Existing application and project identity remain
separate.

For repeatable setup, provide a private key file (or `IXWAY_API_KEY`) and flags:

```sh
ixway connect --harnesses codex,claude-code,pi \
  --endpoint https://ixway.example.com \
  --key-file /private/path/ixway.key \
  --model codex=team/coding \
  --model claude-code=team/coding \
  --model pi=team/coding --dry-run
```

Replace the example model IDs with IDs advertised by your instance. Remove
`--dry-run` to review/apply interactively, or use `--yes` for unattended apply.
`--harnesses all` selects every listed client, assisted ones included. There is deliberately no key-valued CLI flag.
`--skip-check` permits offline preparation but requires explicit models for
gateway-login harnesses and records verification as skipped.

## Harness behavior

| Harness | Inference configuration | Companion and limits |
|---|---|---|
| Codex | User `config.toml`; custom Responses provider, `x-ixway-key`, WebSockets disabled | `~/.agents/skills/ixway`; CLI, IDE and desktop effective configuration need separate live qualification |
| Claude Code | User `settings.json`; Anthropic base URL, custom Ixway header and selected model | User skill; gateway login uses Ixway as the bearer, client login preserves existing provider auth |
| Cursor | **Assisted:** private receipt with URL, key and model for Settings → Models | User skill; no undocumented settings database writes; gateway must be reachable from Cursor's servers; Tab/built-in routes are outside this setup |
| OpenCode | JSON/JSONC custom provider and selected model; separate V1/V2 schemas | User skill; detects installed major or accepts `--opencode-major 1` / `2`; project overrides still apply |
| Pi | `models.json` provider plus `settings.json` default provider/model | User skill; new sessions use the default; use `/model` to switch an existing session |
| Lemieux | Native `~/.lmx/config.json` Ixway integration | Personal skill; retains native discovery, request correlation and receipt behavior |
| Aider | `~/.aider.conf.yml`: `openai-api-base`, `openai-api-key`, `model: openai/<id>` and `model-settings-file` pointing at an owned `~/.config/ixway/aider.model.settings.yml` that adds the harness header | No skill; a git-root or current-directory `.aider.conf.yml`, flags and environment override it; an existing `model-settings-file` is refused |
| Continue | `~/.continue/config.yaml` (or `CONTINUE_GLOBAL_DIR`): an `openai` model with `apiBase`, `apiKey` and `requestOptions.headers`, first in `models` | No skill; created with `name`/`version`/`schema` when absent; a legacy `config.json` without `config.yaml` is refused |
| Copilot CLI | `~/.copilot/providers.json`: an `openai` provider (`wireApi: completions`, harness header in `headers`) and a model entry | No skill; select with `/model`; `COPILOT_PROVIDERS_CONFIG` is refused |
| Crush | Appends `provider add`, `model add` and `model large` commands to `~/.config/crush/crushrc` (`XDG_CONFIG_HOME`) | No skill; project `crushrc` files override it |
| Droid | Appends a `generic-chat-completion-api` entry to `customModels` in `~/.factory/settings.json` | No skill; select under Custom Models in `/model` |
| Junie | Owned profile `~/.junie/models/ixway.json` (or `JUNIE_HOME`), `apiType: OpenAICompletion` | No skill; select with `--model custom:ixway` or `/model` |
| oh-my-pi | `providers.ixway` in `~/.omp/agent/models.yml` (or `models.yaml`, `PI_CODING_AGENT_DIR`) and `modelRoles.default` in `config.yml` | No skill; a legacy `models.json` awaiting migration, `config.yaml` and `PI_CONFIG_DIR` are refused |
| Qwen Code | `~/.qwen/settings.json`: a `modelProviders.openai` entry, the key in `env.IXWAY_QWEN_API_KEY`, `security.auth.selectedType` and `model.name` | No skill; a shell export of that variable or a project settings file overrides it |
| Gemini CLI | `~/.gemini/.env`: `GOOGLE_GEMINI_BASE_URL` (the Ixway origin), `GEMINI_API_KEY` (the Ixway key), `GEMINI_CLI_CUSTOM_HEADERS` (the harness header) and `GEMINI_MODEL` when chosen; `security.auth.selectedType: gemini-api-key` in `~/.gemini/settings.json` | No skill; API-key mode only. Gemini CLI reads that file only in trusted folders with no closer `.env`, and a shell export overrides it. Google login is never routed (Google's terms) |
| Cline, Roo Code, Kilo Code, Zed, goose, Copilot in VS Code | **Assisted:** private receipt with the URL, key, model and, where documented, the settings fragment to paste | No settings-storage, keychain or extension-state writes; state stays `manual_action_required` |

Default authentication is **gateway**: the inference key identifies the caller;
Ixway owns provider credentials. `--login codex=client` or
`--login claude-code=client` instead preserves client-owned provider login and
adds separate Ixway attribution. Key-only discovery does not qualify that
provider login, and setup does not claim it does. Client-login modes preserve
the current model unless `--model` is supplied. Claude's existing `apiKeyHelper`
requires reconciliation before gateway mode; setup refuses it.

Recognized path overrides: `CODEX_HOME`, `CLAUDE_CONFIG_DIR`,
`OPENCODE_CONFIG_DIR`, `XDG_CONFIG_HOME` (OpenCode, Crush), `PI_CODING_AGENT_DIR`
(Pi, oh-my-pi), `LMX_HOME`, `LMX_CONFIG`, `CONTINUE_GLOBAL_DIR`, `JUNIE_HOME`. OpenCode's explicit config-file/content overrides are
refused. `--home PATH` before the subcommand uses an isolated home and ignores
these overrides; it is useful for trying setup without touching personal files.

## Check, undo and recover

```sh
ixway status
ixway doctor
ixway disconnect --harnesses all
ixway recover
```

`status` is local and redacted. `doctor` checks managed-file integrity, the
public descriptor and authenticated model catalogue. HTTPS is required except
for loopback; redirects are refused and a descriptor cannot move the
authenticated request to another origin. Discovery success is **not** a
successful model call or proof that the harness loaded the configuration.
Cursor continues to report `manual_action_required` even after discovery passes.

Settings, the private assisted-setup receipts, and the rollback journal
`~/.config/ixway/connections.json` contain credentials. New files are mode 0600
and new directories mode 0700. Treat the journal as a secret: it contains
original configuration, which may include previous provider keys. Setup does
not print keys or write them into companion skills. Symlinked configuration
paths are refused. Existing unrelated fields/comments are retained; unsupported
Codex TOML layouts are refused rather than rewritten lossily. YAML (Aider,
Continue, oh-my-pi) is edited line by line in a restricted block layout: flow
roots, tab indentation, duplicate or quoted root keys and multi-line values
that would need rewriting are refused. An unmanaged file at a path Connect owns
(the Aider header settings, the Junie profile) or an existing `ixway` entry
is refused rather than replaced.

Disconnect restores original **bytes**, removes files originally absent, and
does not revoke keys. Restored configuration remains mode 0600. Empty created
directories may remain. Undo is file-granular: if any selected managed file was
edited afterward, the whole operation refuses before restoring anything.
Preserve those edits and reconcile locally with the protected journal; do not
paste it into a chat or issue. Reconnecting an unchanged managed configuration
can rotate its key/model while keeping the original pre-Ixway snapshot.

Writes use atomic file replacement and a journal written first. On interruption,
`recover` restores the preceding state, provided files have not subsequently
changed. If a crashed process left `connect.lock`, first verify no setup is
running, then remove that stale lock and run recovery. This is process-crash
recovery, not a filesystem/power-loss durability guarantee.

## Companion packages

The default setup installs the shared `ixway` skill into each selected harness's
native skill directory. It guides `connect`, `status`, `doctor`, `disconnect`
and `recover` through the same CLI. It does not register plugin-manager entries
or install an MCP server. `--no-companion` configures inference only.

[`plugins/ixway/`](plugins/ixway/) is also a distributable skills-only plugin:
portable Agent Plugins manifest plus Claude/Codex compatibility manifests.
For Claude local testing, use `claude --plugin-dir /absolute/path/to/plugins/ixway`.
Other hosts can consume the native skill installed by setup; portable plugin
import/marketplace acceptance remains host-version dependent. Avoid installing
both copies of the same skill. Generate a ZIP (including hidden manifests):

```sh
python3 sdk/connect/package_plugin.py /tmp/ixway-plugin.zip
```

The plugin requires the installed CLI and local terminal access. Neither its
manifest nor a prompt changes the inference endpoint; only the explicit setup
operation does. Public publication, signing and marketplace review are separate
release work. No remote endpoint or proprietary sidecar is required.

## Scope and validation

This release delivers existing-key onboarding and companion commands. It does
not create accounts/keys, add a session analytics API/MCP, render live per-session
cost, or automatically bypass an unavailable gateway. Lemieux's existing native
receipt features remain its own integration. Cross-harness session attribution,
cost authority and safe fallback require separate contracts and qualification.

Run `cd sdk/connect && python3 -m unittest discover -s tests -v`.
With all four CLIs installed, `python3 sdk/connect/smoke_harnesses.py` performs
the optional local transport check using fake credentials and refusing stubs.
Tests cover every adapter, both OpenCode schemas, preserving edits, offline
CLI setup, private output, origin/default rules, rotation, idempotent re-runs,
conflict and malformed-file refusal, rollback and crash recovery. YAML output is
also parsed with PyYAML when the test interpreter happens to have it; Connect
itself never imports it. With the CLI harnesses installed,
`python3 sdk/connect/qualify_harnesses.py` checks successful stub streams, native
skill advertisement (where a skill is installed), the declared harness header,
restart/key rotation and disconnect using fake keys and temporary homes. The
original five also passed bounded live gateway/file-read canaries on macOS.
Cursor still needs a server-reachable gateway and manual UI test;
localhost cannot serve its server-mediated BYOK requests. See
[ADR-0204](../../docs/adr/architecture-decisions.md#adr-0204).

## Client coverage

Formats were checked against each vendor's documentation or source on
2026-11-26. **Evidence** states what was actually established:
*docs + unit test* means the written configuration matches the cited format and
Connect's tests, not that the client was run; *stub run* means the installed
client completed a request through `qualify_harnesses.py`'s local stub with the
expected path, model, key and header; *live canary* means a bounded request
through a real Ixway gateway. Connect never configures a client's own
subscription or OAuth sign-in for these clients: every adapter below points the
client at Ixway with an Ixway inference key, and only Codex and Claude Code have
the separate `--login client` arrangement.

### (a) Configured by Connect

| Client | Configuration | Header | Source | Evidence |
|---|---|---|---|---|
| Codex, Claude Code, OpenCode, Pi, Lemieux | See [harness behavior](#harness-behavior) | yes | `qualify_harnesses.py` and the tests above | stub run + live canary (2026-10-13) |
| Aider | YAML `~/.aider.conf.yml` + owned model settings | yes, `extra_params.extra_headers` | [options](https://aider.chat/docs/config/aider_conf.html), [model settings](https://aider.chat/docs/config/adv-model-settings.html), [OpenAI-compatible](https://aider.chat/docs/llms/openai-compat.html), [search path source](https://github.com/Aider-AI/aider/blob/main/aider/main.py) | docs + unit test; stub run with aider 0.86.2 on 2026-11-26 (initial, rotated key, disconnect) |
| Continue | YAML `~/.continue/config.yaml` | yes, `requestOptions.headers` | [config.yaml reference](https://docs.continue.dev/reference), [OpenAI provider](https://github.com/continuedev/continue/blob/main/docs/customize/model-providers/top-level/openai.mdx), [`CONTINUE_GLOBAL_DIR` source](https://github.com/continuedev/continue/blob/main/core/util/paths.ts) | docs + unit test |
| Copilot CLI | JSON `~/.copilot/providers.json` | yes, `providers[].headers` | [BYOK models](https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/use-byok-models), [providers.json reference](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-config-dir-reference#providersjson) | docs + unit test; Copilot CLI 1.0.117 offline runs against a local header capture on 2026-11-30 sent the `headers` entries with `User-Agent: OpenAI/JS 5.20.1` |
| Crush | Bash `~/.config/crush/crushrc` | yes, `--extra-header` | [config reference](https://github.com/charmbracelet/crush/blob/main/docs/config/README.md) | docs + unit test |
| Droid | JSON `~/.factory/settings.json` `customModels` | yes, `extraHeaders` | [BYOK](https://docs.factory.com/cli/configuration/byok) | docs + unit test |
| Junie (CLI) | JSON `~/.junie/models/ixway.json` | yes, `extraHeaders` | [custom LLM profiles](https://junie.jetbrains.com/docs/custom-llm-models.html), [environment variables](https://junie.jetbrains.com/docs/environment-variables.html) | docs + unit test |
| oh-my-pi | YAML `~/.omp/agent/models.yml` + `config.yml` | yes, provider `headers` | [models.yml](https://github.com/can1357/oh-my-pi/blob/main/docs/models.md), [README](https://github.com/can1357/oh-my-pi) | docs + unit test |
| Gemini CLI | dotenv `~/.gemini/.env` + JSON `~/.gemini/settings.json` | yes, `GEMINI_CLI_CUSTOM_HEADERS` | [configuration](https://github.com/google-gemini/gemini-cli/blob/main/docs/reference/configuration.md), [base URL source](https://github.com/google-gemini/gemini-cli/blob/main/packages/core/src/core/contentGenerator.ts) | unit test; Gemini CLI 0.71.1 headless runs against a local Ixway with these files on 2026-11-29, passthrough to Google and translated to Ollama, tool calls included |
| Qwen Code | JSON `~/.qwen/settings.json` | yes, `generationConfig.customHeaders` | [authentication](https://qwenlm.github.io/qwen-code-docs/en/users/configuration/auth/), [model providers](https://qwenlm.github.io/qwen-code-docs/en/users/configuration/model-providers/) | docs + unit test |

### (b) Assisted: Connect writes a private receipt to paste from

| Client | Why not a file edit | Header | Source | Evidence |
|---|---|---|---|---|
| Cursor (editor) | Undocumented settings database; also needs a public URL, see (d) | no | [API keys](https://cursor.com/docs/settings/api-keys) | unit test only |
| Cline | Provider settings live in VS Code extension storage | yes, OpenAI Compatible Custom Headers | [OpenAI Compatible](https://docs.cline.bot/provider-config/openai-compatible), [v4.1.28 settings UI](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/webview-ui/src/components/settings/providers/OpenAICompatible.tsx), [provider source](https://github.com/cline/cline/blob/v4.1.28/sdk/packages/llms/src/providers/vendors/openai-compatible.ts) | unit test; its pinned `@ai-sdk/openai-compatible` 3.0.67 forwarded the header to a local capture on 2026-11-30 with a generic `ai-sdk-openai-compatible/3.0.67` user agent |
| Roo Code | Provider settings live in VS Code extension storage | yes, OpenAI Compatible Custom Headers | [OpenAI Compatible](https://roocodeinc.github.io/Roo-Code/providers/openai-compatible), [v3.54.0 settings UI](https://github.com/RooCodeInc/Roo-Code/blob/v3.54.0/webview-ui/src/components/settings/providers/OpenAICompatible.tsx), [provider source](https://github.com/RooCodeInc/Roo-Code/blob/v3.54.0/src/api/providers/openai.ts) | unit test; its bundled `openai` 5.12.2 with the v3.54.0 default headers sent `User-Agent: RooCode/3.54.0` and the header to a local capture on 2026-11-30 |
| Kilo Code | The global file name (`kilo.json`/`kilo.jsonc`) and provider package are not documented exactly | yes, Headers | [OpenAI Compatible](https://kilo.ai/docs/ai-providers/openai-compatible), [custom models](https://kilo.ai/docs/code-with-ai/agents/custom-models) | unit test only |
| Zed (native agent) | The key belongs in the keychain or `IXWAY_API_KEY`, never `settings.json` | yes, `custom_headers` | [API access](https://zed.dev/docs/ai/use-api-access) | unit test only |
| goose | The key belongs in the keychain or an environment variable | yes (CLI only), `headers` | [providers](https://github.com/block/goose/blob/main/documentation/docs/getting-started/providers.md), [custom provider source](https://github.com/block/goose/blob/main/crates/goose/src/config/declarative_providers.rs) | unit test only |
| GitHub Copilot in VS Code | `chatLanguageModels.json` location is not documented; the key is entered through VS Code | yes, `requestHeaders` | [language models](https://code.visualstudio.com/docs/agent-customization/language-models) | unit test only |

Receipts that carry a token limit use a 128,000 placeholder from the vendors'
examples; set it to the context window the instance advertises.

### (c) Cannot be pointed at a gateway

| Client | Reason | Source (accessed 2026-11-26) |
|---|---|---|
| Cursor CLI, SDK and Cloud Agents | All inference uses Cursor's hosted models; BYOK is unsupported there | [SDK](https://cursor.com/docs/sdk/typescript), [OpenAI help](https://help.openai.com/en/articles/20001506) |
| Windsurf / Devin Desktop | No custom base URL found; BYOK only for certain models | [models](https://docs.devin.ai/desktop/models) (absence not confirmed by the vendor) |
| Kiro | Built-in catalogue only; BYOK is an open feature request | [models](https://kiro.dev/docs/models/), [issue #8939](https://github.com/kirodotdev/Kiro/issues/8939) |
| Amp | Traffic goes to Amp's backend; no official custom-URL routing found | [models](https://ampcode.com/docs/models-and-subagents) (unverified) |
| GitHub Copilot coding agent | GitHub-hosted; no BYOK documentation found | (absence not confirmed by the vendor) |
| Codex cloud | Runs on OpenAI infrastructure; no custom provider documented | (absence not confirmed by the vendor) |
| Gemini CLI with Google login | Its Google login reaches Gemini Code Assist, which Google's terms forbid reaching through third-party tools; that mode also ignores `GOOGLE_GEMINI_BASE_URL`. API-key mode is configured in (a) | [terms](https://github.com/google-gemini/gemini-cli/blob/main/docs/resources/tos-privacy.md) |

### (d) Needs a publicly reachable gateway URL

Requests originate from the vendor's servers, so a loopback or private Ixway
address cannot serve them.

| Client | Source (accessed 2026-11-26) |
|---|---|
| Cursor editor (assisted above) | [API keys](https://cursor.com/docs/settings/api-keys): requests are "routed through Cursor's servers" |
| Warp | [custom inference endpoint](https://docs.warp.dev/agents/inference/custom-inference-endpoint/): the endpoint "must be reachable at a public URL" |

JetBrains AI Assistant BYOK and Zed external (ACP) agents are not covered by
Connect: the former has no verified file format, and the latter use the
underlying agent's own configuration.
