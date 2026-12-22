"""Opt-in installed-CLI qualification with fake credentials and successful streams.

Uses isolated homes and copies a Lemieux release before allowing its boot-time
writes. Checks skill advertisement (where a skill is installed), the declared
harness header, restart/key rotation, and guarded disconnect.
No real gateway or provider is contacted. Requires local sockets and installed
CLIs; Cursor's server-mediated UI route is deliberately outside this runner.
"""

import argparse
import concurrent.futures
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ixway_connect.adapters import HARNESSES
from ixway_connect.service import apply_plan, disconnect, plan_connections
from ixway_connect.storage import Store

TOKEN = "IXWAY_HARNESS_OK_7319"
KEY = "ixk_isolated_probe_only"


def chat():
    return {
        "id": "chatcmpl-probe",
        "object": "chat.completion",
        "created": 1,
        "model": "ixway-smoke",
        "choices": [
            {
                "index": 0,
                "message": {"role": "assistant", "content": TOKEN},
                "finish_reason": "stop",
            }
        ],
        "usage": {"prompt_tokens": 20, "completion_tokens": 10, "total_tokens": 30},
    }


def events(path):
    if "/messages" in path:
        return [
            (
                "message_start",
                {
                    "type": "message_start",
                    "message": {
                        "id": "msg_probe",
                        "type": "message",
                        "role": "assistant",
                        "model": "ixway-smoke",
                        "content": [],
                        "stop_reason": None,
                        "usage": {"input_tokens": 20, "output_tokens": 0},
                    },
                },
            ),
            (
                "content_block_start",
                {
                    "type": "content_block_start",
                    "index": 0,
                    "content_block": {"type": "text", "text": ""},
                },
            ),
            (
                "content_block_delta",
                {
                    "type": "content_block_delta",
                    "index": 0,
                    "delta": {"type": "text_delta", "text": TOKEN},
                },
            ),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
            (
                "message_delta",
                {
                    "type": "message_delta",
                    "delta": {"stop_reason": "end_turn", "stop_sequence": None},
                    "usage": {"output_tokens": 10},
                },
            ),
            ("message_stop", {"type": "message_stop"}),
        ]
    if "/responses" in path:
        part = {"type": "output_text", "text": TOKEN, "annotations": []}
        item = {
            "id": "msg_probe",
            "type": "message",
            "role": "assistant",
            "status": "completed",
            "content": [part],
        }
        response = {
            "id": "resp_probe",
            "object": "response",
            "created_at": 1,
            "model": "ixway-smoke",
            "status": "in_progress",
            "output": [],
        }
        ev = [
            ("response.created", {"response": response}),
            ("response.in_progress", {"response": response}),
            (
                "response.output_item.added",
                {
                    "output_index": 0,
                    "item": {**item, "status": "in_progress", "content": []},
                },
            ),
            (
                "response.content_part.added",
                {
                    "item_id": "msg_probe",
                    "output_index": 0,
                    "content_index": 0,
                    "part": {**part, "text": ""},
                },
            ),
            (
                "response.output_text.delta",
                {
                    "item_id": "msg_probe",
                    "output_index": 0,
                    "content_index": 0,
                    "delta": TOKEN,
                },
            ),
            (
                "response.output_text.done",
                {
                    "item_id": "msg_probe",
                    "output_index": 0,
                    "content_index": 0,
                    "text": TOKEN,
                },
            ),
            (
                "response.content_part.done",
                {
                    "item_id": "msg_probe",
                    "output_index": 0,
                    "content_index": 0,
                    "part": part,
                },
            ),
            ("response.output_item.done", {"output_index": 0, "item": item}),
            (
                "response.completed",
                {
                    "response": {
                        **response,
                        "status": "completed",
                        "output": [item],
                        "usage": {
                            "input_tokens": 20,
                            "output_tokens": 10,
                            "total_tokens": 30,
                        },
                    }
                },
            ),
        ]
        return [
            (name, {"type": name, "sequence_number": i, **value})
            for i, (name, value) in enumerate(ev)
        ]
    return [
        (
            None,
            {
                "id": "chatcmpl-probe",
                "object": "chat.completion.chunk",
                "created": 1,
                "model": "ixway-smoke",
                "choices": [
                    {
                        "index": 0,
                        "delta": {"role": "assistant", "content": TOKEN},
                        "finish_reason": None,
                    }
                ],
            },
        ),
        (
            None,
            {
                "id": "chatcmpl-probe",
                "object": "chat.completion.chunk",
                "created": 1,
                "model": "ixway-smoke",
                "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                "usage": {
                    "prompt_tokens": 20,
                    "completion_tokens": 10,
                    "total_tokens": 30,
                },
            },
        ),
        (None, "[DONE]"),
    ]


CMDS = {
    "codex": [
        "exec",
        "--strict-config",
        "--skip-git-repo-check",
        "--ephemeral",
        "--json",
        "Reply OK without tools.",
    ],
    "claude-code": [
        "-p",
        "--no-session-persistence",
        "--max-turns",
        "2",
        "Reply OK without tools.",
    ],
    "opencode": ["run", "--pure", "--format", "json", "Reply OK without tools."],
    "pi": ["--print", "--no-session", "Reply OK without tools."],
    "lemieux": ["run", "Reply OK without tools."],
    "aider": [
        "--message",
        "Reply OK without tools.",
        "--yes-always",
        "--no-git",
        "--no-check-update",
        "--analytics-disable",
        "--no-show-model-warnings",
        "--no-pretty",
        "--no-restore-chat-history",
        "--map-tokens",
        "0",
    ],
}
BINS = {
    "codex": "codex",
    "claude-code": "claude",
    "opencode": "opencode",
    "pi": "pi",
    "lemieux": "lmx",
    "aider": "aider",
}


def run(name):
    binary = shutil.which(BINS[name])
    if not binary:
        print(
            json.dumps(
                {"harness": name, "passed": False, "reason": "executable_missing"}
            ),
            flush=True,
        )
        return False
    seen = []
    auth_key = [KEY]

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def send_json(self, value):
            raw = json.dumps(value).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            self.send_json(
                {
                    "product": "ixway",
                    "ingress_dialects": {
                        "responses": {},
                        "anthropic": {},
                        "openai_chat": {},
                    },
                }
                if self.path == "/.well-known/ixway"
                else {
                    "object": "list",
                    "data": [
                        {
                            "id": "ixway-smoke",
                            "object": "model",
                            "ixway_ingress_dialects": [
                                "responses",
                                "anthropic",
                                "openai_chat",
                            ],
                            "context_window": 64000,
                            "max_input_tokens": 64000,
                            "ixway_capabilities": {"tools": {"status": "supported"}},
                        }
                    ],
                }
            )

        def do_POST(self):
            body = json.loads(
                self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}"
            )
            if "count_tokens" in self.path:
                return self.send_json({"input_tokens": 20})
            seen.append(
                {
                    "skill_advertised": (
                        "/ixway/SKILL.md" in json.dumps(body)
                        or "Connect coding harnesses to Ixway" in json.dumps(body)
                    ),
                    "path": self.path,
                    "harness_ok": self.headers.get("x-ixway-harness") == name,
                    "model": body.get("model"),
                    "auth_ok": self.headers.get("x-ixway-key") == auth_key[0]
                    or self.headers.get("Authorization") == "Bearer " + auth_key[0],
                }
            )
            if not body.get("stream"):
                return self.send_json(chat())
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for kind, body in events(self.path):
                raw = body if isinstance(body, str) else json.dumps(body)
                self.wfile.write(
                    (
                        (("event: " + kind + "\n") if kind else "")
                        + "data: "
                        + raw
                        + "\n\n"
                    ).encode()
                )
                self.wfile.flush()

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="ixway-success-") as directory:
        home = Path(directory).resolve()
        project = home / "project"
        project.mkdir()
        store = Store(home / ".config/ixway")
        apply_plan(
            store,
            plan_connections(
                store,
                home,
                [name],
                f"http://127.0.0.1:{server.server_port}",
                KEY,
                {name: "ixway-smoke"},
                {},
                companion=True,
            ),
        )
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(home),
            "CODEX_HOME": str(home / ".codex"),
            "CLAUDE_CONFIG_DIR": str(home / ".claude"),
            "XDG_CONFIG_HOME": str(home / ".config"),
            "XDG_DATA_HOME": str(home / ".local/share"),
            "XDG_CACHE_HOME": str(home / ".cache"),
            "PI_CODING_AGENT_DIR": str(home / ".pi/agent"),
            "LMX_HOME": str(home / ".lmx"),
            "TERM": "dumb",
            "NO_COLOR": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_AUTOUPDATER": "1",
            "OPENCODE_DISABLE_MODELS_FETCH": "true",
            "OPENCODE_DISABLE_AUTOUPDATE": "true",
            "TMPDIR": str(home),
            # Aider (through LiteLLM) otherwise fetches a remote price map.
            "LITELLM_LOCAL_MODEL_COST_MAP": "True",
        }
        if name == "lemieux":
            release = Path(binary).resolve().parent.parent
            shutil.copytree(release, home / "release", symlinks=True)
            binary = str(home / "release/bin/lmx")
        passed = True
        try:
            for phase, key in (
                ("initial", KEY),
                ("restart_rotated_key", KEY + "_rotated"),
            ):
                auth_key[0] = key
                if phase != "initial":
                    apply_plan(
                        store,
                        plan_connections(
                            store,
                            home,
                            [name],
                            f"http://127.0.0.1:{server.server_port}",
                            key,
                            {name: "ixway-smoke"},
                            {},
                            companion=True,
                        ),
                    )
                seen.clear()
                result = subprocess.run(
                    [binary, *CMDS[name]],
                    cwd=project,
                    env=env,
                    capture_output=True,
                    text=True,
                    errors="replace",
                    stdin=subprocess.DEVNULL,
                    timeout=50,
                    check=False,
                )
                expected = (
                    "/v1/responses"
                    if name == "codex"
                    else "/v1/messages"
                    if name == "claude-code"
                    else "/v1/chat/completions"
                )
                # Harnesses without a verified skill directory get no skill.
                skill = HARNESSES[name].skill is None or any(
                    r["skill_advertised"] for r in seen
                )
                phase_passed = (
                    result.returncode == 0
                    and TOKEN in result.stdout
                    and bool(seen)
                    and skill
                    and all(
                        r["auth_ok"]
                        and r["harness_ok"]
                        and r["model"] == "ixway-smoke"
                        and r["path"].split("?")[0] == expected
                        for r in seen
                    )
                )
                passed &= phase_passed
                print(
                    json.dumps(
                        {
                            "harness": name,
                            "phase": phase,
                            "passed": phase_passed,
                            "exit": result.returncode,
                            "reply_seen": TOKEN in result.stdout,
                            "requests": len(seen),
                            "skill_advertised": skill
                            if HARNESSES[name].skill
                            else "not_installed",
                            "diagnostic": (result.stdout + result.stderr)[-1200:]
                            if not phase_passed
                            else None,
                        }
                    ),
                    flush=True,
                )
            managed = [
                Path(r["path"]) for r in store.load()["harnesses"][name]["files"]
            ]
            disconnect(store, [name])
            restored = all(not p.exists() for p in managed)
            passed &= restored
            print(
                json.dumps(
                    {"harness": name, "phase": "disconnect", "passed": restored}
                ),
                flush=True,
            )
        except (subprocess.TimeoutExpired, OSError, RuntimeError) as error:
            print(
                json.dumps(
                    {
                        "harness": name,
                        "passed": False,
                        "error_type": type(error).__name__,
                    }
                ),
                flush=True,
            )
            passed = False
        finally:
            server.shutdown()
            server.server_close()
        return passed


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--harnesses", nargs="+", choices=list(CMDS), default=list(CMDS)
    )
    args = parser.parse_args()
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        results = list(pool.map(run, args.harnesses))
    raise SystemExit(0 if all(results) else 1)
