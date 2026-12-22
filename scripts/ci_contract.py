"""Select source gates and bind merge eligibility to the tested Git tree."""
import argparse
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile

SDK = {"elixir": "elixir_sdk", "python": "python_sdk", "connect": "connect", "typescript": "typescript"}
# Paths relative to lib/ or test/. Module stems also match their test variants.
SDK_INTERFACE_PREFIXES = (
    # Discovery, routes, authentication and machine-readable errors.
    "ixway/client_contract", "ixway_web/api_contract", "ixway_web/endpoint",
    "ixway_web/router", "ixway_web/plugs/", "ixway_web/machine_api",
    "ixway_web/error_envelope", "ixway_web/controllers/error_json",
    "ixway_web/controllers/developer_contract_controller", "ixway/security/bearer",
    # Model selection, request headers and the wire dialects.
    "ixway/gateway/model_catalog", "ixway/gateway/model_alias", "ixway/gateway/intent",
    "ixway/gateway/capture_context", "ixway/gateway/forwarding",
    "ixway/gateway/trace_context", "ixway/gateway/work_context",
    "ixway/dialect", "ixway/egress/", "ixway/egress.ex",
    # Economics, batches, telemetry and harness setup.
    "ixway/economics/", "ixway_web/economics_", "ixway_web/controllers/economics_controller",
    "ixway/system_one/", "ixway/batches", "ixway_web/controllers/batch_controller",
    "ixway/execution/otlp", "ixway/execution/annotations",
    "ixway_web/controllers/execution_annotation_controller",
    "ixway/harness", "ixway/observe/harness", "ixway/mcp", "ixway_web/mcp/",
)
CORE = {"compile", "audit", "sobelow", "credo", "architecture", "docs", "ordinary"}
SPECIAL = {"distributed", "upgrade", "timing", "types", "browser", "stress"}
DRAFT_CHECKS = {"tools", "javascript", "python_sdk", "connect", "typescript"}
ALL = CORE | SPECIAL | set(SDK.values()) | {"javascript", "tools"}

# These workflows run independently of the source gate. New workflows and
# changes to the gate or its composite actions keep full source coverage.
TOOLING_WORKFLOWS = {
    "actions-storage-maintenance.yml", "arc-smoke.yml", "benchmark-ci.yml", "cache-seed.yml",
    "nightly.yml", "notify-cloud.yml", "pr-title.yml", "prepare-release.yml", "promote.yml",
    "qualification-evidence.yml", "release-scan.yml", "wolfi-platform.yml", "wolfi-refresh.yml",
}
REPOSITORY_METADATA = {
    ".github/dependabot.yml", ".github/dependabot.yaml", ".github/PULL_REQUEST_TEMPLATE.md",
    "CLAUDE.md", "CONTRIBUTING.md",
}


def selection(paths):
    selected = set()
    for path in paths:
        if path.startswith("docs/research/") and path.endswith(".md"):
            continue
        if path in REPOSITORY_METADATA:
            continue
        directory, _, name = path.rpartition("/")
        parts = path.split("/")
        if path == ".github/actionlint.yaml" or (directory == ".github/workflows" and name in TOOLING_WORKFLOWS):
            selected.add("tools")
        elif path.startswith("bench/local/") or path in {"scripts/bench", "scripts/test_workload_local_bench.py"}:
            selected.add("tools")
        elif path == "CHANGELOG.md":
            # ExDoc needs the compiled gateway. Release preparation tests read the changelog.
            selected.update({"compile", "docs", "tools"})
        elif path in {"AGENTS.md", "README.md"} or (directory in {"docs", "docs/adr"} and name.endswith(".md")):
            selected.update({"compile", "docs"})
        elif len(parts) > 2 and parts[0] == "sdk" and parts[1] in SDK:
            selected.add(SDK[parts[1]])
        elif path.startswith("assets/js/"):
            selected.update({"javascript", "browser", "compile"})
        elif path.startswith("priv/repo/migrations/"):
            selected.update(CORE | {"upgrade", "distributed"})
        elif path.startswith(("lib/", "test/")):
            selected.update(CORE | {"types", "distributed"})
            if path == "lib/ixway/application.ex" or path.startswith((
                "test/plumbline/api/ixway/shared_runtime/", "test/plumbline/behavior/shared_runtime_",
                "lib/ixway/shared_runtime/", "lib/ixway_web/shared_", "test/ixway/shared_runtime/", "test/support/shared_",
            )):
                selected.add("upgrade")
            if path.startswith(("lib/ixway_web/", "test/ixway_web/")):
                selected.update({"browser", "javascript"})
            if any(word in path for word in ("gateway", "proxy", "stream", "routing", "bench", "budget", "pipeline", "relay")):
                selected.update({"timing", "stress"})
            if path.split("/", 1)[1].startswith(SDK_INTERFACE_PREFIXES):
                selected.update(SDK.values())
        else:
            selected.update(ALL)
    return selected


def git(*args):
    return subprocess.check_output(["git", *args]).decode().strip()


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", path]))


def parents(commit):
    return [parent["sha"] for parent in commit["parents"]]


def matches(record, run, pr, tested, landed, before, workflow_blob, required):
    expected = [before, pr["head"]["sha"]]
    return (
        pr["merged"] and pr["base"]["ref"] == "main"
        and pr["merge_commit_sha"] == landed["sha"]
        and run["event"] == "pull_request" and run["conclusion"] == "success"
        and run["path"] == ".github/workflows/ci.yml"
        and run["head_sha"] == pr["head"]["sha"]
        and run["head_repository"]["full_name"] == pr["head"]["repo"]["full_name"]
        and record == {
            "schema": 1, "workflow_blob": workflow_blob, "required": sorted(required),
            "pr": pr["number"], "base": before, "head": run["head_sha"],
            "tested": tested["sha"], "tree": landed["tree"]["sha"],
            "run": run["id"], "attempt": run["run_attempt"],
        }
        and parents(tested) == expected and parents(landed) == expected
        and tested["tree"]["sha"] == landed["tree"]["sha"]
    )


def equivalent(sha, before, repository):
    root = f"repos/{repository}"
    landed = api(f"{root}/git/commits/{sha}")
    if len(parents(landed)) != 2 or parents(landed)[0] != before:
        return False
    for summary in api(f"{root}/commits/{sha}/pulls"):
        pr = api(f"{root}/pulls/{summary['number']}")
        if pr["merge_commit_sha"] != sha or not pr["merged"]:
            continue
        head = pr["head"]["sha"]
        runs = api(f"{root}/actions/workflows/ci.yml/runs?event=pull_request&head_sha={head}&per_page=1")
        for run in runs["workflow_runs"]:
            if run["conclusion"] != "success":
                continue
            name = f"merge-contract-{run['id']}-{run['run_attempt']}"
            with tempfile.TemporaryDirectory() as directory:
                subprocess.run(["gh", "run", "download", str(run["id"]), "-R", repository,
                                "--name", name, "--dir", directory], check=True)
                record = json.loads((Path(directory) / "receipt.json").read_text())
            if not re.fullmatch(r"[0-9a-f]{40}", str(record.get("tested", ""))):
                return False
            tested = api(f"{root}/git/commits/{record['tested']}")
            if matches(record, run, pr, tested, landed, before,
                       git("rev-parse", f"{sha}:.github/workflows/ci.yml"), changed(before, sha)):
                print(f"Verified PR #{pr['number']}, run {run['id']}, tree {record['tree']}")
                return True
    return False


def changed(base, tip):
    paths = subprocess.check_output(["git", "diff", "--name-only", "--no-renames", "-z", base, tip])
    return selection(os.fsdecode(path) for path in paths.split(b"\0") if path)


def check_signoffs(base, head):
    # Git parses the trailer block. A sign-off quoted in the message body does
    # not count. The range excludes commits already on main and the synthetic merge.
    records = subprocess.check_output([
        "git", "log", "-z", "--format=%h%n%an <%ae>%n%cn <%ce>%n%(trailers:key=Signed-off-by,valueonly)",
        f"{base}..{head}",
    ])
    missing = []
    for record in records.decode(errors="replace").split("\0"):
        if not record:
            continue
        sha, author, committer, *signers = record.splitlines()
        identities = {author.casefold(), committer.casefold()}
        # Dependabot signs its own commits with its public support address.
        if author == "dependabot[bot] <49699333+dependabot[bot]@users.noreply.github.com>":
            identities.add("dependabot[bot] <support@github.com>")
        if not any(s.casefold() in identities and re.fullmatch(r"[^<>]+ <[^<>\s@]+@[^<>\s@]+>", s)
                   for s in signers):
            missing.append(sha)
    if missing:
        raise ValueError("Missing author or committer DCO sign-off on " + ", ".join(missing)
                         + ". See CONTRIBUTING.md for git commit -s and how to fix an existing commit.")


def plan(event, force):
    if force:
        return ALL
    if os.environ["GITHUB_EVENT_NAME"] == "push":
        try:
            if equivalent(os.environ["GITHUB_SHA"], event["before"], os.environ["GITHUB_REPOSITORY"]):
                return set()
        except (KeyError, TypeError, OSError, ValueError, subprocess.CalledProcessError) as error:
            print(f"PR evidence unavailable ({type(error).__name__}). Validating landed source.")
        return ALL
    pr = event["pull_request"]
    base = pr["base"]["sha"]
    check_signoffs(base, pr["head"]["sha"])
    required = changed(base, "HEAD")
    return required & DRAFT_CHECKS if pr["draft"] else required


def verify(required, needs):
    if not required <= ALL:
        raise ValueError("unknown required source check")
    if needs.get("plan", {}).get("result") != "success" or set(needs) != ALL | {"plan"}:
        raise ValueError("incomplete job inventory")
    for job in ALL:
        expected = "success" if job in required else "skipped"
        if needs[job]["result"] != expected:
            raise ValueError(f"{job}: expected {expected}, received {needs[job]['result']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["plan", "gate"])
    parser.add_argument("--full", action="store_true")
    args = parser.parse_args()
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    if args.mode == "plan":
        required = sorted(plan(event, args.full))
        print("Selected source checks:", ", ".join(required) or "(none)")
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print(f"required={json.dumps(required)}", file=output)
        return
    required = json.loads(os.environ["REQUIRED"])
    verify(set(required), json.loads(os.environ["NEEDS"]))
    if os.environ["GITHUB_EVENT_NAME"] == "pull_request" and not event["pull_request"]["draft"]:
        pr = event["pull_request"]
        receipt = {"schema": 1, "workflow_blob": git("rev-parse", "HEAD:.github/workflows/ci.yml"),
                   "required": required, "pr": pr["number"], "base": pr["base"]["sha"], "head": pr["head"]["sha"],
                   "tested": git("rev-parse", "HEAD"), "tree": git("rev-parse", "HEAD^{tree}"),
                   "run": int(os.environ["GITHUB_RUN_ID"]), "attempt": int(os.environ["GITHUB_RUN_ATTEMPT"])}
        Path(os.environ["RUNNER_TEMP"], "receipt.json").write_text(json.dumps(receipt))


if __name__ == "__main__":
    main()
