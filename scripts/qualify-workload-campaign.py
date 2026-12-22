#!/usr/bin/env python3
"""Serial resource/load/fixed-replica experiments using qualify-workload.py.

Every cell delegates measurements, authority and owned cleanup to the existing
lane. A completed campaign is exploratory, never minimum-size or autoscaling
qualification. All predeclared failures remain evidence; nothing retries to green.
"""
import argparse
import copy
import hashlib
import itertools
import json
from pathlib import Path
import re
import subprocess
import sys
from datetime import datetime, timezone

from workload_contract import closed, digest, integer, require, validate_profiles

ROOT = Path(__file__).resolve().parent.parent
INPUTS = {"harness_sha256": "scripts/qualify-workload.py",
          "contract_sha256": "scripts/workload_contract.py",
          "fixture_sha256": "scripts/workload-fixture.exs",
          "recovery_sha256": "scripts/workload_recovery.py",
          "schema_sha256": "bench/workload-profile.schema.json"}
PARENT_INPUTS = ["scripts/qualify-workload-campaign.py", "bench/workload-campaign.schema.json", "bench/pgbouncer.Dockerfile"]
SCOPE = "exploratory fixed-replica campaign; minimum production size, active autoscaling, sustained capacity and maintenance remain unqualified"


def now():
    return datetime.now(timezone.utc).isoformat()


def file_hash(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def identifier(value):
    require(isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,64}", value), "Invalid campaign identity")


def distinct(values, maximum):
    require(isinstance(values, list) and 1 <= len(values) <= maximum, "Invalid campaign dimension")
    require(len(values) == len({json.dumps(v, sort_keys=True) for v in values}), "Duplicate campaign dimension")


def expand(spec, profiles):
    closed(spec, "schema_version profiles resources nodes workloads captures sessions loads repeats connection_modes")
    integer(spec["schema_version"], 1, 1)
    require(isinstance(spec["profiles"], str) and 1 <= len(spec["profiles"]) <= 4096, "Invalid profile path")
    validate_profiles(profiles)
    for key, maximum in (("resources", 8), ("nodes", 4), ("workloads", 20), ("captures", 2),
                         ("sessions", 16), ("loads", 8), ("connection_modes", 2)):
        distinct(spec[key], maximum)
    integer(spec["repeats"], 1, 10)
    for n in spec["nodes"]:
        integer(n, 1, 8)
        require(n in (1, 2, 4, 8), "Unsupported fixed node count")
    require(max(spec["nodes"]) <= profiles["fleet_limit"], "Declare a fixed provider allowance for the largest fleet")
    require(all(type(v) is bool for v in spec["captures"]), "Capture selection must be boolean")
    for v in spec["sessions"]:
        integer(v, 1, 10000)
    require(all(v in ("direct", "transaction_pooling") for v in spec["connection_modes"]), "Invalid connection mode")
    catalog = {p["id"]: p for p in profiles["workloads"]}
    require(all(isinstance(v, str) and v in catalog for v in spec["workloads"]), "Unknown workload")
    resource_keys = set(profiles["resource"]) - {"credential_policy"}
    for resource in spec["resources"]:
        require(isinstance(resource, dict) and "id" in resource and set(resource) <= resource_keys,
                "Invalid resource override; credential policy belongs to the fixed base profile")
        identifier(resource["id"])
    for load in spec["loads"]:
        require(isinstance(load, dict) and "id" in load and
                set(load) <= {"id", "requests", "rps", "concurrency", "arrival", "burst_size",
                              "request_bytes", "response_bytes", "stream", "chunks", "delay_ms",
                              "latency_limit_ms", "batch_items"}, "Invalid load override")
        identifier(load["id"])
    require(len({r["id"] for r in spec["resources"]}) == len(spec["resources"]) and
            len({v["id"] for v in spec["loads"]}) == len(spec["loads"]), "Duplicate resource/load identity")
    size = spec["repeats"]
    for key in ("resources", "nodes", "workloads", "captures", "sessions", "loads", "connection_modes"):
        size *= len(spec[key])
    require(size <= 512, "Campaign exceeds 512 predeclared cells")
    cases = []
    for repeat in range(1, spec["repeats"] + 1):
        for resource, nodes, wid, capture, sessions, load, mode in itertools.product(
                *(spec[k] for k in ("resources", "nodes", "workloads", "captures", "sessions", "loads", "connection_modes"))):
            value = copy.deepcopy(profiles)
            value["resource"].update(copy.deepcopy(resource))
            work = dict(catalog[wid], **{k: v for k, v in load.items() if k != "id"})
            work["session_count"] = sessions
            value["workloads"] = [work]
            validate_profiles(value)
            # The in-VM sampler deliberately fails after two minutes. Reject
            # plans whose declared schedule already cannot fit, with margin.
            planned = work["requests"] / work["rps"] + work["latency_limit_ms"] / 1000 + value["limits"]["settlement_ms"] / 1000
            if work.get("hold_derivation"):
                planned += value["limits"]["derivation_recovery_ms"] / 1000
            require(planned <= 100, "Arm exceeds the finite sampler window; use the long-soak lane")
            cases.append({"id": f"case-{len(cases):04d}", "repeat": repeat, "resource": resource["id"],
                          "nodes": nodes, "workload": wid, "capture": capture, "sessions": sessions,
                          "load": load["id"], "connection_mode": mode, "profiles": value,
                          "profiles_sha256": digest(value), "scheduled_seconds": work["requests"] / work["rps"]})
    return cases


def command(args, case, directory):
    argv = [sys.executable, "-B", str(ROOT / INPUTS["harness_sha256"]), args.image,
            "--source-revision", args.source_revision, "--profiles", str(directory / "profile.json"),
            "--output", str(directory / "report.json"), "--smoke", "--smoke-nodes", str(case["nodes"]),
            "--smoke-workload", case["workload"]]
    if case["capture"]:
        argv.append("--smoke-capture")
    if args.sql_profile:
        argv.append("--sql-profile")
    if case["connection_mode"] == "transaction_pooling":
        argv += ["--pgbouncer-image", args.pgbouncer_image, "--pgbouncer-server-pool", str(args.pgbouncer_server_pool)]
        if getattr(args, "pgbouncer_query_pool", False):
            argv += ["--pgbouncer-query-pool", "--pgbouncer-query-server-pool", str(args.pgbouncer_query_server_pool)]
    return argv


def admit_report(path, case, args, hashes, expected_binding):
    try:
        report = json.loads(path.read_text())
    except (OSError, ValueError):
        return {"outcome": "invalid", "reason": "missing or unreadable child report", "cleanup_confirmed": False}, expected_binding
    if not isinstance(report, dict):
        return {"outcome": "invalid", "reason": "invalid child report", "cleanup_confirmed": False}, expected_binding
    cleanup = report.get("cleanup") == {"remaining_containers": 0, "remaining_networks": 0}
    result = {"report_sha256": file_hash(path), "report_status": report.get("status"), "cleanup_confirmed": cleanup}
    binding = report.get("binding", {})
    observed = {"gateway": binding, "database": report.get("database_host"),
                "daemon": report.get("host", {}).get("daemon_id_sha256")}
    pooler = report.get("pgbouncer")
    if pooler is not None:
        observed["pooler"] = pooler
    stable = all(report.get(k) == v for k, v in hashes.items())
    stable = stable and report.get("profiles_sha256") == case["profiles_sha256"]
    stable = stable and isinstance(binding, dict) and binding.get("source_revision") == args.source_revision
    stable = stable and observed["database"] is not None and observed["daemon"] is not None
    stable = stable and report.get("connection_mode") == case["connection_mode"]
    stable = stable and report.get("sql_profile") is args.sql_profile
    stable = stable and ((pooler is not None) == (case["connection_mode"] == "transaction_pooling"))
    stable = stable and (expected_binding is None or all(
        k not in expected_binding or expected_binding[k] == v for k, v in observed.items()))
    if not stable:
        return dict(result, outcome="invalid", reason="source, artifact or profile binding changed"), expected_binding
    bound = dict(expected_binding or {}, **observed)
    if report.get("status") == "failed":
        return dict(result, outcome="failed"), bound
    arms = report.get("arms", [])
    selected = len(arms) == 1 and all(arms[0].get(k) == case[k] for k in ("nodes", "workload", "capture"))
    if report.get("status") != "partial" or not selected or not cleanup:
        return dict(result, outcome="invalid", reason="incomplete partial-arm evidence"), expected_binding
    arm = arms[0]
    return dict(result, outcome="passed" if arm.get("status") == "passed" else "failed",
                failures=arm.get("failures"), http_success=arm.get("http", {}).get("success"),
                observation_settlement_ms=arm.get("observation_settlement_ms"),
                derivation_recovery_ms=(arm.get("derivation_recovery") or {}).get("elapsed_ms"),
                findings_p99_ms=(arm.get("findings_freshness") or {}).get("p99_ms"),
                drain_ms=arm.get("settlement_ms")), bound


def save(output, report):
    (output / "campaign.json").write_text(json.dumps(report, indent=2) + "\n")
    lines = ["# Fixed-replica experiment campaign", "", SCOPE + ".", "",
             f"Status: **{report['status']}**; attempted {len(report['results'])}/{report['planned_cases']} cells.",
             "", "| Cell | Resource | Nodes | Workload/load | Capture | Sessions | Repeat | Mode | Result |",
             "|---|---|---:|---|---|---:|---:|---|---|"]
    for row in report["results"]:
        lines.append(f"| {row['id']} | {row['resource']} | {row['nodes']} | {row['workload']}/{row['load']} | "
                     f"{row['capture']} | {row['sessions']} | {row['repeat']} | {row['connection_mode']} | {row['outcome']} |")
    lines += ["", "Every child report/log/profile is retained. A failed cell is not retried. Unknown cleanup or changed bindings stop subsequent cells.",
              "A completed campaign does not select a production minimum or qualify live autoscaling.", ""]
    (output / "campaign.md").write_text("\n".join(lines))


def run(args):
    spec = json.loads(args.campaign.read_text())
    require(isinstance(spec, dict) and isinstance(spec.get("profiles"), str), "Invalid campaign profile path")
    profile_path = args.campaign.resolve().parent / spec["profiles"]
    profiles = json.loads(profile_path.read_text())
    cases = expand(spec, profiles)
    require(re.fullmatch(r"[0-9a-f]{40}", args.source_revision) is not None, "Expected an exact source revision")
    integer(args.pgbouncer_server_pool, 1, 64)
    integer(getattr(args, "pgbouncer_query_server_pool", 2), 1, 64)
    require(not getattr(args, "pgbouncer_query_pool", False) or args.pgbouncer_image,
            "Supply the native pooler image for separate query pooling")
    require(args.pgbouncer_image or "transaction_pooling" not in spec["connection_modes"], "Supply the native pooler image")
    if args.plan:
        print(json.dumps({"scope": SCOPE, "planned_cases": len(cases),
                          "scheduled_load_seconds": sum(c["scheduled_seconds"] for c in cases),
                          "cases": [{k: v for k, v in c.items() if k != "profiles"} for c in cases]}, indent=2))
        return 0
    output = args.output.resolve()
    require(not output.exists() or (output.is_dir() and not any(output.iterdir())), "Use a fresh campaign output directory")
    output.mkdir(parents=True, exist_ok=True)
    inputs = output / "inputs"
    inputs.mkdir()
    hashes = {k: file_hash(ROOT / p) for k, p in INPUTS.items()}
    tooling = {p: file_hash(ROOT / p) for p in [*INPUTS.values(), *PARENT_INPUTS]}
    for name, source in (("campaign.json", args.campaign), ("base-profiles.json", profile_path),
                         *[(Path(p).name, ROOT / p) for p in tooling]):
        (inputs / name).write_bytes(source.read_bytes())
    report = {"schema_version": 1, "scope": SCOPE, "status": "running", "started_at": now(),
              "source_revision": args.source_revision, "image_reference": args.image,
              "campaign_sha256": digest(spec), "base_profiles_sha256": digest(profiles),
              "driver_sha256": file_hash(Path(__file__)), "input_hashes": hashes, "tooling_hashes": tooling,
              "planned_cases": len(cases), "results": []}
    (output / "plan.json").write_text(json.dumps(cases, indent=2) + "\n")
    expected_binding = None
    save(output, report)
    try:
        for case in cases:
            require(all(file_hash(ROOT / p) == v for p, v in tooling.items()), "Experiment tooling changed during campaign")
            directory = output / case["id"]
            directory.mkdir()
            (directory / "profile.json").write_text(json.dumps(case["profiles"], indent=2) + "\n")
            argv = command(args, case, directory)
            (directory / "command.json").write_text(json.dumps(argv, indent=2) + "\n")
            print("START " + case["id"], flush=True)
            with (directory / "run.log").open("w") as log:
                process = subprocess.run(argv, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
            require(all(file_hash(ROOT / p) == v for p, v in tooling.items()), "Experiment tooling changed during a cell")
            result, expected_binding = admit_report(directory / "report.json", case, args, hashes, expected_binding)
            if process.returncode != 0 and result["outcome"] == "passed":
                result.update(outcome="invalid", reason="successful report with failing process")
            result.update({k: v for k, v in case.items() if k not in ("profiles", "scheduled_seconds")})
            result["exit_code"] = process.returncode
            report["results"].append(result)
            save(output, report)
            print("FINISH " + case["id"] + " " + result["outcome"], flush=True)
            if result["outcome"] == "invalid" or not result["cleanup_confirmed"]:
                break
    except (OSError, ValueError, KeyboardInterrupt):
        report["failure"] = "campaign interrupted or input/tooling changed; retained child evidence governs cleanup"
    finally:
        report["finished_at"] = now()
        report["complete"] = len(report["results"]) == len(cases)
        report["status"] = "completed" if report["complete"] and all(r["outcome"] == "passed" for r in report["results"]) else "failed"
        save(output, report)
    return 0 if report["status"] == "completed" else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("campaign", type=Path)
    parser.add_argument("image")
    parser.add_argument("--source-revision", required=True)
    parser.add_argument("--output", type=Path, default=ROOT / "tmp/workload-campaign")
    parser.add_argument("--plan", action="store_true", help="Validate/print every cell without Docker or output writes")
    parser.add_argument("--sql-profile", action="store_true")
    parser.add_argument("--pgbouncer-image")
    parser.add_argument("--pgbouncer-server-pool", type=int, default=12)
    parser.add_argument("--pgbouncer-query-pool", action="store_true")
    parser.add_argument("--pgbouncer-query-server-pool", type=int, default=2)
    args = parser.parse_args()
    try:
        return run(args)
    except (OSError, ValueError, KeyError, TypeError):
        print("Campaign refused: invalid inputs or non-fresh output; no capacity claim.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
