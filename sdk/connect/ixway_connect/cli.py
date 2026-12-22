"""One selector and setup workflow for all supported harnesses."""

import argparse
import getpass
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

from . import ConnectError, __version__
from .adapters import ALIASES, HARNESSES
from .discovery import choose_model, compatible, discover, origin, validate_key
from .service import apply_plan, disconnect, plan_connections, status
from .storage import Store, read


def output(value):
    print(json.dumps(value, indent=2, ensure_ascii=True))


def selections(value, *, interactive=False):
    names = list(HARNESSES)
    if value is None and interactive:
        for i, name in enumerate(names, 1):
            print(
                f"{i}. {name}"
                + (
                    " (found on PATH)"
                    if HARNESSES[name].executable
                    and shutil.which(HARNESSES[name].executable)
                    else ""
                )
                + (" (assisted)" if HARNESSES[name].manual else "")
            )
        value = input("Harnesses (comma-separated names/numbers, or all): ").strip()
    if not value:
        raise ConnectError(
            "Select harnesses with --harnesses codex,claude-code (or all)."
        )
    if value == "all":
        return names
    result = []
    for part in value.split(","):
        part = part.strip().lower()
        if part.isdigit() and 1 <= int(part) <= len(names):
            part = names[int(part) - 1]
        part = ALIASES.get(part, part)
        if part not in HARNESSES:
            raise ConnectError("Unknown harness. Choose: " + ", ".join(names))
        if part not in result:
            result.append(part)
    return result


def assignments(values, selected, label):
    result = {}
    for value in values:
        name, separator, item = value.partition("=")
        if (
            not separator
            or name not in selected
            or not item
            or len(item) > 512
            or any(ord(c) < 32 for c in item)
        ):
            raise ConnectError(f"Use --{label} HARNESS=VALUE for a selected harness.")
        if name in result:
            raise ConnectError(f"Repeated --{label} for {name}.")
        result[name] = item
    return result


def opencode_major(explicit):
    if explicit:
        return explicit
    try:
        result = subprocess.run(
            ["opencode", "--version"],
            capture_output=True,
            text=True,
            timeout=5,
            check=True,
        )
        match = re.search(
            r"(?m)^(?:opencode\s+)?([12])\.\d+\.\d+", result.stdout.strip()
        )
        if match:
            return int(match[1])
    except (OSError, subprocess.SubprocessError):
        pass
    raise ConnectError(
        "Cannot determine OpenCode's configuration generation. Pass --opencode-major 1 or 2 for the version you will run."
    )


def connect(args, store, home, environ):
    interactive = sys.stdin.isatty()
    selected = selections(args.harnesses, interactive=interactive)
    endpoint = args.endpoint
    if not endpoint and interactive:
        endpoint = input("Ixway instance URL: ").strip()
    if not endpoint:
        raise ConnectError("Provide --endpoint or run interactive setup.")
    endpoint = origin(endpoint)
    key = environ.get("IXWAY_API_KEY")
    if args.key_file:
        raw = read(Path(args.key_file).expanduser())
        key = raw.decode().strip() if raw else ""
    if not key and interactive:
        print(f"Use an existing inference key, or create one at {endpoint}/connect.")
        key = getpass.getpass("Ixway inference key (hidden): ").strip()
    key = validate_key(key)
    models = assignments(args.model, selected, "model")
    logins = assignments(args.login, selected, "login")
    if any(login not in ("gateway", "client") for login in logins.values()):
        raise ConnectError("Login must be gateway or client.")
    if interactive:
        for name in selected:
            if name in ("codex", "claude-code") and name not in logins:
                login = (
                    input(
                        f"{name}: provider login at gateway or client [gateway]: "
                    ).strip()
                    or "gateway"
                )
                if login not in ("gateway", "client"):
                    raise ConnectError("Login must be gateway or client.")
                logins[name] = login
    catalogue = None if args.skip_check else discover(endpoint, key)
    for name in selected:
        dialect = HARNESSES[name].dialect
        if logins.get(name) == "client":
            if name not in ("codex", "claude-code"):
                raise ConnectError(
                    "Client login is currently supported for Codex and Claude Code only."
                )
            if catalogue:
                compatible(catalogue, dialect)
            continue  # Key-only catalogue cannot qualify a client-owned login.
        if catalogue:
            try:
                models[name] = choose_model(catalogue, dialect, models.get(name))
            except ConnectError:
                if not interactive or name in models:
                    raise
                print(f"Choose a model for {name} ({dialect}):")
                output([m["id"] for m in compatible(catalogue, dialect)])
                models[name] = choose_model(
                    catalogue, dialect, input("Model ID: ").strip()
                )
        elif not models.get(name):
            raise ConnectError(
                "--skip-check requires an explicit --model for each gateway-login harness."
            )
    major = opencode_major(args.opencode_major) if "opencode" in selected else 1
    plan = plan_connections(
        store,
        home,
        selected,
        endpoint,
        key,
        models,
        logins,
        environ=environ,
        opencode_major=major,
        companion=not args.no_companion,
        verified=catalogue is not None,
    )
    output(
        {
            "preview": plan["summary"],
            "credential_storage": "Private local files and rollback journal; no credential values printed.",
            "verification": "discovery_only" if catalogue else "skipped",
            "inference_tested": False,
        }
    )
    if args.dry_run:
        return 0
    if not args.yes:
        if not interactive:
            raise ConnectError(
                "Preview only. Add --yes to apply, or --dry-run to return a successful preview."
            )
        if input("Apply these changes? [y/N] ").strip().lower() not in ("y", "yes"):
            print("No files changed.")
            return 0
    apply_plan(store, plan)
    output(
        {
            "result": "configuration_saved",
            "harnesses": selected,
            "manual_action_required": [
                name for name in selected if HARNESSES[name].manual
            ],
            "next": "Restart/reload the selected harnesses. Use ixway status or ixway doctor. No inference was sent.",
        }
    )
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Configure multiple coding harnesses for Ixway in one reversible workflow."
    )
    parser.add_argument("--version", action="version", version=__version__)
    parser.add_argument(
        "--home",
        type=Path,
        help="Use an isolated home (ignores ambient config overrides; useful for testing).",
    )
    commands = parser.add_subparsers(dest="command", required=True)
    setup = commands.add_parser(
        "connect", help="Choose harnesses, verify, preview and configure."
    )
    setup.add_argument("--harnesses")
    setup.add_argument("--endpoint")
    setup.add_argument(
        "--key-file",
        help="Read an inference key from a private file; otherwise IXWAY_API_KEY or a hidden prompt.",
    )
    setup.add_argument("--model", action="append", default=[], metavar="HARNESS=MODEL")
    setup.add_argument(
        "--login", action="append", default=[], metavar="HARNESS=gateway|client"
    )
    setup.add_argument("--opencode-major", type=int, choices=(1, 2))
    setup.add_argument(
        "--no-companion",
        action="store_true",
        help="Only configure inference; omit the companion skill.",
    )
    setup.add_argument(
        "--skip-check",
        action="store_true",
        help="Explicitly configure without discovery; marked unverified.",
    )
    setup.add_argument("--dry-run", action="store_true")
    setup.add_argument("--yes", action="store_true")
    commands.add_parser(
        "status", help="Show local configuration state without network or secrets."
    )
    doctor = commands.add_parser(
        "doctor",
        help="Check discovery and configuration integrity; never send inference.",
    )
    doctor.add_argument("--harnesses")
    remove = commands.add_parser(
        "disconnect", help="Restore unchanged files; does not revoke keys."
    )
    remove.add_argument("--harnesses")
    remove.add_argument("--yes", action="store_true")
    commands.add_parser("recover", help="Roll back an interrupted file transaction.")
    args = parser.parse_args(argv)
    home = (args.home or Path.home()).expanduser().resolve()
    environ = {} if args.home else dict(os.environ)
    # The key environment is explicit input even with an isolated home.
    if "IXWAY_API_KEY" in os.environ:
        environ["IXWAY_API_KEY"] = os.environ["IXWAY_API_KEY"]
    store = Store(home / ".config/ixway")
    try:
        if args.command == "connect":
            return connect(args, store, home, environ)
        if args.command == "status":
            output(status(store))
        elif args.command == "doctor":
            state = store.load()
            store.require_clean(state)
            selected = (
                selections(args.harnesses)
                if args.harnesses
                else list(state["harnesses"])
            )
            if not selected:
                raise ConnectError("No connections configured; run ixway connect.")
            local = status(store)
            results, cache = {}, {}
            for name in selected:
                entry = state["harnesses"].get(name)
                if not entry:
                    raise ConnectError(f"{name} is not configured.")
                if not local["harnesses"][name]["configuration_intact"]:
                    raise ConnectError(f"{name} configuration has changed since setup.")
                cache_key = (entry["endpoint"], entry["key"])
                if cache_key not in cache:
                    cache[cache_key] = discover(*cache_key)
                catalogue = cache[cache_key]
                compatible(catalogue, entry["dialect"])
                if entry["login"] == "gateway":
                    choose_model(catalogue, entry["dialect"], entry["model"])
                results[name] = {
                    "discovery": "ok",
                    "inference_tested": False,
                    "state": entry["state"],
                    "login_qualified": False,
                    "next_step": entry["next_step"],
                }
            output(results)
        elif args.command == "disconnect":
            selected = (
                list(store.load()["harnesses"])
                if args.harnesses == "all"
                else selections(args.harnesses, interactive=sys.stdin.isatty())
            )
            if not selected:
                raise ConnectError("No connections configured.")
            output({"restore": selected, "keys_revoked": False})
            if not args.yes:
                if not sys.stdin.isatty():
                    raise ConnectError(
                        "Add --yes to restore these harness configurations."
                    )
                if input("Restore unchanged files? [y/N] ").strip().lower() not in (
                    "y",
                    "yes",
                ):
                    return 0
            disconnect(store, selected)
            output({"restored": selected})
        elif args.command == "recover":
            with store.lock():
                output({"recovered": store.recover()})
        return 0
    except ConnectError as error:
        output({"error": str(error)})
        return 1
    except (OSError, UnicodeError):
        output(
            {
                "error": "Local file operation failed. Check permissions and encoding; run ixway status and ixway recover if interrupted."
            }
        )
        return 1
    except (KeyboardInterrupt, EOFError):
        print("Setup cancelled.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
