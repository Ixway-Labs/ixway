#!/usr/bin/env python3
"""Exercise a fresh Compose project with two pre-pulled digest references."""
import argparse
import base64
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]


def wait_for_readiness(boot, timeout, inspect_app):
    started = time.monotonic()
    last_report = started
    while True:
        try:
            with urlopen("http://127.0.0.1:4000/readyz?surface=application", timeout=5) as response:
                outcome = f"HTTP {response.status}"
        except HTTPError as error:
            outcome = f"HTTP {error.code}"
            error.close()
        except OSError as error:
            outcome = type(getattr(error, "reason", error)).__name__

        now = time.monotonic()
        ready = outcome == "HTTP 200"
        expired = now - started >= timeout
        if ready or expired or now - last_report >= 30:
            app = inspect_app()
            status, restarts = app["State"]["Status"], app["RestartCount"]
            print(f"{boot} after {now - started:.1f}s: {outcome}, container {status}, restarts {restarts}",
                  flush=True)
            if status != "running" or restarts:
                raise SystemExit("Application stopped or restarted before becoming ready")
            if ready:
                return
            if expired:
                raise SystemExit(f"Application readiness timed out during {boot}")
            last_report = now
        time.sleep(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", choices=["docker", "podman"])
    parser.add_argument("image")
    parser.add_argument("postgres")
    parser.add_argument("--readiness-timeout", type=int, default=120,
                        help="Seconds to wait for each application boot (default: 120)")
    args = parser.parse_args()
    if args.readiness_timeout <= 0:
        parser.error("The readiness timeout must be positive")
    for image in (args.image, args.postgres):
        if not re.fullmatch(r"[^\s@]+@sha256:[a-f0-9]{64}", image) or image.startswith("-"):
            parser.error("Pass complete, pre-pulled image digest references")

    engine = args.engine
    with tempfile.TemporaryDirectory(prefix="ixway-compose-") as directory:
        private = Path(directory)
        runtime = private / "runtime.env"
        database_password = secrets.token_hex(24) + "$:/@?#%"
        literal = '{"literal":"$HOME and ${not_expanded}"}'
        runtime.write_text("PHX_SERVER=true\nPHX_HOST=localhost\nIXWAY_PUBLIC_URL=http://localhost:4000\n"
                           "IXWAY_TOKENIZER=off\nIXWAY_INTEL_SERVE=false\n"
                           "POOL_SIZE=10\nDERIVE_CONCURRENCY=2\n"
                           "SECRET_KEY_BASE=" + secrets.token_hex(64) + "\n"
                           "IXWAY_ENCRYPTION_CURRENT_KEY=test\nIXWAY_ENCRYPTION_KEYS=" +
                           json.dumps({"test": base64.b64encode(secrets.token_bytes(32)).decode()}) + "\n"
                           "IXWAY_QUALIFICATION_LITERAL=" + literal + "\n")
        env_file = private / "compose.env"
        env_file.write_text(f"IXWAY_IMAGE_REF={args.image}\nPOSTGRES_IMAGE_REF={args.postgres}\n"
                            f"IXWAY_RUNTIME_ENV_FILE={runtime}\nPOSTGRES_PASSWORD='{database_password}'\n")
        env = os.environ.copy()
        for name in ("POSTGRES_PASSWORD", "IXWAY_IMAGE_REF", "IXWAY_IMAGE", "IXWAY_IMAGE_TAG",
                     "POSTGRES_IMAGE_REF", "IXWAY_RUNTIME_ENV_FILE"):
            env.pop(name, None)
        project = "ixway-qualify-" + secrets.token_hex(8)
        compose = [engine, "compose", "--env-file", str(env_file), "--project-name", project,
                   "-f", str(ROOT / "deploy/compose.yaml")]

        def run(*command, phase):
            result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=300)
            if result.returncode:
                raise SystemExit(f"Failed during {phase} (exit {result.returncode})")
            return result.stdout.strip()

        model = json.loads(run(*compose, "config", "--format", "json", phase="validate topology"))["services"]
        assert set(model) == {"postgres", "migrate", "ixway"}
        assert model["postgres"]["image"] == args.postgres
        for service in ("migrate", "ixway"):
            assert model[service]["image"] == args.image
        assert model["ixway"]["ports"][0]["host_ip"] == "127.0.0.1"
        assert model["ixway"]["depends_on"]["migrate"]["condition"] == "service_completed_successfully"
        assert model["migrate"]["depends_on"]["postgres"]["condition"] == "service_healthy"
        print("PASS selected images and loopback service topology", flush=True)

        try:
            for restart in (False, True):
                run(*compose, "up", "-d", "--no-build", "--pull", "never", phase="start pre-pulled services")
                ids = {s: run(*compose, "ps", "-a", "-q", s, phase="locate service") for s in model}

                def inspect_service(service):
                    return json.loads(run(engine, "inspect", ids[service], phase="inspect service"))[0]

                migration = inspect_service("migrate")["State"]
                assert migration["ExitCode"] == 0 and not migration["Running"]
                assert migration["FinishedAt"] <= inspect_service("ixway")["State"]["StartedAt"]
                boot = "restart" if restart else "initial install"
                print(f"PASS {boot}: migration completed before application start", flush=True)
                wait_for_readiness(boot, args.readiness_timeout, lambda: inspect_service("ixway"))
                binding = run(engine, "port", ids["ixway"], "4000/tcp", phase="verify port binding")
                assert binding == "127.0.0.1:4000"
                run(engine, "exec", ids["ixway"], "/opt/ixway/bin/ixway", "rpc",
                    '''true = System.fetch_env!("IXWAY_QUALIFICATION_LITERAL") == ~S({"literal":"$HOME and ${not_expanded}"})''',
                    phase="verify raw runtime environment")
                psql = [engine, "exec", ids["postgres"], "psql", "-XAt", "-v", "ON_ERROR_STOP=1",
                        "-U", "ixway", "-d", "ixway", "-c"]
                if restart:
                    assert run(*psql, "SELECT value FROM compose_witness", phase="read retained data") == "stored"
                else:
                    run(*psql, "CREATE TABLE compose_witness(value text); INSERT INTO compose_witness VALUES ('stored')",
                        phase="write persistence witness")
                    run(*compose, "down", phase="stop while retaining volumes")
            print("PASS migrations, readiness, literal secrets, restart and persisted database", flush=True)
        finally:
            run(*compose, "down", "-v", phase="remove disposable project")


if __name__ == "__main__":
    main()
