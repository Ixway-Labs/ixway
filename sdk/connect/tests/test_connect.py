import contextlib
import io
import json
import os
import stat
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError

from ixway_connect import ConnectError, __version__
from ixway_connect.adapters import HARNESSES, configure, paths
from ixway_connect.cli import main
from ixway_connect.discovery import NoRedirect, choose_model, discover, get_json, origin
from ixway_connect.documents import JsonDocument
from ixway_connect.service import apply_plan, disconnect, plan_connections, status
from ixway_connect.storage import Store, private_write, snapshot

KEY = "ixk_test_only_not_a_real_key"
URL = "https://ixway.example"
ORIGINALS = {
    "codex": b'# personal\nmodel="old"\n',
    "aider": b"# personal\ndark-mode: true\n",
    "continue": b"name: Mine\nversion: 1.0.0\nschema: v1\n",
    "crush": b"# personal\npermissions allow view\n",
    "oh-my-pi": b"# personal\nproviders:\n  local:\n    baseUrl: http://localhost:1/v1\n",
}


class ConfigTests(unittest.TestCase):
    def test_jsonc_retains_comments_arrays_and_trailing_commas(self):
        original = '{\n // retain me\n "theme": "dark" /* comment before comma */,\n "tools": [1, 2,],\n}'
        doc = JsonDocument(original).set(("provider", "ixway"), {"models": ["a"]})
        self.assertEqual(doc.value["theme"], "dark")
        self.assertEqual(doc.value["tools"], [1, 2])
        self.assertIn("// retain me", doc.text)
        self.assertIn('"theme": "dark" /* comment before comma */,', doc.text)
        self.assertEqual(
            doc.set(("provider", "ixway", "models"), ["b"]).value["provider"]["ixway"][
                "models"
            ],
            ["b"],
        )

    def test_jsonc_separator_after_comment(self):
        doc = JsonDocument('{"x": 1 /* a */ , // b\n}').set(("y",), 2)
        self.assertEqual(doc.value, {"x": 1, "y": 2})

    def test_invalid_config_refused(self):
        for bad in ('{"x":1,"x":2}', '{"x":NaN}', '{"x":1 "y":2}', "[]", "{"):
            with self.subTest(bad=bad), self.assertRaises(ConnectError):
                JsonDocument(bad)
        with self.assertRaises(ConnectError):
            JsonDocument('{"env":1}').set(("env", "KEY"), "value")

    def test_codex_preserves_unrelated_tables_and_uses_responses(self):
        original = '# retain\nmodel = "old"\napproval_policy = "on-request"\n[projects."/tmp/project"]\ntrust_level = "trusted"\n'
        result = configure("codex", original, URL, KEY, "new")
        parsed = tomllib.loads(result)
        self.assertEqual(parsed["model"], "new")
        self.assertEqual(parsed["projects"], tomllib.loads(original)["projects"])
        provider = parsed["model_providers"]["ixway"]
        self.assertEqual(provider["base_url"], URL + "/v1")
        self.assertEqual(provider["wire_api"], "responses")
        self.assertEqual(
            provider["http_headers"], {"x-ixway-key": KEY, "x-ixway-harness": "codex"}
        )
        self.assertFalse(provider["requires_openai_auth"])
        self.assertIn("# retain", result)

    def test_codex_client_login_preserves_model_and_quoted_layout_refuses(self):
        parsed = tomllib.loads(
            configure("codex", 'model="mine"\n', URL, KEY, None, "client")
        )
        self.assertEqual(parsed["model"], "mine")
        self.assertTrue(parsed["model_providers"]["ixway"]["requires_openai_auth"])
        for source in (
            '"model" = "old"\n',
            '[model_providers.ixway]\nname="mine"',
            "model_providers=1",
        ):
            with self.subTest(source=source), self.assertRaises(ConnectError):
                configure("codex", source, URL, KEY, "new")

    def test_claude_preserves_headers_permissions_and_client_auth(self):
        original = json.dumps(
            {
                "env": {
                    "ANTHROPIC_CUSTOM_HEADERS": "X-Other: keep\nx-ixway-key: old",
                    "ANTHROPIC_API_KEY": "provider-secret",
                },
                "permissions": {"deny": ["Bash(rm *)"]},
            }
        )
        client = JsonDocument(
            configure("claude-code", original, URL, KEY, None, "client")
        ).value
        self.assertEqual(client["env"]["ANTHROPIC_API_KEY"], "provider-secret")
        self.assertEqual(client["permissions"], json.loads(original)["permissions"])
        self.assertEqual(
            client["env"]["ANTHROPIC_CUSTOM_HEADERS"],
            "X-Other: keep\nx-ixway-key: " + KEY + "\nx-ixway-harness: claude-code",
        )
        gateway = JsonDocument(
            configure("claude-code", original, URL, KEY, "model")
        ).value
        self.assertEqual(gateway["env"]["ANTHROPIC_BASE_URL"], URL)
        self.assertEqual(gateway["env"]["ANTHROPIC_AUTH_TOKEN"], KEY)
        self.assertEqual(gateway["env"]["ANTHROPIC_API_KEY"], "")
        with self.assertRaises(ConnectError):
            configure("claude-code", '{"apiKeyHelper":"existing"}', URL, KEY, "model")

    def test_opencode_generations(self):
        for major, field, package, options in (
            (1, "provider", "npm", "options"),
            (2, "providers", "package", "settings"),
        ):
            with self.subTest(major=major):
                source = (
                    '{// keep\n"theme":"dark", "'
                    + field
                    + '":{"other":{"name":"keep"}},}'
                )
                result = JsonDocument(
                    configure(
                        "opencode", source, URL, KEY, "ixway/auto", opencode_major=major
                    )
                ).value
                self.assertEqual(result["model"], "ixway/ixway/auto")
                self.assertEqual(result[field]["other"], {"name": "keep"})
                self.assertIn(package, result[field]["ixway"])
                self.assertEqual(result[field]["ixway"][options]["apiKey"], KEY)
                self.assertEqual(
                    result[field]["ixway"][options]["headers"],
                    {"x-ixway-harness": "opencode"},
                )

    def test_harness_headers_are_provider_scoped_and_preserve_lemieux_headers(self):
        codex = tomllib.loads(configure("codex", "", URL, KEY, "model"))
        self.assertEqual(
            codex["model_providers"]["ixway"]["http_headers"]["x-ixway-harness"],
            "codex",
        )
        pi = JsonDocument(configure("pi", "", URL, KEY, "model")).value
        self.assertEqual(pi["providers"]["ixway"]["headers"], {"x-ixway-harness": "pi"})
        lmx = JsonDocument(
            configure(
                "lemieux",
                '{"ixway":{"headers":{"x-ixway-application":"project"}}}',
                URL,
                KEY,
                "model",
            )
        ).value
        self.assertEqual(
            lmx["ixway"]["headers"],
            {"x-ixway-application": "project", "x-ixway-harness": "lemieux"},
        )
        claude = JsonDocument(
            configure(
                "claude-code",
                '{"env":{"ANTHROPIC_CUSTOM_HEADERS":"X-Ixway-Harness: stale"}}',
                URL,
                KEY,
                "model",
            )
        ).value
        self.assertNotIn("stale", claude["env"]["ANTHROPIC_CUSTOM_HEADERS"])
        self.assertEqual(
            claude["env"]["ANTHROPIC_CUSTOM_HEADERS"].count("x-ixway-harness:"), 1
        )

    def test_opencode_schema_prevents_first_launch_rewrite_and_preserves_existing(self):
        result = JsonDocument(configure("opencode", "", URL, KEY, "model")).value
        self.assertEqual(result["$schema"], "https://opencode.ai/config.json")
        existing = '{"$schema":"https://example.test/custom-schema","theme":"dark"}'
        result = JsonDocument(configure("opencode", existing, URL, KEY, "model")).value
        self.assertEqual(result["$schema"], "https://example.test/custom-schema")

    def test_pi_lemieux_and_cursor_shapes(self):
        pi = JsonDocument(
            configure("pi", '{"providers":{"other":{}}}', URL, KEY, "auto")
        ).value
        self.assertEqual(pi["providers"]["ixway"]["api"], "openai-completions")
        self.assertIn("other", pi["providers"])
        lmx = JsonDocument(
            configure("lemieux", '{"ixway":{"effort":"high"}}', URL, KEY, "auto")
        ).value
        self.assertEqual(lmx["ixway"]["model"], "ixway:auto")
        self.assertEqual(lmx["ixway"]["effort"], "high")
        cursor = JsonDocument(configure("cursor", "", URL, KEY, "auto")).value
        self.assertEqual(cursor["status"], "manual_action_required")
        self.assertIn("servers", cursor["instructions"])


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.store = Store(self.home / ".config/ixway")

    def plan(self, names=None, key=KEY):
        names = names or list(HARNESSES)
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

    def test_all_harnesses_connect_update_disconnect_preserve_exact_originals(self):
        original = {}
        for name, harness in HARNESSES.items():
            path, _ = paths(self.home, name, {})
            if not harness.manual and name != "junie":
                value = ORIGINALS.get(name, b'{"personal":true}\n')
                private_write(path, value)
                original[path] = value
        plan = self.plan()
        self.assertFalse(self.store.path.exists())  # preview never writes
        self.assertNotIn(KEY, json.dumps(plan["summary"]))
        apply_plan(self.store, plan)
        self.assertEqual(set(status(self.store)["harnesses"]), set(HARNESSES))
        self.assertNotIn(KEY, json.dumps(status(self.store)))
        pi = json.loads((self.home / ".pi/agent/settings.json").read_text())
        self.assertEqual(pi, {"defaultProvider": "ixway", "defaultModel": "model"})
        for entry in self.store.load()["harnesses"].values():
            for record in entry["files"]:
                self.assertEqual(
                    stat.S_IMODE(Path(record["path"]).stat().st_mode), 0o600
                )
        first = {p: p.read_bytes() for p in original}
        apply_plan(self.store, self.plan())  # an identical re-run is idempotent
        self.assertEqual({p: p.read_bytes() for p in original}, first)
        apply_plan(self.store, self.plan(key="ixk_rotated_test_key"))
        for path in original:
            self.assertNotIn(KEY.encode(), path.read_bytes())
        disconnect(self.store, list(HARNESSES))
        self.assertEqual(self.store.load()["harnesses"], {})
        for path, value in original.items():
            self.assertEqual(path.read_bytes(), value)
        self.assertFalse((self.home / ".pi/agent/settings.json").exists())
        self.assertFalse((self.home / ".cursor/skills/ixway/SKILL.md").exists())
        for created in (
            ".config/ixway/aider.model.settings.yml",
            ".junie/models/ixway.json",
            ".omp/agent/config.yml",
        ):
            self.assertFalse((self.home / created).exists(), created)

    def test_disconnect_conflict_preflights_all_files(self):
        apply_plan(self.store, self.plan())
        pi = self.home / ".pi/agent/settings.json"
        pi.write_text('{"new_user_edit":true}')
        before = (self.home / ".codex/config.toml").read_bytes()
        with self.assertRaises(ConnectError):
            disconnect(self.store, list(HARNESSES))
        self.assertEqual((self.home / ".codex/config.toml").read_bytes(), before)
        self.assertIn("new_user_edit", pi.read_text())

    def test_preview_to_apply_conflict(self):
        plan = self.plan(["codex"])
        private_write(self.home / ".codex/config.toml", b'model="new edit"\n')
        with self.assertRaises(ConnectError):
            apply_plan(self.store, plan)
        self.assertFalse(self.store.path.exists())

    def test_failure_rolls_back_prior_writes(self):
        from ixway_connect import storage

        write = storage.private_write
        calls = []

        def fail_once(path, content, *args):
            if path.name == "settings.json" and not calls:
                calls.append(path)
                raise OSError("injected failure")
            return write(path, content, *args)

        plan = self.plan(["codex", "claude-code"])
        with (
            patch.object(storage, "private_write", side_effect=fail_once),
            self.assertRaises(OSError),
        ):
            apply_plan(self.store, plan)
        self.assertEqual(self.store.load(), {"version": 1, "harnesses": {}})
        self.assertFalse((self.home / ".codex/config.toml").exists())

    def test_interrupted_journal_recovery(self):
        target = self.home / "config.json"
        private_write(target, b"original", 0o640)
        record = snapshot(target, b"new")
        self.store.save({"version": 1, "harnesses": {}, "pending": [record]})
        private_write(target, b"new")
        self.assertTrue(self.store.recover())
        self.assertEqual(target.read_bytes(), b"original")
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o640)
        self.assertFalse(self.store.recover())

    def test_symlinks_refused(self):
        target = self.home / "real"
        target.mkdir()
        (self.home / ".codex").symlink_to(target, target_is_directory=True)
        with self.assertRaises(ConnectError):
            self.plan(["codex"])
        self.assertEqual(list(target.iterdir()), [])

    def test_jsonc_path_and_override_refusal(self):
        root = self.home / ".config/opencode"
        private_write(root / "opencode.jsonc", b'{/* keep */"theme":"dark",}')
        apply_plan(self.store, self.plan(["opencode"]))
        self.assertIn("/* keep */", (root / "opencode.jsonc").read_text())
        self.assertFalse((root / "opencode.json").exists())
        with self.assertRaises(ConnectError):
            paths(self.home, "opencode", {"OPENCODE_CONFIG_CONTENT": "{}"})

    def test_interactive_multiselect_uses_one_setup(self):
        stream = io.StringIO()
        with (
            patch.dict(os.environ, {}, clear=True),
            patch("sys.stdin.isatty", return_value=True),
            patch(
                "builtins.input",
                side_effect=["1,2,5", URL, "gateway", "gateway", "yes"],
            ),
            patch("getpass.getpass", return_value=KEY),
            contextlib.redirect_stdout(stream),
        ):
            result = main(
                [
                    "--home",
                    str(self.home),
                    "connect",
                    "--skip-check",
                    "--model",
                    "codex=model",
                    "--model",
                    "claude-code=model",
                    "--model",
                    "pi=model",
                ]
            )
        self.assertEqual(result, 0)
        self.assertEqual(
            set(self.store.load()["harnesses"]), {"codex", "claude-code", "pi"}
        )
        self.assertNotIn(KEY, stream.getvalue())

    def test_doctor_reuses_discovery_but_keeps_cursor_assisted(self):
        apply_plan(self.store, self.plan())
        catalogue = {
            "descriptor": {
                "ingress_dialects": {
                    "responses": {},
                    "anthropic": {},
                    "openai_chat": {},
                    "gemini": {},
                }
            },
            "models": [
                {
                    "id": "model",
                    "ixway_ingress_dialects": [
                        "responses",
                        "anthropic",
                        "openai_chat",
                        "gemini",
                    ],
                }
            ],
            "policy": {},
        }
        stream = io.StringIO()
        with (
            patch("ixway_connect.cli.discover", return_value=catalogue) as discovery,
            contextlib.redirect_stdout(stream),
        ):
            self.assertEqual(main(["--home", str(self.home), "doctor"]), 0)
        discovery.assert_called_once_with(URL, KEY)
        result = json.loads(stream.getvalue())
        self.assertEqual(result["cursor"]["state"], "manual_action_required")
        self.assertTrue(all(not value["inference_tested"] for value in result.values()))
        self.assertNotIn(KEY, stream.getvalue())

    def test_cli_dry_run_no_writes_then_apply_and_disconnect_all(self):
        args = [
            "--home",
            str(self.home),
            "connect",
            "--harnesses",
            "codex,pi",
            "--endpoint",
            URL,
            "--skip-check",
            "--model",
            "codex=model",
            "--model",
            "pi=model",
        ]
        stream = io.StringIO()
        with (
            patch.dict(os.environ, {"IXWAY_API_KEY": KEY}),
            contextlib.redirect_stdout(stream),
        ):
            self.assertEqual(main([*args, "--dry-run"]), 0)
            self.assertEqual(list(self.home.iterdir()), [])
            self.assertEqual(main([*args, "--yes"]), 0)
            self.assertEqual(main(["--home", str(self.home), "status"]), 0)
            self.assertEqual(
                main(
                    [
                        "--home",
                        str(self.home),
                        "disconnect",
                        "--harnesses",
                        "all",
                        "--yes",
                    ]
                ),
                0,
            )
        self.assertNotIn(KEY, stream.getvalue())


class DiscoveryTests(unittest.TestCase):
    def test_origin_restrictions(self):
        self.assertEqual(origin("http://localhost:4000/v1/"), "http://localhost:4000")
        self.assertEqual(origin("http://[::1]:4000"), "http://[::1]:4000")
        for value in (
            "http://example.com",
            "https://user:pass@example.com",
            "https://example.com?a=b",
            "https://example.com/path",
            "https://example.com/\n",
        ):
            with self.subTest(value=value), self.assertRaises(ConnectError):
                origin(value)

    def test_redirect_handler_never_forwards_key(self):
        self.assertIsNone(
            NoRedirect().redirect_request(
                None, None, 302, "", {}, "https://attacker.example"
            )
        )

    def test_descriptor_cannot_redirect_authenticated_discovery(self):
        with patch(
            "ixway_connect.discovery.get_json",
            return_value={"product": "ixway", "models_url": "https://attacker.example"},
        ) as get:
            with self.assertRaises(ConnectError):
                discover(URL, KEY)
            get.assert_called_once_with(URL + "/.well-known/ixway", opener=None)

    def test_authenticated_discovery_and_defaults(self):
        descriptor = {"product": "ixway", "ingress_dialects": {"responses": {}}}
        data = {
            "data": [{"id": "model", "ixway_ingress_dialects": ["responses"]}],
            "ixway_client": {"default_profile": {"status": "available", "id": "model"}},
        }
        with patch(
            "ixway_connect.discovery.get_json", side_effect=[descriptor, data]
        ) as get:
            catalogue = discover(URL, KEY)
            self.assertEqual(get.call_args_list[1].args, (URL + "/v1/models", KEY))
        self.assertEqual(choose_model(catalogue, "responses"), "model")
        catalogue["policy"]["default_profile"] = {"status": "unavailable"}
        with self.assertRaises(ConnectError):
            choose_model(catalogue, "responses")
        self.assertEqual(choose_model(catalogue, "responses", "model"), "model")
        with self.assertRaises(ConnectError):
            choose_model(catalogue, "anthropic")

    def test_http_errors_do_not_echo_sensitive_response(self):
        body = io.BytesIO(KEY.encode())

        class Opener:
            def open(self, request, timeout):
                raise HTTPError(
                    request.full_url, 401, KEY, {}, body
                )

        with self.assertRaises(ConnectError) as error:
            get_json(URL, KEY, opener=Opener())
        self.assertNotIn(KEY, str(error.exception))
        self.assertIn("401", str(error.exception))
        self.assertTrue(body.closed)

    def test_bounded_response_and_authentication_headers(self):
        requests = []

        class Response(io.BytesIO):
            status = 200

        class Opener:
            body = b'{"ok":true}'

            def open(self, request, timeout):
                requests.append((request, timeout))
                return Response(self.body)

        opener = Opener()
        self.assertEqual(get_json(URL, KEY, opener=opener), {"ok": True})
        self.assertEqual(requests[0][0].get_header("X-ixway-key"), KEY)
        self.assertEqual(
            requests[0][0].get_header("User-agent"), f"ixway-connect/{__version__}"
        )
        self.assertEqual(requests[0][1], 10)
        self.assertEqual(get_json(URL, opener=opener), {"ok": True})
        self.assertIsNone(requests[1][0].get_header("X-ixway-key"))
        self.assertEqual(
            requests[1][0].get_header("User-agent"), f"ixway-connect/{__version__}"
        )
        opener.body = b" " * 2_000_001
        with self.assertRaisesRegex(ConnectError, "exceeds"):
            get_json(URL, opener=opener)

    def test_malformed_metadata_is_safe_error(self):
        for data in (
            {"data": [], "ixway_client": []},
            {"data": [], "ixway_client": {"default_profile": "wrong"}},
            {"data": [{"id": "x", "ixway_ingress_dialects": None}]},
        ):
            # An empty policy has no default and is valid; nonempty malformed shapes aren't.
            if data.get("ixway_client") == []:
                data["ixway_client"] = ["wrong"]
            with (
                patch(
                    "ixway_connect.discovery.get_json",
                    side_effect=[{"product": "ixway", "ingress_dialects": {}}, data],
                ),
                self.assertRaises(ConnectError),
            ):
                discover(URL, KEY)


class PackagingTests(unittest.TestCase):
    def test_plugin_source_has_synchronized_manifest_and_skill(self):
        from package_plugin import ENTRIES, validate

        plugin = validate()
        self.assertTrue(all((plugin / entry).is_file() for entry in ENTRIES))


if __name__ == "__main__":
    unittest.main()
