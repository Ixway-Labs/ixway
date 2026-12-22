"""Harness-specific configuration only; storage and discovery are shared.

Every format below was checked against the client's own documentation or
source; the README's support table cites each source and its access date.
Clients whose provider settings live in editor storage or an OS keychain get
an assisted receipt (like Cursor) instead of an edit to undocumented storage.
"""

import json
import re
import shlex
from dataclasses import dataclass
from pathlib import Path

from . import ConnectError
from .documents import JsonDocument, YamlDocument, toml_provider

HEADER = "x-ixway-harness"


@dataclass(frozen=True)
class Harness:
    name: str
    dialect: str
    config: str
    skill: str | None
    executable: str | None
    manual: bool = False


def _receipt(name):
    return f".config/ixway/{name}-connection.json"


HARNESSES = {
    h.name: h
    for h in (
        Harness(
            "codex",
            "responses",
            ".codex/config.toml",
            ".agents/skills/ixway/SKILL.md",
            "codex",
        ),
        Harness(
            "claude-code",
            "anthropic",
            ".claude/settings.json",
            ".claude/skills/ixway/SKILL.md",
            "claude",
        ),
        Harness(
            "cursor",
            "openai_chat",
            _receipt("cursor"),
            ".cursor/skills/ixway/SKILL.md",
            "cursor",
            manual=True,
        ),
        Harness(
            "opencode",
            "openai_chat",
            ".config/opencode/opencode.json",
            ".config/opencode/skills/ixway/SKILL.md",
            "opencode",
        ),
        Harness(
            "pi",
            "openai_chat",
            ".pi/agent/models.json",
            ".pi/agent/skills/ixway/SKILL.md",
            "pi",
        ),
        Harness(
            "lemieux",
            "openai_chat",
            ".lmx/config.json",
            ".lmx/skills/ixway/SKILL.md",
            "lmx",
        ),
        # Harnesses below configure inference only: no companion skill
        # directory was verified for them, so none is installed.
        Harness("aider", "openai_chat", ".aider.conf.yml", None, "aider"),
        Harness("continue", "openai_chat", ".continue/config.yaml", None, None),
        Harness("copilot-cli", "openai_chat", ".copilot/providers.json", None, "copilot"),
        Harness("crush", "openai_chat", ".config/crush/crushrc", None, "crush"),
        Harness("droid", "openai_chat", ".factory/settings.json", None, "droid"),
        Harness("junie", "openai_chat", ".junie/models/ixway.json", None, "junie"),
        Harness("oh-my-pi", "openai_chat", ".omp/agent/models.yml", None, "omp"),
        Harness("qwen-code", "openai_chat", ".qwen/settings.json", None, "qwen"),
        # API-key (`gateway`) mode only: Google's terms forbid relaying Gemini
        # CLI's Google login, and that mode ignores GOOGLE_GEMINI_BASE_URL.
        Harness("gemini-cli", "gemini", ".gemini/.env", None, "gemini"),
        Harness("cline", "openai_chat", _receipt("cline"), None, None, manual=True),
        Harness("roo-code", "openai_chat", _receipt("roo-code"), None, None, manual=True),
        Harness("kilo-code", "openai_chat", _receipt("kilo-code"), None, None, manual=True),
        Harness("zed", "openai_chat", _receipt("zed"), None, "zed", manual=True),
        Harness("goose", "openai_chat", _receipt("goose"), None, "goose", manual=True),
        Harness(
            "copilot-vscode",
            "openai_chat",
            _receipt("copilot-vscode"),
            None,
            None,
            manual=True,
        ),
    )
}

ALIASES = {
    "claude": "claude-code",
    "lmx": "lemieux",
    "omp": "oh-my-pi",
    "qwen": "qwen-code",
    "gemini": "gemini-cli",
    "roo": "roo-code",
    "kilo": "kilo-code",
    "factory": "droid",
}

AIDER_MODEL_SETTINGS = ".config/ixway/aider.model.settings.yml"


def paths(home, harness, environ):
    h = HARNESSES[harness]
    config = home / h.config
    skill = home / h.skill if h.skill else None
    if harness == "codex" and environ.get("CODEX_HOME"):
        config = Path(environ["CODEX_HOME"]).expanduser() / "config.toml"
    if harness == "opencode":
        root = Path(
            environ.get("OPENCODE_CONFIG_DIR")
            or Path(environ.get("XDG_CONFIG_HOME", str(home / ".config"))) / "opencode"
        ).expanduser()
        config, skill = root / "opencode.json", root / "skills/ixway/SKILL.md"
        if (root / "opencode.jsonc").exists():
            if config.exists():
                raise ConnectError(
                    "Both OpenCode JSON and JSONC configurations exist; consolidate them before connecting."
                )
            config = root / "opencode.jsonc"
        if environ.get("OPENCODE_CONFIG") or environ.get("OPENCODE_CONFIG_CONTENT"):
            raise ConnectError(
                "OpenCode has an explicit config override; unset it for setup or configure that environment separately."
            )
    if harness == "pi" and environ.get("PI_CODING_AGENT_DIR"):
        root = Path(environ["PI_CODING_AGENT_DIR"]).expanduser()
        config, skill = root / "models.json", root / "skills/ixway/SKILL.md"
    if harness == "lemieux":
        root = Path(environ.get("LMX_HOME", str(home / ".lmx"))).expanduser()
        config = Path(environ.get("LMX_CONFIG", str(root / "config.json"))).expanduser()
        skill = root / "skills/ixway/SKILL.md"
    if harness == "claude-code" and environ.get("CLAUDE_CONFIG_DIR"):
        root = Path(environ["CLAUDE_CONFIG_DIR"]).expanduser()
        config, skill = root / "settings.json", root / "skills/ixway/SKILL.md"
    if harness == "continue":
        root = Path(environ.get("CONTINUE_GLOBAL_DIR", str(home / ".continue")))
        config = root.expanduser() / "config.yaml"
        if not config.exists() and (config.parent / "config.json").exists():
            raise ConnectError(
                "Continue still uses a legacy config.json; migrate it to config.yaml before connecting so it is not silently replaced."
            )
    if harness == "copilot-cli" and environ.get("COPILOT_PROVIDERS_CONFIG"):
        raise ConnectError(
            "Copilot CLI has COPILOT_PROVIDERS_CONFIG set; unset it for setup or add the provider to that file manually."
        )
    if harness == "crush":
        root = Path(environ.get("XDG_CONFIG_HOME", str(home / ".config")))
        config = root.expanduser() / "crush/crushrc"
    if harness == "junie" and environ.get("JUNIE_HOME"):
        config = Path(environ["JUNIE_HOME"]).expanduser() / "models/ixway.json"
    if harness == "oh-my-pi":
        if environ.get("PI_CONFIG_DIR"):
            raise ConnectError(
                "oh-my-pi has PI_CONFIG_DIR set; unset it for setup or configure models.yml manually."
            )
        root = Path(
            environ.get("PI_CODING_AGENT_DIR", str(home / ".omp/agent"))
        ).expanduser()
        config = root / "models.yml"
        if not config.exists() and (root / "models.yaml").exists():
            config = root / "models.yaml"
        if not config.exists() and (root / "models.json").exists():
            raise ConnectError(
                "oh-my-pi has a legacy models.json it migrates at startup; run omp once to migrate it before connecting."
            )
        if (root / "config.yaml").exists():
            raise ConnectError(
                "oh-my-pi has config.yaml; Connect only edits config.yml. Rename or merge it before connecting."
            )
    return config.absolute(), skill.absolute() if skill else None


def extra_paths(home, harness, config):
    """Files written beside the main configuration, in plan order."""
    if harness == "pi":
        return [config.parent / "settings.json"]
    if harness == "aider":
        return [(home / AIDER_MODEL_SETTINGS).absolute()]
    if harness == "oh-my-pi":
        return [config.parent / "config.yml"]
    if harness == "gemini-cli":
        return [config.parent / "settings.json"]
    return []


def configure_extra(harness, path, original, model, config):
    if harness == "pi":
        return (
            JsonDocument(original)
            .set(("defaultProvider",), "ixway")
            .set(("defaultModel",), model)
            .text
        )
    if harness == "aider":
        _fresh(original, path, "Aider model settings")
        # A partial entry overrides only these fields of the model's defaults.
        return (
            "# Managed by Ixway Connect; restored by `ixway disconnect`.\n"
            f"- name: {json.dumps('openai/' + model)}\n"
            "  extra_params:\n"
            "    extra_headers:\n"
            f"      {HEADER}: aider\n"
        )
    if harness == "oh-my-pi":
        doc = YamlDocument(original, "oh-my-pi config.yml")
        return doc.set_child("modelRoles", "default", "ixway/" + model).text
    if harness == "gemini-cli":
        # API-key mode, which reads GOOGLE_GEMINI_BASE_URL. Gemini CLI 0.71's
        # core also has a `gateway` type, but its CLI refuses that as a
        # selected type ("Invalid auth method selected"); stating API-key mode
        # also keeps a stale `oauth-personal` from winning.
        return (
            JsonDocument(original)
            .set(("security", "auth", "selectedType"), GEMINI_AUTH_TYPE)
            .text
        )
    raise ConnectError(f"{harness} has no additional configuration file.")


def _fresh(original, path, label):
    if original:
        raise ConnectError(
            f"An unmanaged {label} file already exists at {path}; preserve or rename it before setup."
        )


def configure(
    harness,
    original,
    endpoint,
    key,
    model,
    login="gateway",
    opencode_major=1,
    *,
    home=None,
):
    if login == "client" and harness not in ("codex", "claude-code"):
        raise ConnectError(
            f"{harness} supports gateway-owned credentials in this release; client-login forwarding is only configured for Claude Code and Codex."
        )
    if harness == "codex":
        return toml_provider(original, endpoint, key, model, login == "client")
    if harness == "gemini-cli":
        return _gemini_env(original, endpoint, key, model)
    api = endpoint + "/v1"
    if harness == "aider":
        return _aider(original, api, key, model, home)
    if harness == "continue":
        return _continue(original, api, key, model)
    if harness == "crush":
        return _crush(original, api, key, model)
    if harness == "oh-my-pi":
        doc = YamlDocument(original, "oh-my-pi models.yml")
        if doc.child("providers", "ixway") is not None:
            raise ConnectError(
                "oh-my-pi already has an unmanaged ixway provider. Rename it or disconnect the managed configuration first."
            )
        return doc.set_child(
            "providers",
            "ixway",
            {
                "baseUrl": api,
                "api": "openai-completions",
                "apiKey": key,
                "headers": {HEADER: "oh-my-pi"},
                "models": [{"id": model, "name": model}],
            },
        ).text
    if harness == "junie":
        _fresh(original, "the Junie models directory", "Junie ixway profile")
        doc = JsonDocument("{}")
        for field, value in {
            "id": model,
            "baseUrl": api + "/chat/completions",
            "apiType": "OpenAICompletion",
            "apiKey": key,
            "displayName": model + " (Ixway)",
            "providerName": "Ixway",
            "extraHeaders": {HEADER: "junie"},
        }.items():
            doc = doc.set((field,), value)
        return doc.text
    doc = JsonDocument(original)
    if HARNESSES[harness].manual:
        return _receipt_document(harness, api, key, model)
    if harness == "claude-code":
        if doc.value.get("apiKeyHelper") and login == "gateway":
            raise ConnectError(
                "Claude Code has an apiKeyHelper; reconcile its credential policy before enabling gateway login."
            )
        env = doc.value.get("env", {})
        if not isinstance(env, dict):
            raise ConnectError("Claude Code env is not an object.")
        headers = env.get("ANTHROPIC_CUSTOM_HEADERS", "")
        if not isinstance(headers, str):
            raise ConnectError("Claude Code custom headers are not a string.")
        retained = [
            line
            for line in headers.splitlines()
            if line.split(":", 1)[0].strip().lower() not in {"x-ixway-key", HEADER}
        ]
        doc = doc.set(("env", "ANTHROPIC_BASE_URL"), endpoint)
        doc = doc.set(
            ("env", "ANTHROPIC_CUSTOM_HEADERS"),
            "\n".join([*retained, "x-ixway-key: " + key, HEADER + ": claude-code"]),
        )
        if login == "gateway":
            doc = doc.set(("env", "ANTHROPIC_AUTH_TOKEN"), key).set(
                ("env", "ANTHROPIC_API_KEY"), ""
            )
        if model:
            doc = doc.set(("env", "ANTHROPIC_MODEL"), model)
    elif harness == "opencode":
        if opencode_major == 1:
            # V1 inserts this on startup if absent. Include it in the managed
            # snapshot so merely launching the client does not break undo.
            if "$schema" not in doc.value:
                doc = doc.set(("$schema",), "https://opencode.ai/config.json")
            doc = doc.set(
                ("provider", "ixway"),
                {
                    "npm": "@ai-sdk/openai-compatible",
                    "name": "Ixway",
                    "options": {
                        "baseURL": api,
                        "apiKey": key,
                        "headers": {HEADER: "opencode"},
                    },
                    "models": {model: {"name": model}},
                },
            )
        else:
            doc = doc.set(
                ("providers", "ixway"),
                {
                    "name": "Ixway",
                    "package": "@opencode/ai/providers/openai-compatible",
                    "settings": {
                        "baseURL": api,
                        "apiKey": key,
                        "headers": {HEADER: "opencode"},
                    },
                    "models": {model: {"name": model}},
                },
            )
        doc = doc.set(("model",), "ixway/" + model)
    elif harness == "pi":
        doc = doc.set(
            ("providers", "ixway"),
            {
                "baseUrl": api,
                "api": "openai-completions",
                "apiKey": key,
                "headers": {HEADER: "pi"},
                "models": [{"id": model, "name": model}],
            },
        )
    elif harness == "lemieux":
        doc = doc.set(("ixway", "enabled"), True).set(("ixway", "endpoint"), endpoint)
        doc = doc.set(("ixway", "api_key"), key).set(
            ("ixway", "model"), "ixway:" + model
        )
        doc = doc.set(("ixway", "headers", HEADER), "lemieux")
    elif harness == "droid":
        models = doc.value.get("customModels", [])
        if not isinstance(models, list):
            raise ConnectError("Droid customModels is not an array.")
        if any(
            isinstance(m, dict) and m.get("baseUrl") == api and m.get("model") == model
            for m in models
        ):
            raise ConnectError(
                "Droid already has an unmanaged custom model for this Ixway endpoint and model."
            )
        doc = doc.append(
            ("customModels",),
            {
                "model": model,
                "displayName": model + " (Ixway)",
                "baseUrl": api,
                "apiKey": key,
                "provider": "generic-chat-completion-api",
                "extraHeaders": {HEADER: "droid"},
            },
        )
    elif harness == "qwen-code":
        providers = doc.value.get("modelProviders", {})
        entries = providers.get("openai", []) if isinstance(providers, dict) else None
        if not isinstance(entries, list):
            raise ConnectError("Qwen Code modelProviders.openai is not an array.")
        if any(
            isinstance(m, dict) and m.get("id") == model and m.get("baseUrl") == api
            for m in entries
        ):
            raise ConnectError(
                "Qwen Code already has an unmanaged provider entry for this Ixway endpoint and model."
            )
        doc = doc.append(
            ("modelProviders", "openai"),
            {
                "id": model,
                "name": model + " (Ixway)",
                "baseUrl": api,
                "envKey": QWEN_KEY_ENV,
                "generationConfig": {"customHeaders": {HEADER: "qwen-code"}},
            },
        )
        doc = doc.set(("env", QWEN_KEY_ENV), key)
        doc = doc.set(("security", "auth", "selectedType"), "openai")
        doc = doc.set(("model", "name"), model)
    elif harness == "copilot-cli":
        providers = doc.value.get("providers", [])
        if not isinstance(providers, list):
            raise ConnectError("Copilot CLI providers is not an array.")
        if any(isinstance(p, dict) and p.get("name") == "ixway" for p in providers):
            raise ConnectError(
                "Copilot CLI already has an unmanaged ixway provider. Rename it or disconnect the managed configuration first."
            )
        # Copilot CLI sends the OpenAI SDK's generic user agent, so only the
        # documented provider `headers` object (providers.json reference)
        # identifies it; Copilot CLI 1.0.117 sent it on every request.
        doc = doc.append(
            ("providers",),
            {
                "name": "ixway",
                "type": "openai",
                "baseUrl": api,
                "apiKey": key,
                "wireApi": "completions",
                "headers": {HEADER: "copilot-cli"},
            },
        )
        doc = doc.append(("models",), {"id": model, "provider": "ixway"})
    return doc.text


# A dedicated name: a shell export of this variable takes precedence over the
# settings env section, so a generic name could silently select another key.
QWEN_KEY_ENV = "IXWAY_QWEN_API_KEY"


GEMINI_AUTH_TYPE = "gemini-api-key"
_DOTENV_LINE = re.compile(r"^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=")


def _gemini_env(original, endpoint, key, model):
    """Gemini CLI's ~/.gemini/.env: the Ixway origin (the SDK appends
    /v1beta), the Ixway key as GEMINI_API_KEY, and the harness header.

    Lines for other variables are kept as written; the managed ones are
    replaced in place, or appended."""
    values = {
        "GOOGLE_GEMINI_BASE_URL": endpoint,
        "GEMINI_API_KEY": key,
        "GEMINI_CLI_CUSTOM_HEADERS": f"{HEADER}: gemini-cli",
    }
    if model:
        values["GEMINI_MODEL"] = model
    for name, value in values.items():
        if any(ch in value for ch in '"\\\n\r'):
            raise ConnectError(f"{name} cannot be written to a .env file: {value!r}")
    lines = (original or "").splitlines()
    written = set()
    out = []
    for line in lines:
        match = _DOTENV_LINE.match(line)
        name = match.group(1) if match else None
        if name in values:
            if name not in written:
                out.append(f'{name}="{values[name]}"')
                written.add(name)
            continue
        out.append(line)
    missing = [name for name in values if name not in written]
    if missing:
        if out and out[-1].strip():
            out.append("")
        out.append("# Added by Ixway Connect; `ixway disconnect --harnesses gemini-cli` restores this file.")
        out.extend(f'{name}="{values[name]}"' for name in missing)
    return "\n".join(out) + "\n"


def _aider(original, api, key, model, home):
    doc = YamlDocument(original, "Aider .aider.conf.yml")
    settings = str(((home or Path.home()) / AIDER_MODEL_SETTINGS).absolute())
    existing = doc.value("model-settings-file")
    if "model-settings-file" in doc.roots and existing != json.dumps(settings):
        raise ConnectError(
            "Aider already sets model-settings-file; merge the Ixway header entry into that file manually or remove the option before connecting."
        )
    for field, value in (
        ("openai-api-base", api),
        ("openai-api-key", key),
        ("model", "openai/" + model),
        ("model-settings-file", settings),
    ):
        doc = doc.set(field, value)
    return doc.text


def _continue(original, api, key, model):
    name = model + " (Ixway)"
    if json.dumps(name) in (original or ""):
        raise ConnectError(
            f"Continue already has a model named {name!r}; rename it before connecting."
        )
    doc = YamlDocument(
        original or "name: Local Config\nversion: 1.0.0\nschema: v1\n",
        "Continue config.yaml",
    )
    # Prepended, so a new session's first chat model is the Ixway one.
    return doc.prepend_item(
        "models",
        {
            "name": name,
            "provider": "openai",
            "model": model,
            "apiBase": api,
            "apiKey": key,
            "requestOptions": {"headers": {HEADER: "continue"}},
        },
    ).text


def _crush(original, api, key, model):
    text = original or ""
    if re.search(r"(?m)^\s*provider\s+add\s+['\"]?ixway\b", text):
        raise ConnectError(
            "Crush already adds an unmanaged ixway provider in crushrc. Rename it or disconnect the managed configuration first."
        )
    if text and not text.endswith("\n"):
        text += "\n"
    lead = [""] if text else []
    reference = shlex.quote("ixway/" + model)
    # crushrc is a Bash script run at startup; later commands win.
    return text + "\n".join(
        [
            *lead,
            "# Added by Ixway Connect; `ixway disconnect --harnesses crush` restores this file.",
            "provider add ixway --type completions"
            f" --base-url {shlex.quote(api)}"
            f" --api-key {shlex.quote(key)}"
            f" --extra-header {HEADER} crush",
            f"model add {reference} --name {shlex.quote(model + ' (Ixway)')}",
            f"model large {reference}",
            "",
        ]
    )


# Exact values for clients whose provider settings live in editor storage or
# a keychain. Each step was taken from the vendor documentation cited in the
# README; Connect does not edit that storage.
def _receipt_document(harness, api, key, model):
    chat = api + "/chat/completions"
    steps, settings = RECEIPTS[harness]
    doc = JsonDocument("{}").set(("status",), "manual_action_required")
    for field, value in {
        "base_url": api,
        "api_key": key,
        "model": model,
        "instructions": steps,
        "settings": settings(api, chat, model) if settings else None,
    }.items():
        if value is not None:
            doc = doc.set((field,), value)
    return doc.text


# The documented examples carry token limits; replace this placeholder with
# the context window the instance advertises for the model.
CONTEXT_PLACEHOLDER = 128000

RECEIPTS = {
    "cursor": (
        "In Cursor Settings > Models, configure the OpenAI-compatible base URL and key, add/select the model, then verify in Cursor. Ixway must be reachable from Cursor's servers. Tab and other built-in routes are not covered.",
        None,
    ),
    # Both extensions' OpenAI Compatible settings have a Custom Headers list
    # (Cline 4.1.28 and Roo Code 3.54.0) that their clients send on requests.
    "cline": (
        "In Cline's settings, choose API Provider 'OpenAI Compatible', enter this base_url, api_key and model as Base URL, API Key and Model ID, and add the header from settings.headers under Custom Headers.",
        lambda api, chat, model: {"headers": {HEADER: "cline"}},
    ),
    "roo-code": (
        "In Roo Code's settings, choose API Provider 'OpenAI Compatible', enter this base_url, api_key and model as Base URL, API Key and Model, and add the header from settings.headers under Custom Headers.",
        lambda api, chat, model: {"headers": {HEADER: "roo-code"}},
    ),
    "kilo-code": (
        "In Kilo Code Settings > Providers, add a custom provider with Provider API 'OpenAI Compatible', this base_url and api_key, add the model, and add the header from settings.headers.",
        lambda api, chat, model: {"headers": {HEADER: "kilo-code"}},
    ),
    "zed": (
        "Merge settings into Zed's settings.json, then enter api_key for the Ixway provider in Zed's agent provider settings (stored in the system keychain) or export it as IXWAY_API_KEY before starting Zed. Zed documents that keys do not belong in settings.json. Set max_tokens to the model's context window.",
        lambda api, chat, model: {
            "language_models": {
                "openai_compatible": {
                    "Ixway": {
                        "api_url": api,
                        "available_models": [
                            {
                                "name": model,
                                "display_name": model + " (Ixway)",
                                "max_tokens": CONTEXT_PLACEHOLDER,
                            }
                        ],
                        "custom_headers": {HEADER: "zed"},
                    }
                }
            }
        },
    ),
    "goose": (
        "Save settings as ~/.config/goose/custom_providers/custom_ixway.json, then store api_key for that provider in goose Desktop (keychain) or export CUSTOM_IXWAY_API_KEY, and select the provider and model with goose configure. goose documents custom headers for the CLI only. Set context_limit to the model's context window.",
        lambda api, chat, model: {
            "name": "custom_ixway",
            "engine": "openai",
            "display_name": "Ixway",
            "api_key_env": "CUSTOM_IXWAY_API_KEY",
            "base_url": chat,
            "models": [{"name": model, "context_limit": CONTEXT_PLACEHOLDER}],
            "headers": {HEADER: "goose"},
            "supports_streaming": True,
            "requires_auth": True,
        },
    ),
    "copilot-vscode": (
        "In VS Code run 'Chat: Manage Language Models' > Add Models > Custom Endpoint, then add settings as the entry in chatLanguageModels.json; VS Code prompts for api_key through the input variable. BYOK covers chat and utility tasks only, and Copilot Business/Enterprise policy may disable it. Adjust the token limits to the model's.",
        lambda api, chat, model: {
            "name": "Ixway",
            "vendor": "customendpoint",
            "apiKey": "${input:ixwayApiKey}",
            "apiType": "chat-completions",
            "models": [
                {
                    "id": model,
                    "name": model + " (Ixway)",
                    "url": chat,
                    "toolCalling": True,
                    "maxInputTokens": CONTEXT_PLACEHOLDER,
                    "maxOutputTokens": 16000,
                    "requestHeaders": {HEADER: "copilot-vscode"},
                }
            ],
        },
    ),
}


def instructions(harness, config):
    if HARNESSES[harness].manual and harness != "cursor":
        return f"Manual setup required. Open the private connection receipt at {config} and follow its instructions; the key is not written into the client's own settings."
    return {
        "codex": "Restart Codex. User-level provider selected; validate CLI/IDE/desktop separately.",
        "claude-code": "Restart Claude Code and inspect /status. Managed/project settings can override this user configuration.",
        "opencode": "Restart OpenCode. The ixway provider/model is selected; project config may override it.",
        "pi": "Restart Pi for the configured default. Existing sessions retain their model; use /model to select Ixway in those sessions.",
        "lemieux": "Restart lmx. The native Ixway route is enabled; LMX_ROUTER/LMX_IXWAY_URL and CLI options may override it.",
        "cursor": f"Manual endpoint setup required. Open the private connection receipt at {config}; enter its values in Cursor Settings > Models. Cursor needs network access to Ixway from its servers.",
        "aider": "Start a new aider session. A .aider.conf.yml in the git root or current directory, command-line options and environment variables override this home configuration.",
        "continue": "Reload Continue. The Ixway model is first in the models list; select it if another model is already active.",
        "copilot-cli": "Restart Copilot CLI and select the Ixway model with /model. An environment-configured provider overrides providers.json.",
        "crush": "Restart Crush. The ixway provider and large model are set in crushrc; a project crushrc can override them.",
        "droid": "Restart Droid and choose the Ixway entry under Custom Models in /model.",
        "junie": "Start Junie with --model custom:ixway, or choose it with /model.",
        "oh-my-pi": "Restart omp. The ixway provider is the default model role; check it with omp models ixway.",
        "gemini-cli": "Restart Gemini CLI. Its API-key mode now points at Ixway. Gemini CLI reads ~/.gemini/.env only in trusted folders with no closer .env file, and a shell export of GOOGLE_GEMINI_BASE_URL or GEMINI_API_KEY overrides it. Google login (oauth-personal) never routes through Ixway.",
        "qwen-code": f"Restart Qwen Code. The OpenAI protocol and Ixway model are selected; a shell export of {QWEN_KEY_ENV} or a project settings file overrides them.",
    }[harness]
