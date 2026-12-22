"""Optional installed-harness transport check: isolated homes, fake key, refusing stub.

Requires the four CLI executables on PATH and local socket access. No successful
inference is served. Output contains only request shape and credential matches.
"""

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
from ixway_connect.service import apply_plan, plan_connections
from ixway_connect.storage import Store

KEY = "ixk_stub_only_never_valid"
PROMPT = (
    "This is a local transport configuration smoke test. Reply OK. Do not call tools."
)
COMMANDS = {
    "codex": [
        "exec",
        "--strict-config",
        "--skip-git-repo-check",
        "--ephemeral",
        "--json",
        PROMPT,
    ],
    "claude-code": [
        "--print",
        "--no-session-persistence",
        "--tools",
        "",
        "--max-turns",
        "1",
        PROMPT,
    ],
    "opencode": ["run", "--pure", "--format", "json", PROMPT],
    "pi": ["--print", "--no-session", PROMPT],
}
EXECUTABLES = {
    "codex": "codex",
    "claude-code": "claude",
    "opencode": "opencode",
    "pi": "pi",
}


def run(name):
    executable = shutil.which(EXECUTABLES[name])
    if not executable:
        print(json.dumps({"harness": name, "result": "executable_missing"}), flush=True)
        return False
    seen = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            body = (
                {
                    "product": "ixway",
                    "models_url": "/v1/models",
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
                        }
                    ],
                }
            )
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(body).encode())

        def do_POST(self):
            body = json.loads(
                self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}"
            )
            seen.append(
                {
                    "path": self.path,
                    "model": body.get("model"),
                    "ixway_key": self.headers.get("x-ixway-key") == KEY,
                    "bearer": self.headers.get("Authorization") == "Bearer " + KEY,
                    "body_fields": sorted(body),
                }
            )
            self.send_response(401)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(
                b'{"type":"error","error":{"type":"authentication_error","message":"Intentional local smoke refusal"}}'
            )

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    with tempfile.TemporaryDirectory(prefix="ixway-harness-smoke-") as directory:
        home = Path(directory)
        project = home / "project"
        project.mkdir()
        store = Store(home / ".config/ixway")
        plan = plan_connections(
            store,
            home,
            [name],
            f"http://127.0.0.1:{server.server_port}",
            KEY,
            {name: "ixway-smoke"},
            {},
            companion=False,
        )
        apply_plan(store, plan)
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(home),
            "CODEX_HOME": str(home / ".codex"),
            "CLAUDE_CONFIG_DIR": str(home / ".claude"),
            "XDG_CONFIG_HOME": str(home / ".config"),
            "XDG_DATA_HOME": str(home / ".local/share"),
            "XDG_CACHE_HOME": str(home / ".cache"),
            "PI_CODING_AGENT_DIR": str(home / ".pi/agent"),
            "TERM": "dumb",
            "NO_COLOR": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_AUTOUPDATER": "1",
            "OPENCODE_DISABLE_MODELS_FETCH": "true",
            "OPENCODE_DISABLE_AUTOUPDATE": "true",
        }
        try:
            result = subprocess.run(
                [executable, *COMMANDS[name]],
                cwd=project,
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=40,
                check=False,
            )
            print(
                json.dumps(
                    {"harness": name, "exit": result.returncode, "requests": seen}
                ),
                flush=True,
            )
        except subprocess.TimeoutExpired:
            print(
                json.dumps({"harness": name, "exit": "timeout", "requests": seen}),
                flush=True,
            )
        finally:
            server.shutdown()
            server.server_close()
    expected = (
        "/v1/responses"
        if name == "codex"
        else "/v1/messages"
        if name == "claude-code"
        else "/v1/chat/completions"
    )
    return bool(seen) and all(
        r["path"].split("?")[0] == expected
        and r["model"] == "ixway-smoke"
        and r["ixway_key" if name in ("codex", "claude-code") else "bearer"]
        for r in seen
    )


if __name__ == "__main__":
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(run, COMMANDS))
    raise SystemExit(0 if all(results) else 1)
