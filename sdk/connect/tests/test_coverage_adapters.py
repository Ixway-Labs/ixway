"""Adapters for the clients added after the first six (aider through Copilot).

Each test writes into a temporary home only. PyYAML, when importable, checks
that YAML output parses to the intended values; it is never a runtime
dependency of Ixway Connect.
"""

import json
import shlex
import tempfile
import unittest
from pathlib import Path

from ixway_connect import ConnectError
from ixway_connect.adapters import (
    HARNESSES,
    QWEN_KEY_ENV,
    configure,
    configure_extra,
    paths,
)
from ixway_connect.documents import JsonDocument, YamlDocument
from ixway_connect.service import apply_plan, disconnect, plan_connections
from ixway_connect.storage import Store, private_write

try:
    import yaml
except ImportError:  # pragma: no cover - depends on the local interpreter
    yaml = None

KEY = "ixk_test_only_not_a_real_key"
URL = "https://ixway.example"
API = URL + "/v1"
HOME = Path("/home/tester")


def parsed(text):
    return yaml.safe_load(text) if yaml else None


class YamlDocumentTests(unittest.TestCase):
    def test_root_scalars_are_replaced_or_appended_and_comments_kept(self):
        doc = YamlDocument("# keep\nmodel: old # mine\nother: [1, 2]\n")
        doc = doc.set("model", "new").set("added", "x: y")
        self.assertEqual(
            doc.text, '# keep\nmodel: "new"\nother: [1, 2]\nadded: "x: y"\n'
        )
        if yaml:
            self.assertEqual(
                parsed(doc.text), {"model": "new", "other": [1, 2], "added": "x: y"}
            )

    def test_unsupported_layouts_are_refused(self):
        for bad in (
            "{a: 1}\n",
            "- a\n",
            "  indented: 1\n",
            "a: 1\na: 2\n",
            "a:\n\t- b\n",
            '"quoted": 1\n',
        ):
            with self.subTest(bad=bad), self.assertRaises(ConnectError):
                YamlDocument(bad)
        with self.assertRaises(ConnectError):
            YamlDocument("model:\n  - x\n").set("model", "y")
        with self.assertRaises(ConnectError):
            YamlDocument("roles: {default: x}\n").set_child("roles", "default", "y")
        with self.assertRaises(ConnectError):
            YamlDocument("roles:\n  - x\n").set_child("roles", "default", "y")
        with self.assertRaises(ConnectError):
            YamlDocument("roles:\n  default:\n    nested: 1\n").set_child(
                "roles", "default", "y"
            )
        with self.assertRaises(ConnectError):
            YamlDocument("models: [a]\n").prepend_item("models", {})
        with self.assertRaises(ConnectError):
            YamlDocument("models:\n  a: 1\n").prepend_item("models", {})

    def test_children_and_sequence_items_keep_existing_indentation(self):
        doc = YamlDocument("roles:\n    smol: a/b\n    default: a/c\nz: 1\n")
        doc = doc.set_child("roles", "default", "ixway/m")
        self.assertEqual(
            doc.text, 'roles:\n    smol: a/b\n    default: "ixway/m"\nz: 1\n'
        )
        doc = YamlDocument("roles:\n    smol: a/b\n").set_child("roles", "new", 1)
        self.assertEqual(doc.text, "roles:\n    new: 1\n    smol: a/b\n")
        flush = YamlDocument("models:\n- name: a\n  model: b\nother: 1\n")
        flush = flush.prepend_item("models", {"name": "c"})
        self.assertEqual(
            flush.text, 'models:\n- {"name": "c"}\n- name: a\n  model: b\nother: 1\n'
        )
        if yaml:
            self.assertEqual(
                parsed(flush.text),
                {"models": [{"name": "c"}, {"name": "a", "model": "b"}], "other": 1},
            )

    def test_json_array_append_retains_comments(self):
        doc = JsonDocument('{"a": [1, /* keep */ 2,], "b": []}')
        doc = doc.append(("a",), 3).append(("b",), {"x": 1}).append(("c",), "new")
        self.assertEqual(doc.value, {"a": [1, 2, 3], "b": [{"x": 1}], "c": ["new"]})
        self.assertIn("/* keep */", doc.text)
        with self.assertRaises(ConnectError):
            JsonDocument('{"a": {}}').append(("a",), 1)


class AdapterTests(unittest.TestCase):
    def configure(self, name, original="", model="team/coding"):
        return configure(name, original, URL, KEY, model, home=HOME)

    def test_aider_root_options_and_owned_header_file(self):
        original = "# mine\ndark-mode: true\nmodel: gpt-4o\n"
        text = self.configure("aider", original)
        self.assertTrue(text.startswith("# mine\ndark-mode: true\n"))
        settings = str(HOME / ".config/ixway/aider.model.settings.yml")
        if yaml:
            self.assertEqual(
                parsed(text),
                {
                    "dark-mode": True,
                    "model": "openai/team/coding",
                    "openai-api-base": API,
                    "openai-api-key": KEY,
                    "model-settings-file": settings,
                },
            )
        extra = configure_extra(
            "aider", Path(settings), "", "team/coding", Path("/x")
        )
        if yaml:
            self.assertEqual(
                parsed(extra),
                [
                    {
                        "name": "openai/team/coding",
                        "extra_params": {
                            "extra_headers": {"x-ixway-harness": "aider"}
                        },
                    }
                ],
            )
        with self.assertRaises(ConnectError):
            configure_extra("aider", Path(settings), "- name: x\n", "m", Path("/x"))
        for bad in ("model-settings-file: /mine.yml\n", "model:\n  - a\n", "{}"):
            with self.subTest(bad=bad), self.assertRaises(ConnectError):
                self.configure("aider", bad)

    def test_continue_creates_or_prepends_model(self):
        created = self.configure("continue")
        existing = "name: Mine\nversion: 1.0.0\nschema: v1\nmodels:\n  - name: Local\n    provider: ollama\n    model: qwen\n"
        updated = self.configure("continue", existing)
        self.assertIn("  - name: Local\n    provider: ollama\n", updated)
        entry = {
            "name": "team/coding (Ixway)",
            "provider": "openai",
            "model": "team/coding",
            "apiBase": API,
            "apiKey": KEY,
            "requestOptions": {"headers": {"x-ixway-harness": "continue"}},
        }
        if yaml:
            self.assertEqual(
                parsed(created),
                {
                    "name": "Local Config",
                    "version": "1.0.0",
                    "schema": "v1",
                    "models": [entry],
                },
            )
            self.assertEqual(parsed(updated)["models"][0], entry)
            self.assertEqual(parsed(updated)["models"][1]["name"], "Local")
        with self.assertRaises(ConnectError):
            self.configure("continue", updated)  # an unmanaged duplicate name
        with self.assertRaises(ConnectError):
            self.configure("continue", "models: [{name: a}]\n")

    def test_continue_refuses_to_shadow_legacy_json(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory).resolve()
            private_write(home / ".continue/config.json", b"{}")
            with self.assertRaises(ConnectError):
                paths(home, "continue", {})
            config, skill = paths(home, "continue", {"CONTINUE_GLOBAL_DIR": "/c"})
            self.assertEqual((config, skill), (Path("/c/config.yaml"), None))

    def test_crush_appends_quoted_commands(self):
        original = "# mine\npermissions allow view"
        text = configure(
            "crush", original, URL, "ixk_it's", "team/coding", home=HOME
        )
        self.assertTrue(text.startswith("# mine\npermissions allow view\n\n# Added"))
        lines = text.splitlines()
        provider = shlex.split(next(l for l in lines if l.startswith("provider")))
        self.assertEqual(
            provider,
            [
                "provider",
                "add",
                "ixway",
                "--type",
                "completions",
                "--base-url",
                API,
                "--api-key",
                "ixk_it's",
                "--extra-header",
                "x-ixway-harness",
                "crush",
            ],
        )
        self.assertIn("model large ixway/team/coding", lines)
        with self.assertRaises(ConnectError):
            self.configure("crush", "provider add ixway --type completions\n")

    def test_droid_appends_custom_model(self):
        original = '{\n  // mine\n  "customModels": [{"model": "local", "baseUrl": "http://x"}],\n  "theme": "dark"\n}'
        doc = JsonDocument(self.configure("droid", original))
        self.assertIn("// mine", doc.text)
        self.assertEqual(doc.value["theme"], "dark")
        self.assertEqual(doc.value["customModels"][0]["model"], "local")
        self.assertEqual(
            doc.value["customModels"][1],
            {
                "model": "team/coding",
                "displayName": "team/coding (Ixway)",
                "baseUrl": API,
                "apiKey": KEY,
                "provider": "generic-chat-completion-api",
                "extraHeaders": {"x-ixway-harness": "droid"},
            },
        )
        with self.assertRaises(ConnectError):
            self.configure("droid", doc.text)
        with self.assertRaises(ConnectError):
            self.configure("droid", '{"customModels": {}}')

    def test_qwen_code_provider_key_protocol_and_default(self):
        original = json.dumps(
            {
                "modelProviders": {"openai": [{"id": "mine", "envKey": "MINE"}]},
                "env": {"MINE": "secret"},
                "ui": {"theme": "dark"},
            }
        )
        value = JsonDocument(self.configure("qwen-code", original)).value
        self.assertEqual(value["ui"], {"theme": "dark"})
        self.assertEqual(value["env"], {"MINE": "secret", QWEN_KEY_ENV: KEY})
        self.assertEqual(value["modelProviders"]["openai"][0]["id"], "mine")
        self.assertEqual(
            value["modelProviders"]["openai"][1],
            {
                "id": "team/coding",
                "name": "team/coding (Ixway)",
                "baseUrl": API,
                "envKey": QWEN_KEY_ENV,
                "generationConfig": {"customHeaders": {"x-ixway-harness": "qwen-code"}},
            },
        )
        self.assertEqual(value["security"], {"auth": {"selectedType": "openai"}})
        self.assertEqual(value["model"], {"name": "team/coding"})
        for bad in (
            self.configure("qwen-code", original),
            '{"modelProviders": {"openai": {}}}',
            '{"model": "string"}',
        ):
            with self.subTest(bad=bad), self.assertRaises(ConnectError):
                self.configure("qwen-code", bad)

    def test_gemini_cli_env_keeps_other_lines_and_selects_gateway_auth(self):
        original = (
            "# mine\n"
            "GEMINI_API_KEY=old\n"
            "export OTHER=1\n"
            'GOOGLE_GEMINI_BASE_URL="https://old.example"\n'
            "GEMINI_API_KEY=duplicate\n"
        )
        text = self.configure("gemini-cli", original)
        self.assertEqual(
            text,
            "# mine\n"
            f'GEMINI_API_KEY="{KEY}"\n'
            "export OTHER=1\n"
            f'GOOGLE_GEMINI_BASE_URL="{URL}"\n'
            "\n"
            "# Added by Ixway Connect; `ixway disconnect --harnesses gemini-cli` restores this file.\n"
            'GEMINI_CLI_CUSTOM_HEADERS="x-ixway-harness: gemini-cli"\n'
            'GEMINI_MODEL="team/coding"\n',
        )
        # The origin, never /v1 or /v1beta: the SDK appends the API version.
        self.assertNotIn(URL + "/v1", text)
        fresh = configure("gemini-cli", "", URL, KEY, None, home=HOME)
        self.assertNotIn("GEMINI_MODEL", fresh)
        kept = configure("gemini-cli", "GEMINI_MODEL=mine\n", URL, KEY, None, home=HOME)
        self.assertIn("GEMINI_MODEL=mine\n", kept)
        settings = JsonDocument(
            configure_extra(
                "gemini-cli",
                HOME / ".gemini/settings.json",
                '{"security": {"auth": {"selectedType": "oauth-personal"}}, "ui": {}}',
                "team/coding",
                HOME / ".gemini/.env",
            )
        ).value
        self.assertEqual(
            settings, {"security": {"auth": {"selectedType": "gemini-api-key"}}, "ui": {}}
        )
        self.assertEqual(paths(HOME, "gemini-cli", {})[0], (HOME / ".gemini/.env").absolute())
        with self.assertRaises(ConnectError):
            configure("gemini-cli", "", URL, 'bad"key', "m", home=HOME)
        with self.assertRaises(ConnectError):
            configure("gemini-cli", "", URL, KEY, "m", "client", home=HOME)

    def test_copilot_cli_provider_and_model(self):
        original = '{"providers": [{"name": "mine", "type": "anthropic"}], "models": []}'
        value = JsonDocument(self.configure("copilot-cli", original)).value
        self.assertEqual(
            value["providers"][1],
            {
                "name": "ixway",
                "type": "openai",
                "baseUrl": API,
                "apiKey": KEY,
                "wireApi": "completions",
                "headers": {"x-ixway-harness": "copilot-cli"},
            },
        )
        self.assertEqual(value["models"], [{"id": "team/coding", "provider": "ixway"}])
        with self.assertRaises(ConnectError):
            self.configure("copilot-cli", '{"providers": [{"name": "ixway"}]}')
        with self.assertRaises(ConnectError):
            paths(HOME, "copilot-cli", {"COPILOT_PROVIDERS_CONFIG": "/x.json"})

    def test_junie_owned_profile(self):
        value = JsonDocument(self.configure("junie")).value
        self.assertEqual(value["baseUrl"], API + "/chat/completions")
        self.assertEqual(value["apiType"], "OpenAICompletion")
        self.assertEqual(value["apiKey"], KEY)
        self.assertEqual(value["extraHeaders"], {"x-ixway-harness": "junie"})
        with self.assertRaises(ConnectError):
            self.configure("junie", '{"id": "mine"}')
        config, _ = paths(HOME, "junie", {"JUNIE_HOME": "/j"})
        self.assertEqual(config, Path("/j/models/ixway.json"))

    def test_oh_my_pi_provider_and_default_role(self):
        original = "# mine\nproviders:\n  local:\n    baseUrl: http://localhost:1/v1\n"
        text = self.configure("oh-my-pi", original)
        self.assertTrue(text.startswith("# mine\nproviders:\n  ixway: {"))
        provider = {
            "baseUrl": API,
            "api": "openai-completions",
            "apiKey": KEY,
            "headers": {"x-ixway-harness": "oh-my-pi"},
            "models": [{"id": "team/coding", "name": "team/coding"}],
        }
        if yaml:
            self.assertEqual(parsed(text)["providers"]["ixway"], provider)
            self.assertIn("local", parsed(text)["providers"])
        with self.assertRaises(ConnectError):
            self.configure("oh-my-pi", text)
        roles = configure_extra(
            "oh-my-pi",
            Path("config.yml"),
            "modelRoles:\n  default: a/b\n  smol: c/d\ntheme: x\n",
            "team/coding",
            Path("models.yml"),
        )
        self.assertEqual(
            roles, 'modelRoles:\n  default: "ixway/team/coding"\n  smol: c/d\ntheme: x\n'
        )

    def test_oh_my_pi_paths_respect_yaml_variants_and_refuse_legacy_json(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory).resolve()
            agent = home / ".omp/agent"
            private_write(agent / "models.json", b"{}")
            with self.assertRaises(ConnectError):
                paths(home, "oh-my-pi", {})
            private_write(agent / "models.yaml", b"providers: {}\n")
            self.assertEqual(paths(home, "oh-my-pi", {})[0], agent / "models.yaml")
            with self.assertRaises(ConnectError):
                paths(home, "oh-my-pi", {"PI_CONFIG_DIR": ".other"})

    def test_assisted_receipts_never_claim_configuration(self):
        expected_headers = {
            "cline": ("headers",),
            "roo-code": ("headers",),
            "kilo-code": ("headers",),
            "zed": ("language_models", "openai_compatible", "Ixway", "custom_headers"),
            "goose": ("headers",),
            "copilot-vscode": ("models", 0, "requestHeaders"),
        }
        for name, harness in HARNESSES.items():
            if not harness.manual:
                continue
            with self.subTest(name=name):
                value = JsonDocument(self.configure(name)).value
                self.assertEqual(value["status"], "manual_action_required")
                self.assertEqual(
                    (value["base_url"], value["api_key"], value["model"]),
                    (API, KEY, "team/coding"),
                )
                if name in expected_headers:
                    headers = value["settings"]
                    for part in expected_headers[name]:
                        headers = headers[part]
                    self.assertEqual(headers, {"x-ixway-harness": name})
                else:
                    self.assertNotIn("settings", value)
                # Editor settings never embed the raw key outside the receipt fields.
                self.assertNotIn(KEY, json.dumps(value.get("settings")))
        with self.assertRaises(ConnectError):
            configure("zed", "", URL, KEY, "m", "client")


class CoverageWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.store = Store(self.home / ".config/ixway")

    def plan(self, names, key=KEY):
        return plan_connections(
            self.store,
            self.home,
            names,
            URL,
            key,
            {n: "model" for n in names},
            {},
            verified=True,
        )

    def test_new_harnesses_install_no_skill_and_record_assisted_state(self):
        names = [n for n, h in HARNESSES.items() if h.skill is None]
        apply_plan(self.store, self.plan(names))
        state = self.store.load()["harnesses"]
        for name in names:
            self.assertEqual(
                state[name]["state"],
                "manual_action_required" if HARNESSES[name].manual else "configured",
            )
            self.assertNotIn("SKILL.md", json.dumps(state[name]["files"]))
        disconnect(self.store, names)
        self.assertEqual(
            sorted(p.name for p in self.home.rglob("*") if p.is_file()),
            ["connections.json"],
        )

    def test_unmanaged_owned_files_and_malformed_configs_are_not_overwritten(self):
        for name, path, content in (
            ("junie", ".junie/models/ixway.json", b'{"id": "mine"}'),
            ("aider", ".config/ixway/aider.model.settings.yml", b"- name: mine\n"),
            ("droid", ".factory/settings.json", b'{"customModels": '),
            ("continue", ".continue/config.yaml", b"\tmodels: []\n"),
        ):
            with self.subTest(name=name):
                target = self.home / path
                private_write(target, content)
                with self.assertRaises(ConnectError):
                    self.plan([name])
                self.assertEqual(target.read_bytes(), content)
                target.unlink()
        self.assertFalse(self.store.path.exists())


if __name__ == "__main__":
    unittest.main()
